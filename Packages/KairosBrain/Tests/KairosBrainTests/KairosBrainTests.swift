import Foundation
import Testing
@testable import KairosBrain

// MARK: - Mock Transports

actor MockWebSocketTransport: WebSocketTransportProtocol {
    nonisolated let incoming: AsyncStream<WebSocketMessage>
    private let continuation: AsyncStream<WebSocketMessage>.Continuation

    private(set) var connectedURL: URL?
    private(set) var connectedHeaders: [String: String] = [:]
    private(set) var sentMessages: [WebSocketMessage] = []
    private(set) var pingCount: Int = 0
    private(set) var closed = false

    init() {
        (incoming, continuation) = AsyncStream.makeStream(of: WebSocketMessage.self)
    }

    func connect(url: URL, headers: [String: String]) async throws {
        connectedURL = url
        connectedHeaders = headers
    }

    func send(_ message: WebSocketMessage) async throws {
        sentMessages.append(message)
    }

    func sendPing() async throws {
        pingCount += 1
    }

    func close() async {
        closed = true
        continuation.finish()
    }

    func sentTexts() -> [String] {
        sentMessages.compactMap { msg in
            guard case .text(let text) = msg else { return nil }
            return text
        }
    }

    func pushServerText(_ text: String) {
        continuation.yield(.text(text))
    }
}

actor MockSkydiveTransport: SkydiveDataChannelTransport {
    nonisolated let incomingMessages: AsyncStream<Data>
    private let continuation: AsyncStream<Data>.Continuation

    private(set) var connectedToken: String?
    private(set) var viewportHistory: [(Int, Int)] = []
    private(set) var framesSent: [LiveScreenFrame] = []
    private(set) var sentChannelMessages: [Data] = []
    private(set) var isChannelOpen: Bool = false

    init() {
        (incomingMessages, continuation) = AsyncStream.makeStream(of: Data.self)
    }

    func connect(token: String, viewportWidth: Int, viewportHeight: Int) async throws {
        connectedToken = token
        viewportHistory.append((viewportWidth, viewportHeight))
        isChannelOpen = true
    }

    func sendDataChannelMessage(_ data: Data) async throws {
        sentChannelMessages.append(data)
    }

    func sendVideoFrame(_ frame: LiveScreenFrame) async throws {
        framesSent.append(frame)
    }

    func sendAudioPCM16(_ pcmData: Data, sampleRate: Int) async throws {}

    func updateVideoDimensions(width: Int, height: Int) async {
        viewportHistory.append((width, height))
    }

    func disconnect() async {
        isChannelOpen = false
        continuation.finish()
    }

    func pushServerData(_ data: Data) {
        continuation.yield(data)
    }
}

struct MockHTTPTransport: HTTPTransportProtocol {
    let statusCode: Int
    let bodyString: String

    func streamBytes(for request: URLRequest) async throws -> (AsyncThrowingStream<UInt8, Error>, HTTPURLResponse) {
        let response = HTTPURLResponse(
            url: request.url!,
            statusCode: statusCode,
            httpVersion: "HTTP/1.1",
            headerFields: ["Content-Type": "text/event-stream"]
        )!
        let bytes = Array(bodyString.utf8)
        let stream = AsyncThrowingStream<UInt8, Error> { cont in
            for b in bytes { cont.yield(b) }
            cont.finish()
        }
        return (stream, response)
    }
}

// MARK: - ActionLineParser & ActionPrompt Tests

@Suite("ActionLineParser & ActionPrompt")
struct ActionLineParserTests {
    @Test("Parses streamed action deltas, run-together actions, and point:[x,y]")
    func parsesStreamedDeltasAndPointFormat() {
        var parser = ActionLineParser()
        #expect(parser.feed("1. tap ") == [])
        #expect(parser.feed("3\n") == [.tap(element: 3)])
        #expect(parser.feed("point: [500, 250]\n") == [.tapPoint(x: 500, y: 250)])
        #expect(parser.feed("tap 38tap_xy 376 905\n") == [.tap(element: 38), .tapPoint(x: 376, y: 905)])
        #expect(parser.feed("tap 12, tap 14; swipe up\n") == [.tap(element: 12), .tap(element: 14), .swipe(.up)])
        #expect(parser.feed("type \"hello, tap 99\"\n") == [.type(text: "hello, tap 99")])
        #expect(parser.feed("confirm \"发送消息给张三\"\n") == [.confirm(what: "发送消息给张三")])
        #expect(parser.feed("done \"已完成\"") == [])
        #expect(parser.finish() == [.done(summary: "已完成")])
    }

    @Test("Ignores non-action prose lines")
    func ignoresProseLines() {
        var parser = ActionLineParser()
        let actions = parser.feed("Let me think about this.\ntap 5 would be great\nopen \"WeChat\"\n")
        #expect(actions == [.open(app: "WeChat")])
    }

    @Test("Normalizes coordinates between 0-1000 and screen points")
    func convertsNormalizedCoordinates() {
        let raw = Action.tapPoint(x: 500, y: 250)
        let screen = ModelCoordinates.normalized1000.toScreen(raw, width: 400, height: 800)
        #expect(screen == .tapPoint(x: 200, y: 200))
        let back = ModelCoordinates.normalized1000.fromScreen(screen, width: 400, height: 800)
        #expect(back == .tapPoint(x: 500, y: 250))
    }
}

