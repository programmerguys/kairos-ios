import Foundation
#if canImport(CoreGraphics) && canImport(ImageIO)
import CoreGraphics
import ImageIO
#endif
import KairosBrain
import Testing
@testable import KairosLoop

// MARK: - Test Doubles

actor MockClock: AgentClock {
    private var current: Date
    private let realSleepScale: Double

    init(start: Date = Date(timeIntervalSince1970: 1_700_000_000), realSleepScale: Double = 0.01) {
        self.current = start
        self.realSleepScale = realSleepScale
    }

    nonisolated func now() -> Date {
        Date(timeIntervalSince1970: 1_700_000_000)
    }

    func sleep(seconds: TimeInterval) async throws {
        current = current.addingTimeInterval(seconds)
        let scaledNs = UInt64(max(0.001, seconds * realSleepScale) * 1_000_000_000)
        try await Task.sleep(nanoseconds: scaledNs)
    }
}

final class MutableClock: AgentClock, @unchecked Sendable {
    private let lock = NSLock()
    private var current: Date
    private let sleepUnitNs: UInt64

    init(start: Date = Date(timeIntervalSince1970: 1_700_000_000), sleepUnitNs: UInt64 = 15_000_000) {
        self.current = start
        self.sleepUnitNs = sleepUnitNs
    }

    func advance(by seconds: TimeInterval) {
        lock.withLock { current = current.addingTimeInterval(seconds) }
    }

    func now() -> Date {
        lock.withLock { current }
    }

    func sleep(seconds: TimeInterval) async throws {
        try await Task.sleep(nanoseconds: sleepUnitNs)
        advance(by: seconds)
    }
}

actor MockPhone: PhoneControl {
    private(set) var performed: [Action] = []
    var elements: [ScreenElement]

    init(elements: [ScreenElement] = [
        ScreenElement(index: 1, kind: "Button", label: "确认支付", x: 100, y: 200, width: 120, height: 44),
        ScreenElement(index: 2, kind: "Key", label: "1", x: 10, y: 500, width: 80, height: 50),
    ]) {
        self.elements = elements
    }

    func observe(includeImage: Bool) async throws -> Observation {
        Observation(jpeg: includeImage ? Data([0xFF]) : nil, width: 393, height: 852, elements: elements)
    }

    func perform(_ action: Action, decidedFrom observation: Observation) async throws {
        performed.append(action)
    }
}

struct InstantSettling: ScreenSettling {
    func waitUntilSettled(phone: any PhoneControl, clock: any AgentClock) async throws {}
    func settledLook(phone: any PhoneControl, clock: any AgentClock) async throws -> Observation {
        try await phone.observe(includeImage: true)
    }
}

actor ScriptedModel: ActionModel {
    nonisolated let name = "scripted-test-model"
    private(set) var receivedRequests: [ModelRequest] = []
    private let handler: @Sendable (ModelRequest, Int) -> [Action]

    init(handler: @escaping @Sendable (ModelRequest, Int) -> [Action]) {
        self.handler = handler
    }

    private func recordAndRespond(_ request: ModelRequest) -> [Action] {
        receivedRequests.append(request)
        return handler(request, receivedRequests.count)
    }

    nonisolated func actions(for request: ModelRequest) -> AsyncThrowingStream<ModelEvent, Error> {
        AsyncThrowingStream { continuation in
            let task = Task {
                let actions = await self.recordAndRespond(request)
                for action in actions {
                    if Task.isCancelled { break }
                    continuation.yield(.action(action))
                }
                continuation.yield(.finished(ModelTiming(firstTokenMs: 1, firstActionMs: 1, totalMs: 2)))
                continuation.finish()
            }
            continuation.onTermination = { _ in task.cancel() }
        }
    }
}

// MARK: - Tests

@Suite("KairosLoop Pure AI-Native AgentLoop")
struct KairosLoopTests {
    @Test("Transcript triggers early start at Chinese >= 4 chars or English >= 2 words")
    func transcriptEarlyStartThresholds() {
        #expect(!Transcript.shouldStartEarly("帮我打"))
        #expect(Transcript.shouldStartEarly("帮我打开"))
        #expect(!Transcript.shouldStartEarly("open"))
        #expect(Transcript.shouldStartEarly("open maps"))
        #expect(Transcript.extends("帮我打开微信", "帮我打开"))
    }

