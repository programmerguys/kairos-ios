import Foundation
import KairosBrain
import KairosDriver

/// What a live brain reports besides actions. The coordinator turns these into the cost ledger,
/// the JSONL diagnostics, spoken replies and native audio.
enum LiveBrainSideEvent: Sendable {
    case usage(ModalityTokens, costCNY: Double)
    case text(String)
    case annotation(text: String, kind: LiveAnnotationKind)
    case screenHighlight(region: LiveScreenRegion, label: String?)
    case audio(Data, sampleRate: Int)
    case unsolicitedAction
    case disconnected(String)
    case error(String)
}

/// Lets `AgentLoop` (which asks an `ActionModel` one request at a time) drive a realtime
/// `LiveBrainProtocol` session (ChatGPT Skydive, Qwen-Omni, Gemini Live).
///
/// One session stays connected across turns so the provider keeps its own context (and its own
/// sliding window). Each request sends the newest frame plus the turn text, then streams the
/// brain's actions back. For ChatGPT Skydive, per-command execution outcomes are tracked
/// individually so `abandonReply()` never overwrites earlier succeeded commands with
/// `execution_failed`, and once dispatched Skydive actions finish executing, the reply closes
/// immediately so the loop settles the new frame and sends receipts without wasting `quietGap`.
actor LiveBrainActionModel: ActionModel {
    private struct TrackedCommand {
        let commandID: String
        let action: Action
        var outcome: (succeeded: Bool, errorCode: String?)?
    }

    private struct HeldAction {
        let commandID: String?
        let action: Action
        let modelViewport: (width: Int, height: Int)
        let at: ContinuousClock.Instant
    }

    nonisolated let name: String
    let brain: any LiveBrainProtocol
    private let sideEvents: @Sendable (LiveBrainSideEvent) -> Void
    private let quietGap: Duration
    private var connected = false
    private var pump: Task<Void, Never>?
    private var reply: AsyncThrowingStream<ModelEvent, Error>.Continuation?
    private var replyID = 0
    private var started = ContinuousClock.now
    private var firstEventAt: Duration?
    private var lastEventAt = ContinuousClock.now
    private var heardAnything = false
    private var trackedCommands: [TrackedCommand] = []
    /// Actions a realtime brain issued between turns, bound to the `modelViewport` active at decode time.
    private var heldActions: [HeldAction] = []
    private let heldActionTTL: Duration = .seconds(4)
    private let skydiveIdleTimeout: Duration = .seconds(6)
    private var tokens = ModalityTokens()
    /// For `.chatgptSkydive`, video frames & model coordinates run at 720px width while `AgentLoop`
    /// observations use raw capture dimensions; we map point/drag coordinates back cleanly.
    private var modelViewport = (width: 720, height: 1560)
    private var observationViewport = (width: 720.0, height: 1560.0)

    init(brain: any LiveBrainProtocol, quietGap: Duration = .milliseconds(1200),
         sideEvents: @escaping @Sendable (LiveBrainSideEvent) -> Void) {
        self.brain = brain
        self.name = brain.modelName
        self.quietGap = quietGap
        self.sideEvents = sideEvents
    }

    nonisolated func actions(for request: ModelRequest) -> AsyncThrowingStream<ModelEvent, Error> {
        AsyncThrowingStream { continuation in
            let task = Task { await self.begin(request, continuation) }
            continuation.onTermination = { _ in
                task.cancel()
                Task { await self.abandonReply() }
            }
        }
    }

    func recordActionOutcome(_ action: Action, succeeded: Bool, errorCode: String?) async {
        if let idx = trackedCommands.firstIndex(where: { $0.outcome == nil && $0.action == action }) {
            trackedCommands[idx].outcome = (succeeded, errorCode)
        } else if let idx = trackedCommands.firstIndex(where: { $0.outcome == nil }) {
            trackedCommands[idx].outcome = (succeeded, errorCode)
        }
        // In Skydive mode, once all dispatched commands in this batch have finished executing,
        // close the reply immediately so AgentLoop runs PixelDiffScreenSettling and sends the
        // fresh frame + command receipts without waiting an extra 1.2s quietGap.
        if brain.providerID == .chatgptSkydive,
           reply != nil,
           !trackedCommands.isEmpty,
           trackedCommands.allSatisfy({ $0.outcome != nil }) {
            finishReply()
        }
    }

    func shutdown() async {
        pump?.cancel()
        pump = nil
        reply?.finish()
        reply = nil
        trackedCommands.removeAll()
        heldActions.removeAll()
        if connected { await brain.disconnect() }
        connected = false
    }

    /// Proactively opens the realtime session (used by WebRTC brains whose mic is captured directly
    /// by WebRTC rather than waiting for an on-device ASR utterance).
    func connectIfNeeded(viewportWidth: Int, viewportHeight: Int) async throws {
        let obsW = max(2, viewportWidth), obsH = max(2, viewportHeight)
        observationViewport = (Double(obsW), Double(obsH))
        let target = targetViewport(obsWidth: obsW, obsHeight: obsH)
        modelViewport = target
        try await connectIfNeeded(goal: "", width: target.width, height: target.height)
    }

    /// Keeps decoder & coordinate mapping in sync with live DeviceHub frames pushed directly to
    /// WebRTC (e.g. when iPhone Duo folds/unfolds or connects after WebRTC is already up).
    func syncViewport(observationWidth: Int, observationHeight: Int) async {
        let obsW = max(2, observationWidth), obsH = max(2, observationHeight)
        observationViewport = (Double(obsW), Double(obsH))
        let target = targetViewport(obsWidth: obsW, obsHeight: obsH)
        guard target != modelViewport else { return }
        modelViewport = target
        await brain.updateViewportSize(width: target.width, height: target.height)
    }

    // MARK: Turn lifecycle

    private func begin(_ request: ModelRequest, _ continuation: AsyncThrowingStream<ModelEvent, Error>.Continuation) async {
        do {
            let obs = request.observation
            let obsW = max(2, Int(obs.width.rounded())), obsH = max(2, Int(obs.height.rounded()))
            observationViewport = (obs.width, obs.height)
            let target = targetViewport(obsWidth: obsW, obsHeight: obsH)
            modelViewport = target
            try await connectIfNeeded(goal: request.instruction, width: target.width, height: target.height)
            reply?.finish()
            replyID += 1
            reply = continuation
            started = .now
            lastEventAt = .now
            firstEventAt = nil
            heardAnything = false
            tokens = ModalityTokens()
            await brain.updateViewportSize(width: target.width, height: target.height)
            if let jpeg = obs.jpeg {
                try await brain.sendScreenFrame(LiveScreenFrame(jpegData: jpeg, width: target.width, height: target.height, capturedAt: obs.capturedAt))
            }
            // Acknowledge commands executed in the *previous* AgentLoop batch using each command's
            // recorded per-command outcome now that the settled post-action frame has been sent.
            if !trackedCommands.isEmpty {
                let receipts = trackedCommands.map { item -> LiveCommandReceipt in
                    let outcome = item.outcome ?? (succeeded: true, errorCode: nil)
                    return LiveCommandReceipt(
                        commandID: item.commandID,
                        succeeded: outcome.succeeded,
                        errorCode: outcome.errorCode
                    )
                }
                trackedCommands.removeAll()
                try await brain.sendCommandResults(receipts)
            }
            let fresh = heldActions.filter { ContinuousClock.now - $0.at <= heldActionTTL }
            heldActions.removeAll()
            for held in fresh {
                let mapped = mappedToObservation(held.action, from: held.modelViewport)
                if let commandID = held.commandID {
                    trackedCommands.append(TrackedCommand(commandID: commandID, action: mapped, outcome: nil))
                }
                noteActivity()
                continuation.yield(.action(mapped))
            }
            // In WebRTC Skydive mode, voice arrives directly over the WebRTC mic track and
            // DataChannel 0 only accepts computer-profile events (`computer.command.results`).
            if brain.providerID != .chatgptSkydive {
                try await brain.commitAudioTurn(userText: ActionPrompt.userText(for: request, coordinates: .normalized1000))
            }
            watchForQuiet(replyID, allowSkydiveIdleDone: brain.providerID == .chatgptSkydive && fresh.isEmpty)
        } catch {
            continuation.finish(throwing: error)
        }
    }

    private func targetViewport(obsWidth: Int, obsHeight: Int) -> (width: Int, height: Int) {
        if brain.providerID == .chatgptSkydive {
            return SkydiveRenderer.scaledToWidth(sourceWidth: obsWidth, sourceHeight: obsHeight, targetWidth: 720)
        }
        return (obsWidth, obsHeight)
    }

    private func mappedToObservation(_ action: Action, from sourceViewport: (width: Int, height: Int)) -> Action {
        guard brain.providerID == .chatgptSkydive,
              sourceViewport.width > 0, sourceViewport.height > 0,
              observationViewport.width > 0, observationViewport.height > 0
        else { return action }
        let scaleX = observationViewport.width / Double(sourceViewport.width)
        let scaleY = observationViewport.height / Double(sourceViewport.height)
        switch action {
        case .tapPoint(let x, let y):
            return .tapPoint(x: (x * scaleX).rounded(), y: (y * scaleY).rounded())
        case .doubleTapPoint(let x, let y):
            return .doubleTapPoint(x: (x * scaleX).rounded(), y: (y * scaleY).rounded())
        case .longPressPoint(let x, let y, let duration):
            return .longPressPoint(x: (x * scaleX).rounded(), y: (y * scaleY).rounded(), duration: duration)
        case .drag(let fromX, let fromY, let toX, let toY, let duration):
            return .drag(
                fromX: (fromX * scaleX).rounded(),
                fromY: (fromY * scaleY).rounded(),
                toX: (toX * scaleX).rounded(),
                toY: (toY * scaleY).rounded(),
                duration: duration
            )
        default:
            return action
        }
    }

    private func connectIfNeeded(goal: String, width: Int, height: Int) async throws {
        guard !connected else { return }
        trackedCommands.removeAll()
        heldActions.removeAll()
        startPump()
        KairosLog.info(.brain, source: "LiveBrain", "Connecting brain: \(name)", metadata: [
            "provider": brain.providerID.rawValue,
            "viewport": "\(width)x\(height)"
        ])
        try await brain.connect(configuration: LiveBrainSessionConfig(goal: goal, viewportWidth: width, viewportHeight: height))
        connected = true
    }

    private func abandonReply() async {
        let wasActive = reply != nil
        reply = nil
        // Preserve each already-recorded command outcome (e.g. earlier succeeded actions in a
        // multi-command batch) and ONLY mark unexecuted/in-flight commands as `execution_failed`.
        if wasActive, connected, !trackedCommands.isEmpty {
            let receipts = trackedCommands.map { item -> LiveCommandReceipt in
                if let outcome = item.outcome {
                    return LiveCommandReceipt(
                        commandID: item.commandID,
                        succeeded: outcome.succeeded,
                        errorCode: outcome.errorCode
                    )
                }
                return LiveCommandReceipt(
                    commandID: item.commandID,
                    succeeded: false,
                    errorCode: "execution_failed"
                )
            }
            trackedCommands.removeAll()
            try? await brain.sendCommandResults(receipts)
        }
    }

    private func finishReply() {
        guard let reply else { return }
        let total = ContinuousClock.now - started
        let first = firstEventAt ?? total
        KairosLog.info(.brain, source: "LiveBrain", "Turn finished", metadata: [
            "brain": name,
            "ttftMs": "\(Int(first.milliseconds))",
            "totalMs": "\(Int(total.milliseconds))",
            "inTok": "\(tokens.textInput)",
            "outTok": "\(tokens.textOutput)"
        ])
        reply.yield(.finished(ModelTiming(firstTokenMs: first.milliseconds, firstActionMs: first.milliseconds,
                                          totalMs: total.milliseconds, promptTokens: tokens.textInput,
                                          completionTokens: tokens.textOutput)))
        reply.finish()
        self.reply = nil
    }

    private func watchForQuiet(_ id: Int, allowSkydiveIdleDone: Bool) {
        Task {
            while true {
                try? await Task.sleep(for: .milliseconds(150))
                guard replyID == id, reply != nil else { return }
                let idle = ContinuousClock.now - lastEventAt
                if heardAnything, idle >= quietGap {
                    finishReply()
                    return
                }
                if allowSkydiveIdleDone, !heardAnything, idle >= skydiveIdleTimeout {
                    reply?.yield(.action(.done(summary: "")))
                    finishReply()
                    return
                }
            }
        }
    }

    // MARK: Event pump (single consumer of `brain.events`)

    private func startPump() {
        guard pump == nil else { return }
        let events = brain.events
        pump = Task { [weak self] in
            for await event in events {
                guard let self else { return }
                await self.handle(event)
            }
            await self?.streamEnded()
        }
    }

    private func noteActivity() {
        lastEventAt = .now
        heardAnything = true
        if firstEventAt == nil { firstEventAt = ContinuousClock.now - started }
    }

    private func handle(_ event: LiveBrainEvent) {
        switch event {
        case .connected, .turnCommitted, .contextItemDeleted:
            break
        case .activity:
            lastEventAt = .now
        case .action(let commandID, let action):
            guard reply != nil else {
                heldActions.append(HeldAction(commandID: commandID, action: action, modelViewport: modelViewport, at: .now))
                sideEvents(.unsolicitedAction)
                return
            }
            let mapped = mappedToObservation(action, from: modelViewport)
            if let commandID {
                trackedCommands.append(TrackedCommand(commandID: commandID, action: mapped, outcome: nil))
            }
            noteActivity()
            reply?.yield(.action(mapped))
            if case .done = action { finishReply() }
        case .textDelta(let text):
            noteActivity()
            sideEvents(.text(text))
        case .annotation(let text, let kind):
            lastEventAt = .now
            sideEvents(.annotation(text: text, kind: kind))
        case .screenHighlight(let region, let label):
            lastEventAt = .now
            sideEvents(.screenHighlight(region: region, label: label))
        case .audioPCM16(let data, let rate):
            noteActivity()
            sideEvents(.audio(data, sampleRate: rate))
        case .usage(let usage, let cost):
            tokens.textInput += usage.textInput
            tokens.textOutput += usage.textOutput
            sideEvents(.usage(usage, costCNY: cost))
        case .disconnected(let reason):
            connected = false
            trackedCommands.removeAll()
            heldActions.removeAll()
            sideEvents(.disconnected(reason))
            reply?.finish(throwing: LiveBrainError.transportError(reason))
            reply = nil
        case .error(let message):
            sideEvents(.error(message))
            if brain.providerID != .chatgptSkydive {
                reply?.finish(throwing: LiveBrainError.invalidResponse(message))
                reply = nil
            }
        }
    }

    private func streamEnded() {
        pump = nil
        connected = false
        trackedCommands.removeAll()
        heldActions.removeAll()
        reply?.finish(throwing: LiveBrainError.notConnected)
        reply = nil
    }
}

private extension Duration {
    var milliseconds: Double {
        let (s, atto) = components
        return Double(s) * 1000 + Double(atto) / 1e15
    }
}