// MARK: - SlidingWindowContextManager & QwenOmniRealtimeBrain Tests

@Suite("QwenOmniRealtimeBrain & Sliding Window")
struct QwenOmniRealtimeTests {
    @Test("Sliding window keeps goal, summary, and recent 4 frames; deletes old items after step 8")
    func slidingWindowEvictionAfterEightSteps() {
        var manager = SlidingWindowContextManager(
            goal: "帮我在美团点一份牛肉面",
            maxRetainedFrames: 4,
            cleanupThresholdSteps: 8
        )

        var deletedBeforeThreshold: [String] = []
        for i in 1...8 {
            let deleted = manager.recordStep(itemID: "img_\(i)", kind: .image, summaryNote: "step \(i)")
            deletedBeforeThreshold.append(contentsOf: deleted)
        }
        #expect(deletedBeforeThreshold.isEmpty)
        #expect(manager.framesKeptCount == 8)

        // Step 9 crosses > 8 threshold: evicts oldest 5 frames (img_1..img_5), keeping 4 (img_6..img_9).
        let deletedAt9 = manager.recordStep(itemID: "img_9", kind: .image, summaryNote: "step 9")
        #expect(deletedAt9 == ["img_1", "img_2", "img_3", "img_4", "img_5"])
        #expect(manager.framesKeptCount == 4)

        // Step 10 evicts img_6, keeping 4 (img_7..img_10).
        let deletedAt10 = manager.recordStep(itemID: "img_10", kind: .image, summaryNote: "step 10")
        #expect(deletedAt10 == ["img_6"])
        #expect(manager.framesKeptCount == 4)

        let compact = manager.compactContextText()
        #expect(compact.contains("Goal: 帮我在美团点一份牛肉面"))
        #expect(compact.contains("S10: step 10"))
    }

