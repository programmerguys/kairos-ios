// Derived from Stardive (github.com/DanielOu1208/stardive @ 815b8255), Apache-2.0. Copyright 2026 Daniel Ou.
// Modified for Kairos: see THIRD_PARTY_NOTICES.md for the list of changes.

import Foundation
import KairosBrain

/// Pure AI-Native agent loop adapted from Stardive (Apache-2.0).
///
/// Design invariants:
/// - **Zero keyword enums (`LocalCommand` completely removed)**: 100% of voice utterances are
///   understood by the model; no hardcoded Chinese or English word lists intercept speech.
/// - **Zero artificial hard limits**: no step limit, no duration limit, no cost hard cutoff.
/// - **Multilingual `startsWhileSpeaking`**: starts early on partial transcripts once Chinese
///   character count >= 4 OR English word count >= 2.
/// - **3-second high-risk countdown**: before any action preceded by model `confirm`, counts down
///   `confirmationSeconds`. ANY new voice input (partial, utterance, or VAD activity — regardless
///   of words) or tapping Cancel immediately cancels the countdown so the risky action never runs.
/// - **Natural `correctionWindow`**: utterances arriving while a task runs or within
///   `correctionWindow` seconds after it ends append to the instruction and preserve history.
public actor AgentLoop {
    public nonisolated let statuses: AsyncStream<AgentStatus>
    public nonisolated let metrics: AsyncStream<TaskMetrics>

    private let phone: any PhoneControl
    private let model: any ActionModel
    private let config: AgentLoopConfig
    private let clock: any AgentClock
    private let statusOutput: AsyncStream<AgentStatus>.Continuation
    private let metricsOutput: AsyncStream<TaskMetrics>.Continuation

    private var lastStatus = AgentStatus.listening
    private var assignment: Assignment?
    private var assignmentCount = 0
    private var work: Task<Void, Never>?
    private var unfinishedWork = 0
    private var isCountingDown = false
    private var activeTurn: (serial: Int, assignmentID: Int)?
    private var turnCount = 0
    private var speechWaiter: CheckedContinuation<Void, Never>?
    private var speechCount = 0
    private var glance: Glance?
    private var isGlancing = false
    private var unsettledSince: Date?
    private var lastTouchDrewItsScreen = false

    private static let unsettledWindow: TimeInterval = 1.5

    public init(
        phone: any PhoneControl,
        model: any ActionModel,
        config: AgentLoopConfig = .init(),
        clock: any AgentClock = SystemClock()
    ) {
        self.phone = phone
        self.model = model
        self.config = config
        self.clock = clock
        (statuses, statusOutput) = AsyncStream.makeStream()
        (metrics, metricsOutput) = AsyncStream.makeStream()
        statusOutput.yield(.listening)
    }

    deinit {
        statusOutput.finish()
        metricsOutput.finish()
    }

    // MARK: - What the app calls

    /// Acts on a finished utterance: 100% routed to the model (zero local keyword interception).
    /// Interrupts any running task or pending countdown immediately.
    public func handle(utterance: String) {
        let heard = utterance.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !heard.isEmpty else { return }

        let now = clock.now()
        if isCountingDown {
            // Any spoken utterance during a high-risk countdown immediately cancels the risky action
            // and opens a natural correction turn with the user's new words.
            isCountingDown = false
            work?.cancel()
            speechMoved()
            assignment?.endedAt = now
        }

        if var current = assignment, !current.isSpoken, activeTurn?.assignmentID == current.id {
            current.spoken = heard
            current.isSpoken = true
            current.spokenAt = now
            assignment = current
            speechMoved()
            return
        }
        begin(heard, isSpoken: true, at: now)
    }

    /// Call with each partial transcript while the user is speaking.
    ///
    /// - During a high-risk countdown, ANY non-empty partial (regardless of words) immediately
    ///   cancels the countdown so the pending risky action is never performed.
    /// - With `startsWhileSpeaking`, starts early once Chinese chars >= 4 OR English words >= 2.
    public func handle(partial: String) {
        let heard = partial.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !heard.isEmpty else { return }
        if isCountingDown {
            cancelCountdownByVoice()
            return
        }
        let now = clock.now()
        if config.startsWhileSpeaking, var current = assignment, !current.isSpoken, activeTurn?.assignmentID == current.id {
            guard current.spoken != heard else { return }
            current.spoken = heard
            assignment = current
            speechMoved()
            return
        }
        if config.startsWhileSpeaking, Transcript.shouldStartEarly(heard) {
            begin(heard, isSpoken: false, at: now)
            return
        }
        let hasFreshGlance = glance.map { now.timeIntervalSince($0.startedAt) < config.glanceFreshness } ?? false
        guard unfinishedWork == 0, !isGlancing, !hasFreshGlance else { return }
        isGlancing = true
        glance = Glance(startedAt: now, look: Task { try await self.takeGlance() })
    }

    /// Call when VAD detects any voice onset (even before ASR produces a partial transcript).
    /// Immediately cancels a running high-risk countdown.
    public func notifyVoiceActivityStarted() {
        guard isCountingDown else { return }
        cancelCountdownByVoice()
    }

    /// Cancels the countdown before a risky action via UI button and ends the task.
    public func cancelPendingConfirmation() {
        guard isCountingDown else { return }
        dismiss(showing: .halted("Cancelled", detail: lastStatus.detail))
    }

    /// Halts the current task and any countdown. The loop stays ready for the next utterance.
    public func stop() {
        dismiss(showing: .halted("Stopped", detail: ""))
    }

    // MARK: - Private Turn Lifecycle

    private func cancelCountdownByVoice() {
        isCountingDown = false
        work?.cancel()
        speechMoved()
        assignment?.endedAt = clock.now()
        emit(.listening)
    }

    private func begin(_ heard: String, isSpoken: Bool, at now: Date) {
        if var corrected = assignment, corrected.acceptsCorrection(at: now, window: config.correctionWindow) {
            if corrected.isSpoken { corrected.earlier = corrected.instruction }
            corrected.spoken = heard
            corrected.isSpoken = isSpoken
            corrected.spokenAt = isSpoken ? now : nil
            corrected.endedAt = nil
            assignment = corrected
        } else {
            assignmentCount += 1
            assignment = Assignment(id: assignmentCount, spoken: heard, isSpoken: isSpoken, spokenAt: isSpoken ? now : nil)
        }
        guard let assignment else { return }

        turnCount += 1
        activeTurn = (turnCount, assignment.id)
        let turn = Turn(
            serial: turnCount,
            assignmentID: assignment.id,
            heard: heard,
            startedAt: now,
            spokenAt: assignment.spokenAt,
            metrics: TaskMetrics(instruction: assignment.instruction, utteranceReceivedAt: now)
        )
        emit(.thinking(about: heard))
        startWork { await self.run(turn) }
    }

    private func startWork(_ body: @escaping @Sendable () async -> Void) {
        let previous = work
        previous?.cancel()
        speechMoved()
        isCountingDown = false
        unfinishedWork += 1
        work = Task {
            await previous?.value
            await body()
            self.unfinishedWork -= 1
        }
    }

    private func dismiss(showing status: AgentStatus) {
        assignment = nil
        emit(status)
        startWork { await self.returnToListening() }
    }

    private func returnToListening() async {
        try? await clock.sleep(seconds: config.outcomePause)
        guard !Task.isCancelled else { return }
        emit(.listening)
    }

    private func emit(_ status: AgentStatus) {
        guard status != lastStatus else { return }
        lastStatus = status
        statusOutput.yield(status)
    }

    // MARK: - Turns

    private func run(_ start: Turn) async {
        var turn = start
        do {
            try Task.checkCancellation()
            try await pursue(&turn)
            turn.metrics.outcome = .done
        } catch {
            if turn.isDone {
                turn.metrics.outcome = .done
            } else if Task.isCancelled {
                turn.metrics.outcome = .interrupted
            } else {
                let failure = error as? TaskFailure ?? .model(TaskFailure.describe(error))
                end(turn.assignmentID)
                emit(.failed(failure))
                turn.metrics.outcome = .failed(failure.detail)
            }
        }
        if !Task.isCancelled { noteSentenceEnd(in: &turn) }
        if activeTurn?.serial == turn.serial {
            if turn.startedAt != turn.spokenAt, let assignment { turn.metrics.instruction = assignment.instruction }
            activeTurn = nil
        }
        let reference = turn.spokenAt ?? turn.startedAt
        turn.metrics.utteranceReceivedAt = reference
        turn.metrics.startedEarlyBy = max(0, reference.timeIntervalSince(turn.startedAt))
        turn.metrics.firstActionEmittedAfter = turn.firstEmittedAt?.timeIntervalSince(reference)
        turn.metrics.firstActionPerformedAfter = turn.firstPerformedAt?.timeIntervalSince(reference)
        turn.metrics.totalTime = clock.now().timeIntervalSince(reference)
        metricsOutput.yield(turn.metrics)
        guard !Task.isCancelled else { return }
        await returnToListening()
    }

    private func pursue(_ turn: inout Turn) async throws {
        var observation = try await firstLook()
        var lookedAt = clock.now()
        while true {
            emit(.thinking(about: heard(in: turn)))
            let end = try await runBatch(decidedFrom: observation, turn: &turn)
            switch end {
            case .done:
                return
            case .askAgain where clock.now().timeIntervalSince(lookedAt) <= config.earlyLookLifetime:
                continue
            case .askAgain, .lookAgain(afterTouching: false):
                observation = try await onPhone { try await self.phone.observe(includeImage: true) }
            case .lookAgain(afterTouching: true) where lastTouchDrewItsScreen:
                observation = try await onPhone { try await self.phone.observe(includeImage: true) }
                unsettledSince = nil
            case .lookAgain(afterTouching: true):
                observation = try await settledLook()
            }
            lookedAt = clock.now()
        }
    }

    private func settle() async throws {
        try await onPhone {
            try await self.config.settling.waitUntilSettled(phone: self.phone, clock: self.clock)
        }
        unsettledSince = nil
    }

    private func settledLook() async throws -> Observation {
        let look = try await onPhone {
            try await self.config.settling.settledLook(phone: self.phone, clock: self.clock)
        }
        unsettledSince = nil
        return look
    }

    private enum BatchEnd {
        case done
        case lookAgain(afterTouching: Bool)
        case askAgain
    }

    private func runBatch(decidedFrom observation: Observation, turn: inout Turn) async throws -> BatchEnd {
        try Task.checkCancellation()
        guard let assignment, try owns(turn) else { throw CancellationError() }
        noteSentenceEnd(in: &turn)
        let early = !assignment.isSpoken
        let request = ModelRequest(
            instruction: assignment.instruction,
            observation: observation,
            history: assignment.history,
            sentenceUnfinished: early
        )
        turn.metrics.modelCalls += 1
        if early { turn.metrics.earlyModelCalls += 1 }
        let call = ModelCall(model: model, request: request)
        defer { call.cancel() }
        return try await withTaskCancellationHandler {
            try await carryOut(call.events, decidedFrom: observation, askedWhileHearing: early ? assignment.spoken : nil, turn: &turn)
        } onCancel: {
            call.cancel()
        }
    }

    private func carryOut(
        _ reply: ReplyEvents,
        decidedFrom observation: Observation,
        askedWhileHearing: String?,
        turn: inout Turn
    ) async throws -> BatchEnd {
        var trust = ScreenTrust.asObserved
        var announcedRisk: String?
        var sawAction = false
        var touchedPhone = false
        var heardThen = askedWhileHearing
        do {
            while let event = try await reply.next() {
                try Task.checkCancellation()
                guard case .action(let action) = event else {
                    if case .finished(let timing) = event { turn.metrics.modelTimings.append(timing) }
                    continue
                }
                if turn.isDone { continue }
                if turn.firstEmittedAt == nil { turn.firstEmittedAt = clock.now() }
                sawAction = true

                if let asked = heardThen {
                    var speech = try speech(since: asked, for: turn)
                    if case .wait = action { continue }
                    let needsRest = needsRestOfSentence(action, on: observation, heard: asked)
                    if needsRest, speech == .unchanged { speech = try await speechAfter(asked, for: turn) }
                    switch speech {
                    case .endedAsAsked:
                        heardThen = nil
                        noteSentenceEnd(in: &turn)
                    case .saidMore where !needsRest, .unchanged:
                        break
                    case .saidMore, .revised:
                        return touchedPhone ? .lookAgain(afterTouching: true) : .askAgain
                    }
                }

                switch action {
                case .done(let summary):
                    record(CompletedStep(action: action), for: turn.assignmentID)
                    end(turn.assignmentID)
                    turn.isDone = true
                    emit(.done(turn.answer ?? summary))
                case .say(let text):
                    record(CompletedStep(action: action), for: turn.assignmentID)
                    turn.answer = text
                    emit(.acting(action, detail: text))
                case .confirm(let what):
                    announcedRisk = what
                default:
                    guard trust.permits(action) else { return .lookAgain(afterTouching: touchedPhone) }
                    if let problem = observation.problem(with: action) {
                        record(CompletedStep(action: action, outcome: "failed: \(problem)"), for: turn.assignmentID)
                        await model.recordActionOutcome(action, succeeded: false, errorCode: "invalid_target")
                        return .lookAgain(afterTouching: touchedPhone)
                    }
                    if let risk = announcedRisk {
                        try await countDown(to: risk)
                    }
                    announcedRisk = nil
                    var together = [action]
                    var trustAfter = trust.after(action, decidedFrom: observation)
                    while action.isTap, together.count < config.maxTapsTogether {
                        if trustAfter == .asObserved, config.tapGatherPause > 0 {
                            await reply.waitForArrival(upTo: config.tapGatherPause)
                            try Task.checkCancellation()
                            if let asked = heardThen, try speech(since: asked, for: turn) == .revised {
                                return touchedPhone ? .lookAgain(afterTouching: true) : .askAgain
                            }
                        }
                        guard let next = reply.takeArrivedAction(where: { tap in
                            guard tap.isTap, trustAfter.permits(tap),
                                  observation.problem(with: tap) == nil else { return false }
                            guard let asked = heardThen else { return true }
                            return !needsRestOfSentence(tap, on: observation, heard: asked)
                        }) else { break }
                        together.append(next)
                        trustAfter = trustAfter.after(next, decidedFrom: observation)
                    }
                    emit(.acting(action, detail: heard(in: turn)))
                    try await perform(together, decidedFrom: observation, turn: &turn)
                    touchedPhone = true
                    trust = trustAfter
                }
            }
        } catch {
            if Task.isCancelled { throw CancellationError() }
            if turn.isDone { return .done }
            if let failure = error as? TaskFailure { throw failure }
            guard let asked = heardThen else { throw TaskFailure.model(TaskFailure.describe(error)) }
            _ = try await speechAfter(asked, for: turn)
            return touchedPhone ? .lookAgain(afterTouching: true) : .askAgain
        }
        try Task.checkCancellation()
        if turn.isDone { return .done }
        if let asked = heardThen {
            if try speech(since: asked, for: turn) != .unchanged {
                return touchedPhone ? .lookAgain(afterTouching: true) : .askAgain
            }
            guard touchedPhone else {
                _ = try await speechAfter(asked, for: turn)
                return .askAgain
            }
            if lastTouchDrewItsScreen { unsettledSince = nil } else { try await settle() }
            _ = try await speechAfter(asked, for: turn)
            return .lookAgain(afterTouching: false)
        }
        guard sawAction else { throw TaskFailure.model("The model returned no actions") }
        return .lookAgain(afterTouching: touchedPhone)
    }

    // MARK: - Speech in progress

    private enum Speech: Equatable {
        case unchanged
        case saidMore
        case revised
        case endedAsAsked
    }

    private func owns(_ turn: Turn) throws -> Bool {
        guard let assignment, assignment.id == turn.assignmentID, activeTurn?.serial == turn.serial else {
            throw CancellationError()
        }
        return true
    }

    private func speech(since asked: String, for turn: Turn) throws -> Speech {
        guard let assignment, try owns(turn) else { throw CancellationError() }
        if Transcript.sameWords(assignment.spoken, asked) { return assignment.isSpoken ? .endedAsAsked : .unchanged }
        return Transcript.extends(assignment.spoken, asked) ? .saidMore : .revised
    }

    private func speechAfter(_ asked: String, for turn: Turn) async throws -> Speech {
        while true {
            let speech = try speech(since: asked, for: turn)
            if speech != .unchanged { return speech }
            try await nextSpeech()
        }
    }

    private func nextSpeech() async throws {
        try Task.checkCancellation()
        let seen = speechCount
        await withTaskCancellationHandler {
            await withCheckedContinuation { (wake: CheckedContinuation<Void, Never>) in
                if speechCount != seen || Task.isCancelled {
                    wake.resume()
                } else {
                    speechWaiter = wake
                }
            }
        } onCancel: {
            Task { await self.speechMoved() }
        }
        try Task.checkCancellation()
    }

    private func speechMoved() {
        speechCount += 1
        speechWaiter?.resume()
        speechWaiter = nil
    }

    private func needsRestOfSentence(_ action: Action, on observation: Observation, heard: String) -> Bool {
        switch action {
        case .done, .say, .confirm, .type, .enter, .key:
            return true
        case .wait, .swipe, .drag, .home:
            return false
        case .open(let app):
            return Transcript.endsInside(heard, name: app)
        case .tap, .tapPoint, .doubleTapPoint, .longPressPoint:
            guard let target = observation.target(of: action) else { return false }
            return Transcript.endsInside(heard, name: target.label)
        }
    }

    private func noteSentenceEnd(in turn: inout Turn) {
        guard turn.spokenAt == nil, let assignment, assignment.id == turn.assignmentID,
              activeTurn?.serial == turn.serial, assignment.isSpoken else { return }
        turn.spokenAt = assignment.spokenAt
    }

    private func heard(in turn: Turn) -> String {
        guard let assignment, assignment.id == turn.assignmentID, activeTurn?.serial == turn.serial else { return turn.heard }
        return assignment.spoken
    }

    private func countDown(to what: String) async throws {
        isCountingDown = true
        defer { isCountingDown = false }
        for secondsLeft in stride(from: config.confirmationSeconds, to: 0, by: -1) {
            emit(.confirming(what, secondsLeft: secondsLeft))
            try await clock.sleep(seconds: 1)
            try Task.checkCancellation()
        }
    }

    private func perform(_ actions: [Action], decidedFrom observation: Observation, turn: inout Turn) async throws {
        func target(_ action: Action) -> String { observation.target(of: action)?.label ?? "" }
        do {
            if actions.count == 1 {
                try await phone.perform(actions[0], decidedFrom: observation)
            } else {
                try await phone.perform(taps: actions, decidedFrom: observation)
            }
        } catch let recoverable as RecoverableActionError {
            for action in actions {
                record(CompletedStep(action: action, target: target(action), outcome: "recoverable[\(recoverable.code)]: \(recoverable.message)"), for: turn.assignmentID)
                await model.recordActionOutcome(action, succeeded: false, errorCode: recoverable.code)
            }
            return
        } catch {
            if Task.isCancelled {
                unsettledSince = clock.now()
                for action in actions {
                    record(CompletedStep(action: action, target: target(action), outcome: "interrupted; it may not have happened"), for: turn.assignmentID)
                    await model.recordActionOutcome(action, succeeded: false, errorCode: "cancelled")
                }
                throw CancellationError()
            }
            let failure = TaskFailure.phone(TaskFailure.describe(error))
            for action in actions {
                record(CompletedStep(action: action, target: target(action), outcome: "failed: \(failure.detail)"), for: turn.assignmentID)
                await model.recordActionOutcome(action, succeeded: false, errorCode: "execution_failed")
            }
            throw failure
        }
        unsettledSince = clock.now()
        if case .open? = actions.last { lastTouchDrewItsScreen = true } else { lastTouchDrewItsScreen = false }
        for action in actions {
            record(CompletedStep(action: action, target: target(action)), for: turn.assignmentID)
            await model.recordActionOutcome(action, succeeded: true, errorCode: nil)
        }
        turn.metrics.actions += actions.count
        if turn.firstPerformedAt == nil { turn.firstPerformedAt = clock.now() }
        try Task.checkCancellation()
    }

    private func onPhone<T: Sendable>(_ request: @Sendable () async throws -> T) async throws -> T {
        do {
            let result = try await request()
            try Task.checkCancellation()
            return result
        } catch {
            if Task.isCancelled { throw CancellationError() }
            throw TaskFailure.phone(TaskFailure.describe(error))
        }
    }

    private func record(_ step: CompletedStep, for assignmentID: Int) {
        guard assignment?.id == assignmentID else { return }
        assignment?.history.append(step)
    }

    private func end(_ assignmentID: Int) {
        guard assignment?.id == assignmentID else { return }
        assignment?.endedAt = clock.now()
    }

    // MARK: - Looking

    private func firstLook() async throws -> Observation {
        let glance = await collectGlance()
        try Task.checkCancellation()
        let now = clock.now()
        if let unsettledSince, now.timeIntervalSince(unsettledSince) < Self.unsettledWindow {
            return try await settledLook()
        } else if let glance, now.timeIntervalSince(glance.finishedAt) <= config.glanceFreshness {
            return glance.seen
        }
        return try await onPhone { try await self.phone.observe(includeImage: true) }
    }

    private func collectGlance() async -> (seen: Observation, finishedAt: Date)? {
        guard let glance else { return nil }
        self.glance = nil
        return try? await glance.look.value
    }

    private func takeGlance() async throws -> (seen: Observation, finishedAt: Date) {
        defer { isGlancing = false }
        let seen = try await phone.observe(includeImage: true)
        return (seen, clock.now())
    }
}

private struct Assignment {
    let id: Int
    var earlier = ""
    var spoken: String
    var isSpoken: Bool
    var spokenAt: Date?
    var history: [CompletedStep] = []
    var endedAt: Date?

    var instruction: String {
        earlier.isEmpty ? spoken : "\(earlier)\n\(spoken)"
    }

    func acceptsCorrection(at now: Date, window: TimeInterval) -> Bool {
        guard let endedAt else { return true }
        return now.timeIntervalSince(endedAt) <= window
    }
}

private struct Turn {
    let serial: Int
    let assignmentID: Int
    let heard: String
    let startedAt: Date
    var spokenAt: Date?
    var metrics: TaskMetrics
    var isDone = false
    var answer: String?
    var firstEmittedAt: Date?
    var firstPerformedAt: Date?
}

private struct Glance {
    let startedAt: Date
    let look: Task<(seen: Observation, finishedAt: Date), Error>
}
