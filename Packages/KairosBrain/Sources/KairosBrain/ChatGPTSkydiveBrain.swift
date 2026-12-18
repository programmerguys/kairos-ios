import Foundation

/// Transport abstraction for WebRTC + DataChannel 0 used by `ChatGPTSkydiveBrain`.
/// The host iOS app injects its `RTCPeerConnection` / `RTCDataChannel(channelId: 0)` wrapper;
/// unit tests inject an in-memory mock transport.
public protocol SkydiveDataChannelTransport: Sendable {
    var incomingMessages: AsyncStream<Data> { get }
    var isChannelOpen: Bool { get async }

    func connect(token: String, viewportWidth: Int, viewportHeight: Int) async throws
    func sendDataChannelMessage(_ data: Data) async throws
    func sendVideoFrame(_ frame: LiveScreenFrame) async throws
    func sendAudioPCM16(_ pcmData: Data, sampleRate: Int) async throws
    func updateVideoDimensions(width: Int, height: Int) async
    func disconnect() async
}

/// Decodes ChatGPT Skydive DataChannel 0 `computer.*` commands into Kairos `Action` values.
///
/// Adapted from `skydive-ios/Examples/CellUseDemo/GlideCommands.swift`:
/// - Completely removes portrait-only locks, `timely()` / 1.5s frame-age rejection, and `look` kicks.
/// - Dynamically updates `width` / `height` on portrait <-> landscape transitions without breaking the session.
public struct SkydiveCommandDecoder: Sendable {
    public private(set) var width: Int
    public private(set) var height: Int
    public var cursorX: Double?
    public var cursorY: Double?
    public private(set) var dragStart: (x: Double, y: Double)?

    public init(width: Int = 720, height: Int = 1560) {
        self.width = max(1, width)
        self.height = max(1, height)
    }

    /// Dynamically updates viewport dimensions when screen orientation or size changes.
    public mutating func updateViewport(width: Int, height: Int) {
        let newWidth = max(1, width)
        let newHeight = max(1, height)
        if let x = cursorX {
            cursorX = min(Double(newWidth - 1), max(0, x * Double(newWidth) / Double(self.width)))
        }
        if let y = cursorY {
            cursorY = min(Double(newHeight - 1), max(0, y * Double(newHeight) / Double(self.height)))
        }
        self.width = newWidth
        self.height = newHeight
    }

    public static func requestsHome(_ command: [String: Any]) -> Bool {
        guard command["modifiers"] == nil || (command["modifiers"] as? [Any])?.isEmpty == true else { return false }
        switch command["type"] as? String {
        case "computer.press":
            return (command["key"] as? String)?.lowercased() == "home"
        case "computer.hotkey":
            let keys = command["keys"] as? [String]
            guard keys == nil || keys?.count == 1 else { return false }
            let name = (command["name"] as? String ?? keys?.first ?? "").lowercased()
            return name == "home" || name == "show_desktop"
        default:
            return false
        }
    }