    @Test("Qwen sends presence_penalty=0, waits for committed before response.create, and evicts after step 8")
    func qwenProtocolHandshakeCommitGateAndEviction() async throws {
        let transport = MockWebSocketTransport()
        let secrets = InMemorySecretProvider([.dashscopeAPIKey: "test-dashscope-key"])
        let config = QwenOmniRealtimeConfig(
            presencePenalty: 0.0,
            keepaliveIntervalSeconds: 0.05,
            maxRetainedFrames: 3,
            cleanupThresholdSteps: 8
        )
        let brain = QwenOmniRealtimeBrain(config: config, transport: transport, secretProvider: secrets)

        try await brain.connect(configuration: LiveBrainSessionConfig(
            sessionID: "s-qwen-1",
            goal: "打开设置",
            viewportWidth: 400,
            viewportHeight: 800
        ))

        func parseJSONs(_ texts: [String]) -> [[String: Any]] {
            texts.compactMap {
                try? JSONSerialization.jsonObject(with: Data($0.utf8)) as? [String: Any]
            }
        }

        // Verify session.update has presence_penalty = 0
        let initialSent = parseJSONs(await transport.sentTexts())
        let sessionUpdate = initialSent.first { ($0["type"] as? String) == "session.update" }
        let sessionObj = sessionUpdate?["session"] as? [String: Any]
        #expect((sessionObj?["presence_penalty"] as? Double) == 0.0)

        // Verify commitAudioTurn waits for input_audio_buffer.committed before sending response.create when audio was appended
        try await brain.sendAudioPCM16(Data(repeating: 1, count: 320), sampleRate: 16_000)
        let commitTask = Task {
            try await brain.commitAudioTurn(userText: "打开设置")
        }
        try await Task.sleep(nanoseconds: 25_000_000)

        let beforeCommit = parseJSONs(await transport.sentTexts()).compactMap { $0["type"] as? String }
        #expect(beforeCommit.contains("input_audio_buffer.commit"))
        #expect(!beforeCommit.contains("response.create"))

        // Server acknowledges commit
        await transport.pushServerText(#"{"type":"input_audio_buffer.committed","item_id":"aud_1"}"#)
        try await commitTask.value

        let afterCommit = parseJSONs(await transport.sentTexts()).compactMap { $0["type"] as? String }
        #expect(afterCommit.contains("response.create"))

        // Push 9 frames to exceed > 8 steps and verify conversation.item.delete is sent
        for _ in 1...9 {
            try await brain.sendScreenFrame(LiveScreenFrame(jpegData: Data([0xFF, 0xD8]), width: 400, height: 800))
        }
        let allTypes = parseJSONs(await transport.sentTexts()).compactMap { $0["type"] as? String }
        #expect(allTypes.contains("conversation.item.delete"))
        #expect(await brain.framesKeptCount() == 3)

        // Verify keepalive ping ran
        try await Task.sleep(nanoseconds: 70_000_000)
        #expect(await transport.pingCount >= 1)

        // Verify point:[500, 250] 0-1000 coordinate decoding
        let pointAction = QwenOmniRealtimeBrain.decodeNormalizedPoint([500, 250], viewportWidth: 400, viewportHeight: 800)
        #expect(pointAction == .tapPoint(x: 200, y: 200))

        await brain.disconnect()
    }

    @Test("Qwen text-only turn sends input_text and response.create without empty audio commit deadlock")
    func qwenTextOnlyTurnSkipsEmptyAudioCommit() async throws {
        let transport = MockWebSocketTransport()
        let secrets = InMemorySecretProvider([.dashscopeAPIKey: "test-dashscope-key"])
        let brain = QwenOmniRealtimeBrain(transport: transport, secretProvider: secrets)

        try await brain.connect(configuration: LiveBrainSessionConfig(
            sessionID: "s-qwen-text",
            goal: "看看天气",
            viewportWidth: 400,
            viewportHeight: 800
        ))

        try await brain.commitAudioTurn(userText: "看看天气")

        let sentTypes = (await transport.sentTexts()).compactMap {
            (try? JSONSerialization.jsonObject(with: Data($0.utf8)) as? [String: Any])?["type"] as? String
        }
        #expect(!sentTypes.contains("input_audio_buffer.commit"))
        #expect(sentTypes.contains("conversation.item.create"))
        #expect(sentTypes.contains("response.create"))

        await brain.disconnect()
    }

    @Test("Decodes clear/rect no-op, exact drag, hold+release longPress, doubleTap, anchored horizontal scroll, and special keys")
    func skydiveFullActionVocabulary() async throws {
        var decoder = SkydiveCommandDecoder(width: 720, height: 506)

        // 1. computer.clear & computer.rect are no-ops
        #expect(try decoder.decode(["type": "computer.clear"]) == nil)
        #expect(try decoder.decode(["type": "computer.rect", "x": 10, "y": 10, "width": 100, "height": 50]) == nil)

        // 2. computer.click clamps to 0...(limit - 1), supports double-tap and right-click long-press
        #expect(try decoder.decode(["type": "computer.click", "x": 720, "y": 506]) == .tapPoint(x: 719, y: 505))
        #expect(try decoder.decode(["type": "computer.click", "x": 360, "y": 250, "count": 2]) == .doubleTapPoint(x: 360, y: 250))
        #expect(try decoder.decode(["type": "computer.click", "x": 360, "y": 250, "button": "right"]) == .longPressPoint(x: 360, y: 250, duration: 0.65))

        // 3. computer.drag preserves exact start/end coordinates (e.g. Control Center top-right pull-down)
        let ccDrag = try decoder.decode([
            "type": "computer.drag",
            "from": ["x": 690, "y": 8],
            "to": ["x": 690, "y": 260],
            "duration": 0.4,
        ])
        #expect(ccDrag == .drag(fromX: 690, fromY: 8, toX: 690, toY: 260, duration: 0.4))

        // 4. computer.hold + computer.release in place (< 8px) decodes to longPressPoint (never .swipe(.up))
        #expect(try decoder.decode(["type": "computer.hold", "x": 200, "y": 300]) == nil)
        let longPress = try decoder.decode(["type": "computer.release", "x": 203, "y": 302])
        #expect(longPress == .longPressPoint(x: 200, y: 300, duration: 0.65))

        // 5. computer.scroll horizontal does NOT fall back to command["y"] and keeps Y anchor fixed
        let hScroll = try decoder.decode(["type": "computer.scroll", "x": 400, "y": 320, "dx": -200, "dy": 0])
        if case let .drag(fromX, fromY, toX, toY, _) = hScroll {
            #expect(fromY == 320 && toY == 320)
            #expect(toX < fromX)
        } else {
            Issue.record("Expected horizontal .drag, got \(String(describing: hScroll))")
        }

        // 6. computer.scroll with only y coordinate (no dy) must NOT treat y as scroll delta
        #expect(throws: LiveBrainError.self) {
            _ = try decoder.decode(["type": "computer.scroll", "x": 400, "y": 320])
        }

        // 7. Special keys
        let expectedKeys: [(String, SpecialKey)] = [
            ("backspace", .backspace),
            ("delete", .delete),
            ("escape", .escape),
            ("tab", .tab),
            ("space", .space),
            ("up", .up),
            ("down", .down),
            ("left", .left),
            ("right", .right),
        ]
        for (raw, expected) in expectedKeys {
            #expect(try decoder.decode(["type": "computer.press", "key": raw]) == .key(expected))
        }
    }
}

// MARK: - ChatGPTSkydiveBrain Tests

@Suite("ChatGPTSkydiveBrain")
struct ChatGPTSkydiveBrainTests {
    @Test("Dynamically updates portrait/landscape viewport and accepts aged frames without kicking")
    func dynamicOrientationAndNoTimelyKick() async throws {
        let transport = MockSkydiveTransport()
        let secrets = InMemorySecretProvider([.chatgptSkydiveToken: "test-skydive-token"])
        let brain = ChatGPTSkydiveBrain(transport: transport, secretProvider: secrets)

        try await brain.connect(configuration: LiveBrainSessionConfig(
            sessionID: "s-sky-1",
            viewportWidth: 393,
            viewportHeight: 852
        ))

        // Send an old landscape frame (5 seconds old) — must NOT be rejected or disconnect!
        let landscapeFrame = LiveScreenFrame(
            jpegData: Data([0x01, 0x02]),
            width: 852,
            height: 393,
            capturedAt: Date().addingTimeInterval(-5.0)
        )
        try await brain.sendScreenFrame(landscapeFrame)

        let size = await brain.currentViewportSize()
        #expect(size.width == 852)
        #expect(size.height == 393)
        #expect(await transport.framesSent.count == 1)

        // Push a DataChannel 0 click command and verify it decodes in the new landscape dimensions
        let eventTask = Task<Action?, Never> {
            for await event in brain.events {
                if case .action(_, let action) = event {
                    return action
                }
            }
            return nil
        }

        let eventData = try JSONSerialization.data(withJSONObject: [
            "type": "computer.commands",
            "updates": [
                [
                    "op": "ready",
                    "command_id": "cmd-1",
                    "command": ["type": "computer.click", "x": 600.0, "y": 200.0],
                ],
            ],
        ])
        await transport.pushServerData(eventData)

        let decoded = await eventTask.value
        #expect(decoded == .tapPoint(x: 600, y: 200))

        try await brain.sendCommandResults([LiveCommandReceipt(commandID: "cmd-1", succeeded: true)])
        #expect(await transport.sentChannelMessages.count == 1)

        await brain.disconnect()
    }