    @Test("Zero keyword interception: '停', '取消', '回桌面', 'stop' all reach the model")
    func zeroLocalCommandKeywordInterception() async {
        let phone = MockPhone()
        let model = ScriptedModel { _, _ in [.done(summary: "handled by LLM")] }
        let clock = MutableClock(sleepUnitNs: 2_000_000)
        let loop = AgentLoop(
            phone: phone,
            model: model,
            config: AgentLoopConfig(outcomePause: 0.01, correctionWindow: 0, settling: InstantSettling(), startsWhileSpeaking: false),
            clock: clock
        )

        var iterator = loop.metrics.makeAsyncIterator()
        for phrase in ["停", "取消", "回桌面", "stop"] {
            clock.advance(by: 1.0)
            await loop.handle(utterance: phrase)
            let m = await iterator.next()
            #expect(m?.outcome == .done)
        }

        let instructions = await model.receivedRequests.map(\.instruction)
        #expect(instructions == ["停", "取消", "回桌面", "stop"])
    }

    @Test("Chinese startsWhileSpeaking launches early at 4 Chinese characters")
    func chineseStartsWhileSpeaking() async throws {
        let phone = MockPhone()
        let model = ScriptedModel { req, _ in
            if req.sentenceUnfinished {
                return [.open(app: "微信")]
            }
            return [.done(summary: "已打开微信")]
        }
        let clock = MutableClock(sleepUnitNs: 2_000_000)
        let loop = AgentLoop(
            phone: phone,
            model: model,
            config: AgentLoopConfig(outcomePause: 0.01, settling: InstantSettling(), startsWhileSpeaking: true),
            clock: clock
        )

        // 3 Chinese chars -> must NOT call model yet
        await loop.handle(partial: "帮我打")
        try await Task.sleep(nanoseconds: 20_000_000)
        #expect(await model.receivedRequests.isEmpty)

        // 4 Chinese chars -> triggers early start!
        await loop.handle(partial: "帮我打开")
        try await Task.sleep(nanoseconds: 30_000_000)
        let earlyRequests = await model.receivedRequests
        #expect(earlyRequests.count == 1)
        #expect(earlyRequests.first?.sentenceUnfinished == true)

        // Finish sentence
        var iterator = loop.metrics.makeAsyncIterator()
        await loop.handle(utterance: "帮我打开微信")
        let metrics = await iterator.next()
        #expect(metrics?.outcome == .done)
        #expect(await phone.performed.contains(.open(app: "微信")))
    }

    @Test("Any voice input during 3-second high-risk countdown immediately cancels the risky action")
    func anyVoiceCancelsHighRiskCountdown() async throws {
        let phone = MockPhone()
        let model = ScriptedModel { _, _ in
            [.confirm(what: "确认支付 50 元"), .tap(element: 1), .done(summary: "paid")]
        }
        let clock = MutableClock(sleepUnitNs: 40_000_000)
        let loop = AgentLoop(
            phone: phone,
            model: model,
            config: AgentLoopConfig(confirmationSeconds: 3, outcomePause: 0.01, settling: InstantSettling(), startsWhileSpeaking: false),
            clock: clock
        )

        let confirmSeen = Task<Bool, Never> {
            for await status in loop.statuses {
                if status.phase == .confirming && status.countdown == 3 {
                    return true
                }
            }
            return false
        }

        await loop.handle(utterance: "帮我付钱")
        let sawConfirm = await confirmSeen.value
        #expect(sawConfirm)

        // User says ANY arbitrary word ("嗯") during countdown — must cancel immediately!
        await loop.handle(partial: "嗯")
        try await Task.sleep(nanoseconds: 60_000_000)

        // The risky tap must NEVER have been performed
        #expect(await phone.performed.isEmpty)
    }

