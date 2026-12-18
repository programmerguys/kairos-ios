import Foundation
import KairosBrain
import KairosDriver

/// What a live brain reports besides actions. The coordinator turns these into the cost ledger,
/// the JSONL diagnostics, spoken replies and native audio.
enum LiveBrainSideEvent: Sendable {
    case usage(ModalityTokens, costCNY: Double)
    case text(String)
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
/// brain's actions back. A realtime protocol has no uniform "reply finished" marker, so a reply
/// ends at `done`, or once the brain has gone quiet for `quietGap` after speaking or acting.
/// That gap is a turn boundary, not a limit: the loop simply looks again and asks again.
actor LiveBrainActionModel: ActionModel {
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
    private var pendingReceipts: [String] = []
    /// Actions a realtime brain issued between turns (ChatGPT Skydive hears the mic itself and can
    /// act before Kairos' own transcript closes the utterance). Replayed when the next turn opens
    /// instead of being dropped; anything older than `heldActionTTL` is discarded as stale.
    private var heldActions: [(commandID: String?, action: Action, at: ContinuousClock.Instant)] = []
    private let heldActionTTL: Duration = .seconds(4)
    private let skydiveIdleTimeout: Duration = .milliseconds(3500)
    private var tokens = ModalityTokens()
    /// For `.chatgptSkydive`, video frames & model coordinates run at 720px width while `AgentLoop`
    /// observations use raw capture dimensions; we map `.tapPoint` coordinates back cleanly.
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

    func shutdown() async {
        pump?.cancel()
        pump = nil
        reply?.finish()
        reply = nil
        pendingReceipts.removeAll()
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
            // Acknowledge commands executed in the *previous* AgentLoop batch now that the phone
            // has acted and the settled post-action frame above has been delivered to the model.
            if !pendingReceipts.isEmpty {
                let receipts = pendingReceipts.map { LiveCommandReceipt(commandID: $0, succeeded: true) }
                pendingReceipts.removeAll()
                try await brain.sendCommandResults(receipts)
            }
            let fresh = heldActions.filter { ContinuousClock.now - $0.at <= heldActionTTL }
            heldActions.removeAll()
            for held in fresh {
                if let commandID = held.commandID { pendingReceipts.append(commandID) }
                noteActivity()
                continuation.yield(.action(mappedToObservation(held.action)))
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

    private func mappedToObservation(_ action: Action) -> Action {
        guard brain.providerID == .chatgptSkydive,
              case .tapPoint(let x, let y) = action,
              modelViewport.width > 0, modelViewport.height > 0,
              observationViewport.width > 0, observationViewport.height > 0
        else { return action }
        let scaledX = x * observationViewport.width / Double(modelViewport.width)
        let scaledY = y * observationViewport.height / Double(modelViewport.height)
        return .tapPoint(x: scaledX.rounded(), y: scaledY.rounded())
    }

    private func connectIfNeeded(goal: String, width: Int, height: Int) async throws {
        guard !connected else { return }
        pendingReceipts.removeAll()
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
        // If AgentLoop cancelled a batch while commands were in-flight (e.g. phone action failed),
        // reply with `execution_failed` so Skydive can recover instead of stalling or leaking IDs.
        if wasActive, connected, !pendingReceipts.isEmpty {
            let receipts = pendingReceipts.map {
                LiveCommandReceipt(commandID: $0, succeeded: false, errorCode: "execution_failed")
            }
            pendingReceipts.removeAll()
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
        case .action(let commandID, let action):
            guard reply != nil else {
                heldActions.append((commandID, action, .now))
                sideEvents(.unsolicitedAction)
                return
            }
            if let commandID { pendingReceipts.append(commandID) }
            noteActivity()
            reply?.yield(.action(mappedToObservation(action)))
            if case .done = action { finishReply() }
        case .textDelta(let text):
            noteActivity()
            sideEvents(.text(text))
        case .audioPCM16(let data, let rate):
            noteActivity()
            sideEvents(.audio(data, sampleRate: rate))
        case .usage(let usage, let cost):
            tokens.textInput += usage.textInput
            tokens.textOutput += usage.textOutput
            sideEvents(.usage(usage, costCNY: cost))
        case .disconnected(let reason):
            connected = false
            pendingReceipts.removeAll()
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
        pendingReceipts.removeAll()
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