    @Test("Never sends conversation.item.create and filters stale/unissued command_ids")
    func skydiveComputerProfileProtocolGuards() async throws {
        let transport = MockSkydiveTransport()
        let secrets = InMemorySecretProvider([.chatgptSkydiveToken: "test-skydive-token"])
        let brain = ChatGPTSkydiveBrain(transport: transport, secretProvider: secrets)

        try await brain.connect(configuration: LiveBrainSessionConfig(
            sessionID: "s-sky-2",
            viewportWidth: 720,
            viewportHeight: 1048
        ))

        // commitAudioTurn must be a no-op on Skydive's computer-profile DataChannel.
        try await brain.commitAudioTurn(userText: "返回桌面")
        #expect(await transport.sentChannelMessages.isEmpty)

        // Attempting to send a stale/unissued command_id must be silently skipped (never triggers "Command was not issued.").
        try await brain.sendCommandResults([LiveCommandReceipt(commandID: "cmd-stale-from-prev-session", succeeded: true)])
        #expect(await transport.sentChannelMessages.isEmpty)

        await brain.disconnect()
    }

    @Test("Acknowledges computer.label as succeeded, unsupported commands as execution_failed, and survives non-fatal error events")
    func skydiveLabelUnsupportedAndNonFatalErrors() async throws {
        let transport = MockSkydiveTransport()
        let secrets = InMemorySecretProvider([.chatgptSkydiveToken: "test-skydive-token"])
        let brain = ChatGPTSkydiveBrain(transport: transport, secretProvider: secrets)

        try await brain.connect(configuration: LiveBrainSessionConfig(
            sessionID: "s-sky-3",
            viewportWidth: 720,
            viewportHeight: 1048
        ))

        let collected = Task<[LiveBrainEvent], Never> {
            var list: [LiveBrainEvent] = []
            for await event in brain.events {
                list.append(event)
                if case .action(_, .home) = event {
                    break
                }
            }
            return list
        }

        // 1. computer.label -> immediate succeeded receipt
        let labelData = try JSONSerialization.data(withJSONObject: [
            "type": "computer.commands",
            "updates": [
                ["op": "ready", "command_id": "cmd-label-1", "command": ["type": "computer.label", "text": "Home"]],
            ],
        ])
        await transport.pushServerData(labelData)

        // 2. unknown command -> immediate execution_failed receipt (no fatal disconnect)
        let unknownData = try JSONSerialization.data(withJSONObject: [
            "type": "computer.commands",
            "updates": [
                ["op": "ready", "command_id": "cmd-unknown-1", "command": ["type": "computer.alien_op"]],
            ],
        ])
        await transport.pushServerData(unknownData)

        // 3. non-fatal server error while channel is still open -> emits .error, does NOT disconnect
        let errData = try JSONSerialization.data(withJSONObject: [
            "type": "error",
            "error": ["message": "Transient protocol warning"],
        ])
        await transport.pushServerData(errData)

        // 4. subsequent home command still works cleanly!
        let homeData = try JSONSerialization.data(withJSONObject: [
            "type": "computer.commands",
            "updates": [
                ["op": "ready", "command_id": "cmd-home-1", "command": ["type": "computer.press", "key": "home"]],
            ],
        ])
        await transport.pushServerData(homeData)

        let events = await collected.value
        #expect(events.contains(.error("Transient protocol warning")))
        #expect(events.contains(.action(commandID: "cmd-home-1", action: .home)))
        #expect(!events.contains { if case .disconnected = $0 { return true } else { return false } })

        // Verify the two immediate receipts sent over DataChannel 0
        let sent = await transport.sentChannelMessages
        #expect(sent.count == 2)
        let r0 = try JSONSerialization.jsonObject(with: sent[0]) as? [String: Any]
        let r0Item = (r0?["results"] as? [[String: Any]])?.first
        #expect(r0Item?["command_id"] as? String == "cmd-label-1")
        #expect(r0Item?["status"] as? String == "succeeded")

        let r1 = try JSONSerialization.jsonObject(with: sent[1]) as? [String: Any]
        let r1Item = (r1?["results"] as? [[String: Any]])?.first
        #expect(r1Item?["command_id"] as? String == "cmd-unknown-1")
        #expect(r1Item?["status"] as? String == "failed")
        #expect(r1Item?["code"] as? String == "execution_failed")

        await brain.disconnect()
    }