    @Test("Cancel button during 3-second countdown cancels risky action")
    func cancelButtonCancelsHighRiskCountdown() async throws {
        let phone = MockPhone()
        let model = ScriptedModel { _, _ in
            [.confirm(what: "删除全部文件"), .tap(element: 1), .done(summary: "deleted")]
        }
        let clock = MutableClock(sleepUnitNs: 40_000_000)
        let loop = AgentLoop(
            phone: phone,
            model: model,
            config: AgentLoopConfig(confirmationSeconds: 3, outcomePause: 0.01, settling: InstantSettling(), startsWhileSpeaking: false),
            clock: clock
        )

        let confirmSeen = Task<Bool, Never> {
            for await status in loop.statuses {
                if status.phase == .confirming { return true }
            }
            return false
        }

        await loop.handle(utterance: "清空文件")
        _ = await confirmSeen.value

        await loop.cancelPendingConfirmation()
        try await Task.sleep(nanoseconds: 60_000_000)
        #expect(await phone.performed.isEmpty)
    }

    @Test("correctionWindow appends follow-up within window and resets after window")
    func naturalCorrectionWindow() async {
        let phone = MockPhone()
        let model = ScriptedModel { _, _ in [.done(summary: "ok")] }
        let clock = MutableClock(sleepUnitNs: 2_000_000)
        let loop = AgentLoop(
            phone: phone,
            model: model,
            config: AgentLoopConfig(outcomePause: 0.01, correctionWindow: 5.0, settling: InstantSettling(), startsWhileSpeaking: false),
            clock: clock
        )

        var iterator = loop.metrics.makeAsyncIterator()
        await loop.handle(utterance: "打开地图")
        _ = await iterator.next()

        // 2 seconds later (inside 5s correctionWindow)
        clock.advance(by: 2.0)
        await loop.handle(utterance: "不对，打开日历")
        _ = await iterator.next()

        // 10 seconds later (outside 5s correctionWindow)
        clock.advance(by: 10.0)
        await loop.handle(utterance: "查天气")
        _ = await iterator.next()

        let requests = await model.receivedRequests
        #expect(requests.count == 3)
        #expect(requests[0].instruction == "打开地图")
        #expect(requests[1].instruction == "打开地图\n不对，打开日历")
        #expect(requests[2].instruction == "查天气")
    }

    @Test("Zero hard step limits: executes 30+ model calls without limit error")
    func zeroHardStepLimit() async {
        let phone = MockPhone()
        let model = ScriptedModel { _, callCount in
            if callCount <= 30 {
                return [.swipe(.up)]
            }
            return [.done(summary: "reached step 31")]
        }
        let clock = MutableClock(sleepUnitNs: 1_000_000)
        let loop = AgentLoop(
            phone: phone,
            model: model,
            config: AgentLoopConfig(outcomePause: 0.01, settling: InstantSettling(), startsWhileSpeaking: false),
            clock: clock
        )

        var iterator = loop.metrics.makeAsyncIterator()
        await loop.handle(utterance: "一直往下翻直到找到")
        let metrics = await iterator.next()
        #expect(metrics?.outcome == .done)
        #expect(metrics?.actions == 30)
        #expect(metrics?.modelCalls == 31)
    }