    /// Decodes a single `command` dictionary from a `computer.commands` update into a Kairos `Action`.
    /// Returns `nil` for no-op cursor positioning (`computer.move`) or `computer.inspect`.
    public mutating func decode(_ command: [String: Any]) throws -> Action? {
        guard let kind = command["type"] as? String else {
            throw LiveBrainError.unsupportedCommand("Missing command type")
        }

        if Self.requestsHome(command) {
            return .home
        }

        switch kind {
        case "computer.wait", "computer.sleep":
            let seconds = (command["duration"] ?? command["seconds"]) as? Double
                ?? ((command["ms"] as? Double ?? 250) / 1000.0)
            return .wait(seconds: max(0, seconds))

        case "computer.inspect", "computer.label":
            return nil

        case "computer.hotkey":
            if (command["name"] as? String)?.lowercased() == "spotlight" {
                return .swipe(.down)
            }
            throw LiveBrainError.unsupportedCommand("Unsupported computer.hotkey")

        case "computer.confirm":
            let reason = (command["reason"] ?? command["message"] ?? command["description"]) as? String
                ?? "Confirm sensitive action"
            return .confirm(what: reason)

        case "computer.move", "computer.click":
            let x = try axis(command["x"], previous: cursorX, limit: width)
            let y = try axis(command["y"], previous: cursorY, limit: height)
            cursorX = x
            cursorY = y
            if kind == "computer.move" { return nil }
            guard let x, let y else {
                throw LiveBrainError.unsupportedCommand("Click missing coordinates")
            }
            return .tapPoint(x: x.rounded(), y: y.rounded())

        case "computer.drag", "computer.hold":
            let from = command["from"] as? [String: Any]
            guard let startX = try axis(from?["x"], previous: cursorX, limit: width),
                  let startY = try axis(from?["y"], previous: cursorY, limit: height)
            else {
                throw LiveBrainError.unsupportedCommand("Drag missing start coordinates")
            }
            let end = command["to"] as? [String: Any] ?? command
            if end["x"] == nil && end["y"] == nil {
                dragStart = (startX, startY)
                cursorX = startX
                cursorY = startY
                return nil
            }
            dragStart = nil
            guard let endX = try axis(end["x"], previous: startX, limit: width),
                  let endY = try axis(end["y"], previous: startY, limit: height)
            else {
                throw LiveBrainError.unsupportedCommand("Drag missing end coordinates")
            }
            cursorX = endX
            cursorY = endY
            return .swipe(direction(fromX: startX, fromY: startY, toX: endX, toY: endY))

        case "computer.release":
            defer { dragStart = nil }
            guard let start = dragStart, let x = cursorX, let y = cursorY else { return nil }
            return .swipe(direction(fromX: start.x, fromY: start.y, toX: x, toY: y))

        case "computer.scroll":
            let dx = (command["dx"] ?? command["delta_x"]) as? Double ?? 0
            let dy = (command["dy"] ?? command["delta_y"] ?? command["y"]) as? Double ?? 0
            if abs(dx) > abs(dy) {
                return .swipe(dx < 0 ? .left : .right)
            }
            guard dy != 0 else { throw LiveBrainError.unsupportedCommand("Zero scroll delta") }
            return .swipe(dy < 0 ? .up : .down)

        case "computer.text":
            return .type(text: command["text"] as? String ?? "")

        case "computer.press":
            if let key = (command["key"] as? String)?.lowercased(), key == "enter" || key == "return" {
                return .enter
            }
            if let char = command["character"] as? String, !char.isEmpty {
                return .type(text: char)
            }
            throw LiveBrainError.unsupportedCommand("Unsupported computer.press")

        default:
            throw LiveBrainError.unsupportedCommand(kind)
        }
    }

    private func axis(_ value: Any?, previous: Double?, limit: Int) throws -> Double? {
        guard let value else { return previous }
        let dict = value as? [String: Any]
        var result = (value as? NSNumber)?.doubleValue ?? (dict?["absolute"] as? NSNumber)?.doubleValue
        if let delta = (dict?["relative"] as? NSNumber)?.doubleValue, let previous {
            result = previous + delta
        }
        guard let result, result.isFinite else {
            throw LiveBrainError.unsupportedCommand("Non-finite coordinate")
        }
        return min(Double(limit), max(0, result))
    }

    private func direction(fromX: Double, fromY: Double, toX: Double, toY: Double) -> SwipeDirection {
        let dx = toX - fromX
        let dy = toY - fromY
        if abs(dx) > abs(dy) {
            return dx > 0 ? .right : .left
        }
        return dy > 0 ? .down : .up
    }
}