    @Test("Dynamic fold/unfold viewport resize and multi-step home -> spotlight -> type -> enter -> click sequence")
    func skydiveDynamicFoldUnfoldAndMultiStepSequence() async throws {
        let transport = MockSkydiveTransport()
        let secrets = InMemorySecretProvider([.chatgptSkydiveToken: "test-skydive-token"])
        let brain = ChatGPTSkydiveBrain(transport: transport, secretProvider: secrets)

        // Start connected with folded/default portrait viewport, then switch to unfolded iPhone Duo landscape (720x506).
        try await brain.connect(configuration: LiveBrainSessionConfig(
            sessionID: "s-sky-duo",
            viewportWidth: 720,
            viewportHeight: 1560
        ))
        await brain.updateViewportSize(width: 720, height: 506)
        let landscapeVP = await brain.currentViewportSize()
        #expect(landscapeVP.width == 720 && landscapeVP.height == 506)

        let collected = Task<[Action], Never> {
            var actions: [Action] = []
            for await event in brain.events {
                if case .action(_, let action) = event {
                    actions.append(action)
                    if actions.count == 5 { break }
                }
            }
            return actions
        }

        let cmds: [[String: Any]] = [
            ["op": "ready", "command_id": "cmd-1", "command": ["type": "computer.press", "key": "home"]],
            ["op": "ready", "command_id": "cmd-2", "command": ["type": "computer.hotkey", "name": "spotlight"]],
            ["op": "ready", "command_id": "cmd-3", "command": ["type": "computer.text", "text": "WeChat"]],
            ["op": "ready", "command_id": "cmd-4", "command": ["type": "computer.press", "key": "enter"]],
            ["op": "ready", "command_id": "cmd-5", "command": ["type": "computer.click", "x": 640, "y": 480]],
        ]
        for item in cmds {
            let data = try JSONSerialization.data(withJSONObject: ["type": "computer.commands", "updates": [item]])
            await transport.pushServerData(data)
        }

        let actions = await collected.value
        #expect(actions == [
            .home,
            .drag(fromX: 360, fromY: 152, toX: 360, toY: 390, duration: 0.35),
            .type(text: "WeChat"),
            .enter,
            .tapPoint(x: 640, y: 480),
        ])

        // Verify fold back to 720x1048 accepts y > 506 without stale landscape clamping.
        await brain.updateViewportSize(width: 720, height: 1048)
        let foldedTask = Task<Action?, Never> {
            for await event in brain.events {
                if case .action(_, let action) = event { return action }
            }
            return nil
        }
        let foldedClick = try JSONSerialization.data(withJSONObject: [
            "type": "computer.commands",
            "updates": [
                ["op": "ready", "command_id": "cmd-6", "command": ["type": "computer.click", "x": 360, "y": 900]],
            ],
        ])
        await transport.pushServerData(foldedClick)
        let foldedAction = await foldedTask.value
        #expect(foldedAction == .tapPoint(x: 360, y: 900))

        await brain.disconnect()
    }

    @Test("Decodes clear/rect no-op, exact drag, hold+release longPress, doubleTap, anchored horizontal scroll, and special keys")
    func skydiveFullActionVocabulary() async throws {
        var decoder = SkydiveCommandDecoder(width: 720, height: 506)

        // 1. computer.clear & computer.rect are no-ops
        #expect(try decoder.decode(["type": "computer.clear"]) == nil)
        #expect(try decoder.decode(["type": "computer.rect", "x": 10, "y": 10, "width": 100, "height": 50]) == nil)

        // 2. computer.click clamps to 0...(limit - 1), supports double-tap and right-click long-press
        #expect(try decoder.decode(["type": "computer.click", "x": 720, "y": 506]) == .tapPoint(x: 719, y: 505))
        #expect(try decoder.decode(["type": "computer.click", "x": 360, "y": 250, "count": 2]) == .doubleTapPoint(x: 360, y: 250))
        #expect(try decoder.decode(["type": "computer.click", "x": 360, "y": 250, "button": "right"]) == .longPressPoint(x: 360, y: 250, duration: 0.65))

        // 3. computer.drag preserves exact start/end coordinates (e.g. Control Center top-right pull-down)
        let ccDrag = try decoder.decode([
            "type": "computer.drag",
            "from": ["x": 690, "y": 8],
            "to": ["x": 690, "y": 260],
            "duration": 0.4,
        ])
        #expect(ccDrag == .drag(fromX: 690, fromY: 8, toX: 690, toY: 260, duration: 0.4))

        // 4. computer.hold + computer.release in place (< 8px) decodes to longPressPoint (never .swipe(.up))
        #expect(try decoder.decode(["type": "computer.hold", "x": 200, "y": 300]) == nil)
        let longPress = try decoder.decode(["type": "computer.release", "x": 203, "y": 302])
        #expect(longPress == .longPressPoint(x: 200, y: 300, duration: 0.65))

        // 5. computer.scroll horizontal does NOT fall back to command["y"] and keeps Y anchor fixed
        let hScroll = try decoder.decode(["type": "computer.scroll", "x": 400, "y": 320, "dx": -200, "dy": 0])
        if case let .drag(fromX, fromY, toX, toY, _) = hScroll {
            #expect(fromY == 320 && toY == 320)
            #expect(toX < fromX)
        } else {
            Issue.record("Expected horizontal .drag, got \(String(describing: hScroll))")
        }

        // 6. computer.scroll with only y coordinate (no dy) must NOT treat y as scroll delta
        #expect(throws: LiveBrainError.self) {
            _ = try decoder.decode(["type": "computer.scroll", "x": 400, "y": 320])
        }

        // 7. Special keys
        let expectedKeys: [(String, SpecialKey)] = [
            ("backspace", .backspace),
            ("delete", .delete),
            ("escape", .escape),
            ("tab", .tab),
            ("space", .space),
            ("up", .up),
            ("down", .down),
            ("left", .left),
            ("right", .right),
        ]
        for (raw, expected) in expectedKeys {
            #expect(try decoder.decode(["type": "computer.press", "key": raw]) == .key(expected))
        }
    }
}