    @Test("PixelDiffScreenSettling waits while frames animate and settles once consecutive frames match")
    func pixelDiffScreenSettlingWaitsForAnimation() async throws {
        func solidPNG(gray: UInt8) -> Data {
            #if canImport(CoreGraphics) && canImport(ImageIO)
            var bytes = [UInt8](repeating: gray, count: 16 * 16)
            let colorSpace = CGColorSpaceCreateDeviceGray()
            let data = NSMutableData()
            bytes.withUnsafeMutableBytes { raw in
                if let ctx = CGContext(
                    data: raw.baseAddress,
                    width: 16,
                    height: 16,
                    bitsPerComponent: 8,
                    bytesPerRow: 16,
                    space: colorSpace,
                    bitmapInfo: CGImageAlphaInfo.none.rawValue
                ), let image = ctx.makeImage(),
                   let dest = CGImageDestinationCreateWithData(data, "public.png" as CFString, 1, nil) {
                    CGImageDestinationAddImage(dest, image, nil)
                    CGImageDestinationFinalize(dest)
                }
            }
            return data as Data
            #else
            return Data([gray])
            #endif
        }

        let frameA = solidPNG(gray: 20)
        let frameB = solidPNG(gray: 140)
        let frameC = solidPNG(gray: 220)
        let frameC2 = solidPNG(gray: 221)

        if let diffAB = PixelDiffScreenSettling.meanAbsoluteDifference(between: frameA, and: frameB),
           let diffCC = PixelDiffScreenSettling.meanAbsoluteDifference(between: frameC, and: frameC2) {
            #expect(diffAB > 0.3)
            #expect(diffCC < 0.01)
        }

        actor SequencePhone: PhoneControl {
            let frames: [Data]
            var index = 0
            init(frames: [Data]) { self.frames = frames }
            func observe(includeImage: Bool) async throws -> Observation {
                let data = frames[min(index, frames.count - 1)]
                index += 1
                return Observation(jpeg: data, width: 720, height: 506, elements: [])
            }
            func perform(_ action: Action, decidedFrom observation: Observation) async throws {}
        }

        let phone = SequencePhone(frames: [frameA, frameB, frameC, frameC2])
        let clock = MutableClock(sleepUnitNs: 1_000_000)
        let settling = PixelDiffScreenSettling(timeout: 2.0, pollInterval: 0.1, initialDelay: 0.05)
        let settled = try await settling.settledLook(phone: phone, clock: clock)
        #expect(settled.jpeg == frameC2)
        #expect(await phone.index == 4)
    }

    @Test("AgentLoop reports per-action outcomes and survives RecoverableActionError without crashing")
    func agentLoopReportsOutcomesAndSurvivesRecoverableError() async {
        actor OutcomeTrackingModel: ActionModel {
            nonisolated let name = "outcome-tracking"
            private(set) var outcomes: [(Action, Bool, String?)] = []
            private var callCount = 0

            func recordActionOutcome(_ action: Action, succeeded: Bool, errorCode: String?) async {
                outcomes.append((action, succeeded, errorCode))
            }

            nonisolated func actions(for request: ModelRequest) -> AsyncThrowingStream<ModelEvent, Error> {
                AsyncThrowingStream { continuation in
                    Task {
                        let step = await self.nextStep()
                        if step == 1 {
                            continuation.yield(.action(.type(text: "微信")))
                        } else {
                            continuation.yield(.action(.done(summary: "recovered")))
                        }
                        continuation.yield(.finished(ModelTiming(firstTokenMs: 1, firstActionMs: 1, totalMs: 2)))
                        continuation.finish()
                    }
                }
            }

            private func nextStep() -> Int {
                callCount += 1
                return callCount
            }
        }

        actor RecoverablePhone: PhoneControl {
            func observe(includeImage: Bool) async throws -> Observation {
                Observation(jpeg: Data([0xFF]), width: 393, height: 852, elements: [])
            }
            func perform(_ action: Action, decidedFrom observation: Observation) async throws {
                if case .type(let text) = action, !text.utf8.allSatisfy({ (32...126).contains($0) }) {
                    throw RecoverableActionError(code: "non_ascii_unsupported", message: "Use pinyin")
                }
            }
        }

        let phone = RecoverablePhone()
        let model = OutcomeTrackingModel()
        let clock = MutableClock(sleepUnitNs: 1_000_000)
        let loop = AgentLoop(
            phone: phone,
            model: model,
            config: AgentLoopConfig(outcomePause: 0.01, settling: InstantSettling(), startsWhileSpeaking: false),
            clock: clock
        )

        var iterator = loop.metrics.makeAsyncIterator()
        await loop.handle(utterance: "输入微信")
        let metrics = await iterator.next()
        #expect(metrics?.outcome == .done)
        let outcomes = await model.outcomes
        #expect(outcomes.count == 1)
        #expect(outcomes[0].1 == false)
        #expect(outcomes[0].2 == "non_ascii_unsupported")
    }
}