/// Default primary brain: ChatGPT Skydive over WebRTC + DataChannel 0.
///
/// Key improvements over `GlideLive.swift`:
/// 1. Protocol layer cleanly separated from `WebRTC.framework` and UI models.
/// 2. Completely removes `timely()` clock rejection and `look` / orientation kick logic.
/// 3. Dynamically adapts to portrait/landscape viewport dimension changes without interrupting the session.
public actor ChatGPTSkydiveBrain: LiveBrainProtocol {
    public nonisolated let providerID: BrainProviderID = .chatgptSkydive
    public nonisolated let modelName: String
    public nonisolated let events: AsyncStream<LiveBrainEvent>

    private let continuation: AsyncStream<LiveBrainEvent>.Continuation
    private let transport: any SkydiveDataChannelTransport
    private let secretProvider: any KeychainSecretProvider

    private var decoder = SkydiveCommandDecoder()
    private var receiveTask: Task<Void, Never>?
    private var processedCommandReceipts: [String: LiveCommandReceipt] = [:]
    private var issuedCommandIDs: Set<String> = []
    private var sessionOriginUptime: Double = 0
    private var isConnected = false

    public init(
        modelName: String = "chatgpt-skydive-realtime",
        transport: any SkydiveDataChannelTransport,
        secretProvider: any KeychainSecretProvider
    ) {
        self.modelName = modelName
        self.transport = transport
        self.secretProvider = secretProvider
        (events, continuation) = AsyncStream.makeStream(of: LiveBrainEvent.self)
    }

    public func connect(configuration: LiveBrainSessionConfig) async throws {
        guard let token = try secretProvider.secret(for: .chatgptSkydiveToken), !token.isEmpty else {
            throw LiveBrainError.missingSecret(.chatgptSkydiveToken)
        }
        receiveTask?.cancel()
        receiveTask = nil
        decoder = SkydiveCommandDecoder(width: configuration.viewportWidth, height: configuration.viewportHeight)
        processedCommandReceipts.removeAll()
        issuedCommandIDs.removeAll()
        sessionOriginUptime = ProcessInfo.processInfo.systemUptime

        try await transport.connect(
            token: token,
            viewportWidth: configuration.viewportWidth,
            viewportHeight: configuration.viewportHeight
        )
        isConnected = true
        sessionOriginUptime = ProcessInfo.processInfo.systemUptime
        KairosLog.info(.brain, source: "SkydiveBrain", "Connected", metadata: [
            "viewport": "\(configuration.viewportWidth)x\(configuration.viewportHeight)"
        ])
        continuation.yield(.connected)

        receiveTask = Task { [weak self] in
            await self?.consumeDataChannel()
        }
    }

    public func disconnect() async {
        receiveTask?.cancel()
        receiveTask = nil
        isConnected = false
        processedCommandReceipts.removeAll()
        issuedCommandIDs.removeAll()
        await transport.disconnect()
        continuation.yield(.disconnected(reason: "Disconnected by client"))
        continuation.finish()
    }

    /// Sends a screen frame regardless of orientation or age (no `timely()` / portrait-only rejection).
    /// Automatically updates viewport dimensions if the frame size changed (e.g. portrait <-> landscape).
    public func sendScreenFrame(_ frame: LiveScreenFrame) async throws {
        guard isConnected else { throw LiveBrainError.notConnected }
        if frame.width != decoder.width || frame.height != decoder.height {
            await updateViewportSize(width: frame.width, height: frame.height)
        }
        try await transport.sendVideoFrame(frame)
    }

    public func sendAudioPCM16(_ pcmData: Data, sampleRate: Int) async throws {
        guard isConnected else { throw LiveBrainError.notConnected }
        try await transport.sendAudioPCM16(pcmData, sampleRate: sampleRate)
    }

    /// ChatGPT Skydive (`/realtime/sd`) uses a computer-profile DataChannel 0 that ONLY accepts
    /// `computer.command.results` (all voice input travels on the WebRTC mic track).
    /// Sending `conversation.item.create` causes the server to reply with
    /// `"Expected a valid computer-profile event."`, so this is intentionally a no-op.
    public func commitAudioTurn(userText: String?) async throws {
        guard isConnected else { throw LiveBrainError.notConnected }
    }

    public func sendCommandResults(_ results: [LiveCommandReceipt]) async throws {
        guard isConnected else { throw LiveBrainError.notConnected }
        var serialized: [[String: Any]] = []
        for var receipt in results {
            guard issuedCommandIDs.contains(receipt.commandID) else {
                KairosLog.warn(.webrtc, source: "SkydiveBrain", "Skipping receipt for unissued/stale command_id", metadata: [
                    "id": receipt.commandID
                ])
                continue
            }
            if receipt.timestampMicros <= 0 {
                receipt.timestampMicros = currentTimestampMicros()
            }
            processedCommandReceipts[receipt.commandID] = receipt
            var item: [String: Any] = [
                "command_id": receipt.commandID,
                "status": receipt.succeeded ? "succeeded" : "failed",
                "timestamp": receipt.timestampMicros,
            ]
            if let code = receipt.errorCode {
                item["code"] = code
            }
            serialized.append(item)
        }
        guard !serialized.isEmpty else { return }
        let reply: [String: Any] = [
            "type": "computer.command.results",
            "event_id": UUID().uuidString,
            "results": serialized,
            "held_modifiers": [String](),
        ]
        let data = try JSONSerialization.data(withJSONObject: reply)
        try await transport.sendDataChannelMessage(data)
    }

    private func currentTimestampMicros() -> Int64 {
        let elapsed = max(0, ProcessInfo.processInfo.systemUptime - sessionOriginUptime)
        return Int64(elapsed * 1_000_000)
    }

    /// Dynamically updates screen dimensions on portrait/landscape changes without tearing down WebRTC.
    public func updateViewportSize(width: Int, height: Int) async {
        decoder.updateViewport(width: width, height: height)
        await transport.updateVideoDimensions(width: width, height: height)
    }

    public func currentViewportSize() -> (width: Int, height: Int) {
        (decoder.width, decoder.height)
    }

    // MARK: - DataChannel 0 Event Handling

    private func consumeDataChannel() async {
        for await data in transport.incomingMessages {
            if Task.isCancelled { break }
            await handleIncomingData(data)
        }
        if isConnected {
            isConnected = false
            processedCommandReceipts.removeAll()
            issuedCommandIDs.removeAll()
            KairosLog.warn(.webrtc, source: "SkydiveBrain", "DataChannel stream closed")
            continuation.yield(.disconnected(reason: "DataChannel closed"))
        }
    }

    private func handleIncomingData(_ data: Data) async {
        guard let event = try? JSONSerialization.jsonObject(with: data) as? [String: Any],
              let type = event["type"] as? String
        else { return }

        switch type {
        case "session.closed":
            let errDict = event["error"] as? [String: Any]
            let message = (event["message"] as? String)
                ?? (errDict?["message"] as? String)
                ?? "Skydive session ended (session.closed)"
            KairosLog.error(.webrtc, source: "SkydiveBrain", "Received session.closed: \(message)")
            isConnected = false
            processedCommandReceipts.removeAll()
            issuedCommandIDs.removeAll()
            await transport.disconnect()
            continuation.yield(.disconnected(reason: message))

        case "error":
            let errDict = event["error"] as? [String: Any]
            let message = (event["message"] as? String)
                ?? (errDict?["message"] as? String)
                ?? "Skydive protocol error"
            let channelStillOpen = await transport.isChannelOpen
            KairosLog.error(.webrtc, source: "SkydiveBrain", "Received error: \(message)", metadata: [
                "channelOpen": "\(channelStillOpen)"
            ])
            if channelStillOpen {
                // Keep the WebRTC session alive on non-fatal server protocol errors.
                continuation.yield(.error(message))
            } else {
                isConnected = false
                processedCommandReceipts.removeAll()
                issuedCommandIDs.removeAll()
                await transport.disconnect()
                continuation.yield(.disconnected(reason: message))
            }

        case "computer.safety.started":
            KairosLog.debug(.webrtc, source: "SkydiveBrain", "Safety check started")

        case "computer.safety.finished":
            let outcome = event["outcome"] as? String ?? "ok"
            if outcome == "blocked" {
                KairosLog.warn(.webrtc, source: "SkydiveBrain", "Safety check blocked action")
                continuation.yield(.error("OpenAI safety check blocked the action"))
            } else {
                KairosLog.debug(.webrtc, source: "SkydiveBrain", "Safety check finished", metadata: ["outcome": outcome])
            }

        case "computer.commands":
            guard let updates = event["updates"] as? [[String: Any]] else { return }
            KairosLog.info(.webrtc, source: "SkydiveBrain", "Received computer.commands", metadata: ["updates": "\(updates.count)"])
            var immediateReceipts: [LiveCommandReceipt] = []
            for item in updates where item["op"] as? String == "ready" {
                guard let id = item["command_id"] as? String, !id.isEmpty,
                      let body = item["command"] as? [String: Any]
                else { continue }

                issuedCommandIDs.insert(id)

                if let cached = processedCommandReceipts[id] {
                    immediateReceipts.append(cached)
                    continue
                }

                let commandType = body["type"] as? String ?? "?"
                if commandType == "computer.hangup" {
                    KairosLog.info(.brain, source: "SkydiveBrain", "Decoded command: computer.hangup", metadata: ["id": id])
                    immediateReceipts.append(LiveCommandReceipt(commandID: id, succeeded: true, timestampMicros: currentTimestampMicros()))
                    continuation.yield(.action(commandID: nil, action: .done(summary: "Session finished")))
                    continue
                }
                do {
                    if let action = try decoder.decode(body) {
                        KairosLog.info(.brain, source: "SkydiveBrain", "Decoded command: \(commandType) -> \(action)", metadata: ["id": id])
                        continuation.yield(.action(commandID: id, action: action))
                    } else {
                        var meta: [String: String] = ["id": id]
                        if let labelText = (body["text"] ?? body["label"] ?? body["message"]) as? String, !labelText.isEmpty {
                            meta["label"] = String(labelText.prefix(120))
                        }
                        KairosLog.debug(.brain, source: "SkydiveBrain", "Acknowledged no-op command: \(commandType)", metadata: meta)
                        immediateReceipts.append(LiveCommandReceipt(commandID: id, succeeded: true, timestampMicros: currentTimestampMicros()))
                    }
                } catch {
                    KairosLog.warn(.brain, source: "SkydiveBrain", "Unsupported command \(commandType) (replying execution_failed): \(error.localizedDescription)", metadata: ["id": id])
                    immediateReceipts.append(LiveCommandReceipt(
                        commandID: id,
                        succeeded: false,
                        errorCode: "execution_failed",
                        timestampMicros: currentTimestampMicros()
                    ))
                }
            }
            if !immediateReceipts.isEmpty {
                do {
                    try await sendCommandResults(immediateReceipts)
                } catch {
                    KairosLog.warn(.webrtc, source: "SkydiveBrain", "Failed sending immediate receipts: \(error.localizedDescription)")
                }
            }

        case "response.text.delta", "response.audio_transcript.delta":
            if let delta = event["delta"] as? String {
                continuation.yield(.textDelta(delta))
            }

        default:
            KairosLog.debug(.webrtc, source: "SkydiveBrain", "Unhandled DC event: \(type)")
        }
    }
}