// MARK: - GeminiQuotaLedger & GeminiLiveDuplexBrain Tests

@Suite("GeminiQuotaLedger & GeminiLiveDuplexBrain")
struct GeminiLiveDuplexTests {
    @Test("Charges $0.105/min per second and deducts from $100 pool with 0 hard cutoffs")
    func geminiPerSecondBillingAndNoHardCutoff() async {
        let ledger = GeminiQuotaLedger(initialCreditUSD: 100.0, ratePerMinuteUSD: 0.105)
        let after1Min = await ledger.charge(seconds: 60.0)
        #expect(abs(after1Min.usedUSD - 0.105) < 1e-9)
        #expect(abs(after1Min.remainingUSD - 99.895) < 1e-9)

        // Even beyond $100, ledger tracks transparently without throwing or cutting off
        let afterHuge = await ledger.charge(seconds: 60_000.0)
        #expect(afterHuge.remainingUSD < 0)
        #expect(afterHuge.usedSeconds == 60_060.0)
    }
}

// MARK: - LocalQwenVLBrain Tests

@Suite("LocalQwenVLBrain")
struct LocalQwenVLBrainTests {
    @Test("Streams SSE actions from LAN OpenAI-compatible endpoint with 0 CNY cost")
    func localQwenVLStreamsActions() async throws {
        let sse = """
        data: {"choices":[{"delta":{"content":"point: [500, 500]\\n"}}]}

        data: {"choices":[{"delta":{"content":"done \\"点击完成\\"\\n"}}],"usage":{"prompt_tokens":120,"completion_tokens":14}}

        data: [DONE]

        """
        let brain = LocalQwenVLBrain(
            config: LocalQwenVLConfig(model: "Qwen3-VL-2B", coordinates: .normalized1000),
            httpTransport: MockHTTPTransport(statusCode: 200, bodyString: sse)
        )
        let obs = Observation(jpeg: Data([0xFF]), width: 400, height: 800, elements: [])
        let req = ModelRequest(instruction: "点中间", observation: obs)

        var receivedActions: [Action] = []
        var timing: ModelTiming?
        for try await event in brain.actions(for: req) {
            switch event {
            case .action(let action): receivedActions.append(action)
            case .finished(let t): timing = t
            }
        }
        #expect(receivedActions == [.tapPoint(x: 200, y: 400), .done(summary: "点击完成")])
        #expect(timing?.promptTokens == 120)
        #expect(timing?.completionTokens == 14)
    }
}

// MARK: - KairosDiagnosticsLogger Tests

@Suite("KairosDiagnosticsLogger")
struct KairosDiagnosticsLoggerTests {
    @Test("Records full turn diagnostics and exports valid JSONL file")
    func recordsAndExportsJSONL() async throws {
        let logger = KairosDiagnosticsLogger()
        await logger.record(DiagnosticsTurnRecord(
            sessionID: "sess-42",
            brain: .qwenOmniRealtime,
            turn: 1,
            latencyMs: LatencyMetrics(capture: 18.5, ttft: 240.0, exec: 65.2),
            tokens: ModalityTokens(textInput: 300, textOutput: 25, imageInput: 512, audioInput: 120, audioOutput: 80),
            contextFramesKept: 4,
            costCNYEst: 0.012,
            actions: ["tap_xy 200 400", "done \"ok\""],
            droppedByFence: 1
        ))
        await logger.record(DiagnosticsTurnRecord(
            sessionID: "sess-42",
            brain: .localQwenVL,
            turn: 2,
            latencyMs: LatencyMetrics(capture: 12.0, ttft: 110.0, exec: 40.0),
            tokens: ModalityTokens(textInput: 150, textOutput: 10),
            contextFramesKept: 1,
            costCNYEst: 0.0,
            actions: ["swipe up"],
            droppedByFence: 0
        ))

        let exportURL = FileManager.default.temporaryDirectory
            .appendingPathComponent("kairos-diag-\(UUID().uuidString).jsonl")
        defer { try? FileManager.default.removeItem(at: exportURL) }

        try await logger.exportJSONL(to: exportURL)
        let contents = try String(contentsOf: exportURL, encoding: .utf8)
        let lines = contents.split(separator: "\n")
        #expect(lines.count == 2)

        let firstJSON = try JSONSerialization.jsonObject(with: Data(lines[0].utf8)) as? [String: Any]
        #expect(firstJSON?["session_id"] as? String == "sess-42")
        #expect(firstJSON?["brain"] as? String == "qwen_omni_realtime")
        #expect(firstJSON?["turn"] as? Int == 1)
        #expect(firstJSON?["context_frames_kept"] as? Int == 4)
        #expect(firstJSON?["dropped_by_fence"] as? Int == 1)
        #expect((firstJSON?["cost_cny_est"] as? Double) == 0.012)
        let latency = firstJSON?["latency_ms"] as? [String: Any]
        #expect(latency?["ttft"] as? Double == 240.0)
        let tokens = firstJSON?["tokens"] as? [String: Any]
        #expect(tokens?["image_input"] as? Int == 512)
        #expect(tokens?["audio_output"] as? Int == 80)

        #expect(abs(await logger.totalEstimatedCostCNY() - 0.012) < 1e-9)
        #expect(await logger.totalTokens() == 1197)
    }
}

// MARK: - KairosLogStore Tests

@Suite("KairosLogStore")
struct KairosLogStoreTests {
    @Test("Redacts Bearer tokens, cookies, JWTs, API keys, and sensitive metadata keys")
    func redactsSecretsBeforeStorageAndExport() throws {
        let dir = FileManager.default.temporaryDirectory.appendingPathComponent("kairos-log-test-\(UUID().uuidString)")
        defer { try? FileManager.default.removeItem(at: dir) }
        let fileURL = dir.appendingPathComponent("diag.jsonl")

        let store = KairosLogStore(maxEntries: 60, fileURL: fileURL)
        let entry = store.append(
            category: .webrtc,
            level: .info,
            source: "Test",
            message: "Authorization: Bearer supersecret123456 Cookie=sess_abc999 key=eyJhbGciOiJIUzI1NiJ9.eyJzdWIiOiIxMjM0NTY3ODkwIn0.signature123456",
            metadata: [
                "authorization": "Bearer leaked_value",
                "access_token": "tok_secret_value",
                "status": "200"
            ]
        )

        #expect(!entry.message.contains("supersecret123456"))
        #expect(!entry.message.contains("sess_abc999"))
        #expect(!entry.message.contains("eyJhbGciOiJIUzI1NiJ9"))
        #expect(entry.message.contains("[REDACTED]"))
        #expect(entry.metadata["authorization"] == "[REDACTED]")
        #expect(entry.metadata["access_token"] == "[REDACTED]")
        #expect(entry.metadata["status"] == "200")

        let exportedURL = try store.exportJSONLFile(directory: dir)
        let exported = try String(contentsOf: exportedURL, encoding: .utf8)
        #expect(!exported.contains("supersecret123456"))
        #expect(!exported.contains("leaked_value"))
        #expect(exported.contains("\"category\":\"webrtc\""))
    }

    @Test("Enforces ring buffer capacity and supports clearing")
    func ringBufferAndClear() {
        let store = KairosLogStore(maxEntries: 50, fileURL: nil)
        for i in 0..<75 {
            store.append(category: .loop, level: .debug, source: "RingTest", message: "entry-\(i)")
        }
        let snap = store.snapshot()
        #expect(snap.count == 50)
        #expect(snap.first?.message == "entry-25")
        #expect(snap.last?.message == "entry-74")

        store.clear()
        #expect(store.snapshot().isEmpty)
    }
}

// MARK: - Skydive Screen Annotation Tests

@Suite("ChatGPTSkydiveBrain Annotations")
struct SkydiveAnnotationTests {
    @Test("Extracts and forwards computer.label.updated, computer.label, computer.ink, and acknowledges computer.rect")
    func forwardsLabelsAndInkAndAcknowledgesRect() async throws {
        let transport = MockSkydiveTransport()
        let secrets = InMemorySecretProvider([.chatgptSkydiveToken: "test-skydive-token"])
        let brain = ChatGPTSkydiveBrain(transport: transport, secretProvider: secrets)

        try await brain.connect(configuration: LiveBrainSessionConfig(
            sessionID: "s-ann-1",
            goal: "测试屏幕标注",
            viewportWidth: 720,
            viewportHeight: 1560
        ))

        let collected = Task<[LiveBrainEvent], Never> {
            var list: [LiveBrainEvent] = []
            for await event in brain.events {
                list.append(event)
                if case .disconnected = event { break }
            }
            return list
        }

        // 1) Top-level computer.label.updated
        let labelUpdated: [String: Any] = [
            "type": "computer.label.updated",
            "title": "正在查找联系人"
        ]
        await transport.pushServerData(try JSONSerialization.data(withJSONObject: labelUpdated))

        // 2) computer.commands batch containing computer.label, computer.ink (reply, [done], [help], non-text), and computer.rect
        let batch: [String: Any] = [
            "type": "computer.commands",
            "updates": [
                [
                    "op": "ready",
                    "command_id": "cmd_lbl",
                    "command": ["type": "computer.label", "text": "已打开人马"]
                ],
                [
                    "op": "ready",
                    "command_id": "cmd_ink_reply",
                    "command": [
                        "type": "computer.ink",
                        "ink": ["tool": "text1", "text": "已帮你找到未读消息"]
                    ]
                ],
                [
                    "op": "ready",
                    "command_id": "cmd_ink_done",
                    "command": [
                        "type": "computer.ink",
                        "ink": ["tool": "text", "text": "[done] 消息已发送"]
                    ]
                ],
                [
                    "op": "ready",
                    "command_id": "cmd_ink_help",
                    "command": [
                        "type": "computer.ink",
                        "tool": "text1",
                        "text": "[help] 请确认收件人"
                    ]
                ],
                [
                    "op": "ready",
                    "command_id": "cmd_ink_draw",
                    "command": [
                        "type": "computer.ink",
                        "ink": ["tool": "pen", "text": "ignored"]
                    ]
                ],
                [
                    "op": "ready",
                    "command_id": "cmd_rect",
                    "command": ["type": "computer.rect", "x": 10, "y": 20, "width": 100, "height": 50]
                ]
            ]
        ]
        await transport.pushServerData(try JSONSerialization.data(withJSONObject: batch))

        try await Task.sleep(for: .milliseconds(100))
        await brain.disconnect()
        let events = await collected.value

        #expect(events.contains(.annotation(text: "正在查找联系人", kind: .label)))
        #expect(events.contains(.annotation(text: "已打开人马", kind: .label)))
        #expect(events.contains(.annotation(text: "已帮你找到未读消息", kind: .reply)))
        #expect(events.contains(.annotation(text: "消息已发送", kind: .done)))
        #expect(events.contains(.annotation(text: "请确认收件人", kind: .help)))
        #expect(!events.contains(.annotation(text: "ignored", kind: .reply)))

        // Verify all 6 command IDs in computer.commands received succeeded receipts.
        let sentMessages = await transport.sentChannelMessages
        #expect(!sentMessages.isEmpty)
        var succeededIDs = Set<String>()
        for data in sentMessages {
            if let obj = try? JSONSerialization.jsonObject(with: data) as? [String: Any],
               obj["type"] as? String == "computer.command.results",
               let results = obj["results"] as? [[String: Any]] {
                for r in results where r["status"] as? String == "succeeded" {
                    if let id = r["command_id"] as? String {
                        succeededIDs.insert(id)
                    }
                }
            }
        }
        #expect(succeededIDs == ["cmd_lbl", "cmd_ink_reply", "cmd_ink_done", "cmd_ink_help", "cmd_ink_draw", "cmd_rect"])
    }

    @Test("Extracts normalized screenHighlight regions from computer.rect, computer.move, and computer.ink")
    func extractsScreenHighlightsForRectMoveAndInk() async throws {
        var decoder = SkydiveCommandDecoder(width: 720, height: 1440)

        // 1. computer.rect with x, y, width, height + label
        let rectPayload: [String: Any] = [
            "type": "computer.rect",
            "x": 180,
            "y": 360,
            "width": 360,
            "height": 144,
            "label": "点击发送按钮"
        ]
        let rectHit = try #require(decoder.extractHighlight(from: rectPayload))
        #expect(abs(rectHit.region.x - 0.25) < 0.001)
        #expect(abs(rectHit.region.y - 0.25) < 0.001)
        #expect(abs(rectHit.region.width - 0.50) < 0.001)
        #expect(abs(rectHit.region.height - 0.10) < 0.001)
        #expect(!rectHit.region.isPoint)
        #expect(rectHit.label == "点击发送按钮")

        // 2. computer.move point highlight
        _ = try decoder.decode(["type": "computer.move", "x": 360, "y": 720])
        let moveHit = try #require(decoder.extractHighlight(from: ["type": "computer.move", "x": 360, "y": 720]))
        #expect(abs(moveHit.region.x - 0.5) < 0.001)
        #expect(abs(moveHit.region.y - 0.5) < 0.001)
        #expect(moveHit.region.isPoint)

        // 3. computer.ink with coordinates + Chinese text
        let inkPayload: [String: Any] = [
            "type": "computer.ink",
            "ink": [
                "tool": "text1",
                "text": "这里是输入框",
                "x": 72,
                "y": 1080,
                "w": 576,
                "h": 72
            ]
        ]
        let inkHit = try #require(decoder.extractHighlight(from: inkPayload))
        #expect(abs(inkHit.region.x - 0.10) < 0.001)
        #expect(abs(inkHit.region.y - 0.75) < 0.001)
        #expect(abs(inkHit.region.width - 0.80) < 0.001)
        #expect(abs(inkHit.region.height - 0.05) < 0.001)
        #expect(inkHit.label == "这里是输入框")

        // 4. End-to-end streaming through ChatGPTSkydiveBrain yields .screenHighlight
        let transport = MockSkydiveTransport()
        let secrets = InMemorySecretProvider([.chatgptSkydiveToken: "test-skydive-token"])
        let brain = ChatGPTSkydiveBrain(transport: transport, secretProvider: secrets)
        let collected = Task<[LiveBrainEvent], Never> {
            var out: [LiveBrainEvent] = []
            for await ev in brain.events {
                out.append(ev)
                if case .disconnected = ev { break }
            }
            return out
        }
        try await brain.connect(configuration: LiveBrainSessionConfig(viewportWidth: 720, viewportHeight: 1440))
        let batch: [String: Any] = [
            "type": "computer.commands",
            "updates": [
                ["op": "ready", "command_id": "cmd_r1", "command": rectPayload],
                ["op": "ready", "command_id": "cmd_m1", "command": ["type": "computer.move", "x": 360, "y": 720]],
                ["op": "ready", "command_id": "cmd_i1", "command": inkPayload]
            ]
        ]
        await transport.pushServerData(try JSONSerialization.data(withJSONObject: batch))
        try await Task.sleep(for: .milliseconds(100))
        await brain.disconnect()
        let events = await collected.value

        let highlights = events.compactMap { event -> (LiveScreenRegion, String?)? in
            if case .screenHighlight(let r, let l) = event { return (r, l) }
            return nil
        }
        #expect(highlights.count == 3)
        #expect(highlights[0].1 == "点击发送按钮")
        #expect(highlights[1].0.isPoint == true)
        #expect(highlights[2].1 == "这里是输入框")
    }
}
