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

        case "computer.inspect", "computer.label", "computer.clear", "computer.annotations.clear", "computer.rect", "computer.ink":
            return nil

        case "computer.hotkey":
            if (command["name"] as? String)?.lowercased() == "spotlight" {
                let midX = (Double(width) * 0.5).rounded()
                let fromY = min(Double(max(0, height - 1)), (Double(height) * 0.30).rounded())
                let toY = min(Double(max(0, height - 1)), (Double(height) * 0.77).rounded())
                return .drag(fromX: midX, fromY: fromY, toX: midX, toY: toY, duration: 0.35)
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
            let button = (command["button"] as? String)?.lowercased()
            if button == "right" || button == "secondary" {
                return .longPressPoint(x: x.rounded(), y: y.rounded(), duration: 0.65)
            }
            let clicks = (command["count"] as? NSNumber)?.intValue
                ?? (command["clicks"] as? NSNumber)?.intValue
                ?? 1
            if clicks >= 2 {
                return .doubleTapPoint(x: x.rounded(), y: y.rounded())
            }
            return .tapPoint(x: x.rounded(), y: y.rounded())

        case "computer.drag", "computer.hold":
            let from = command["from"] as? [String: Any]
            guard let startX = try axis(from?["x"] ?? (kind == "computer.hold" ? command["x"] : nil), previous: cursorX, limit: width),
                  let startY = try axis(from?["y"] ?? (kind == "computer.hold" ? command["y"] : nil), previous: cursorY, limit: height)
            else {
                throw LiveBrainError.unsupportedCommand("Drag missing start coordinates")
            }
            if kind == "computer.hold" && command["to"] == nil {
                dragStart = (startX, startY)
                cursorX = startX
                cursorY = startY
                return nil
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
            let rawDuration = (command["duration"] as? NSNumber)?.doubleValue ?? 0.35
            let duration = min(1.0, max(0.2, rawDuration))
            if hypot(endX - startX, endY - startY) < 8 {
                return .longPressPoint(x: startX.rounded(), y: startY.rounded(), duration: max(0.55, duration))
            }
            return .drag(fromX: startX.rounded(), fromY: startY.rounded(), toX: endX.rounded(), toY: endY.rounded(), duration: duration)

        case "computer.release":
            defer { dragStart = nil }
            guard let start = dragStart else { return nil }
            let endX = (try? axis(command["x"], previous: cursorX, limit: width)) ?? cursorX ?? start.x
            let endY = (try? axis(command["y"], previous: cursorY, limit: height)) ?? cursorY ?? start.y
            cursorX = endX
            cursorY = endY
            if hypot(endX - start.x, endY - start.y) < 8 {
                return .longPressPoint(x: start.x.rounded(), y: start.y.rounded(), duration: 0.65)
            }
            return .drag(fromX: start.x.rounded(), fromY: start.y.rounded(), toX: endX.rounded(), toY: endY.rounded(), duration: 0.35)

        case "computer.scroll":
            let dx = (command["dx"] as? NSNumber)?.doubleValue
                ?? (command["delta_x"] as? NSNumber)?.doubleValue
                ?? 0
            let dy = (command["dy"] as? NSNumber)?.doubleValue
                ?? (command["delta_y"] as? NSNumber)?.doubleValue
                ?? 0
            let anchorX = try axis(command["x"], previous: cursorX, limit: width) ?? (Double(width) * 0.5)
            let anchorY = try axis(command["y"], previous: cursorY, limit: height) ?? (Double(height) * 0.5)
            cursorX = anchorX
            cursorY = anchorY
            let maxX = Double(max(0, width - 1))
            let maxY = Double(max(0, height - 1))
            if abs(dx) > abs(dy) {
                let span = min(max(abs(dx), Double(width) * 0.25), Double(width) * 0.6)
                var fromX = anchorX
                var toX = dx < 0 ? max(0, fromX - span) : min(maxX, fromX + span)
                if abs(toX - fromX) < 16 {
                    fromX = dx < 0 ? min(maxX, span) : max(0, maxX - span)
                    toX = dx < 0 ? max(0, fromX - span) : min(maxX, fromX + span)
                }
                return .drag(fromX: fromX.rounded(), fromY: anchorY.rounded(), toX: toX.rounded(), toY: anchorY.rounded(), duration: 0.35)
            }
            guard dy != 0 else { throw LiveBrainError.unsupportedCommand("Zero scroll delta") }
            let span = min(max(abs(dy), Double(height) * 0.25), Double(height) * 0.6)
            var fromY = anchorY
            var toY = dy < 0 ? max(0, fromY - span) : min(maxY, fromY + span)
            if abs(toY - fromY) < 16 {
                fromY = dy < 0 ? min(maxY, span) : max(0, maxY - span)
                toY = dy < 0 ? max(0, fromY - span) : min(maxY, fromY + span)
            }
            return .drag(fromX: anchorX.rounded(), fromY: fromY.rounded(), toX: anchorX.rounded(), toY: toY.rounded(), duration: 0.35)

        case "computer.text":
            return .type(text: command["text"] as? String ?? "")

        case "computer.press":
            if let rawKey = command["key"] as? String {
                switch rawKey.lowercased() {
                case "enter", "return":
                    return .enter
                case "backspace":
                    return .key(.backspace)
                case "delete", "forwarddelete":
                    return .key(.delete)
                case "escape", "esc":
                    return .key(.escape)
                case "tab":
                    return .key(.tab)
                case "space", " ":
                    return .key(.space)
                case "up", "arrowup", "uparrow":
                    return .key(.up)
                case "down", "arrowdown", "downarrow":
                    return .key(.down)
                case "left", "arrowleft", "leftarrow":
                    return .key(.left)
                case "right", "arrowright", "rightarrow":
                    return .key(.right)
                default:
                    if rawKey.count == 1 {
                        return .type(text: rawKey)
                    }
                }
            }
            if let char = command["character"] as? String, !char.isEmpty {
                return .type(text: char)
            }
            throw LiveBrainError.unsupportedCommand("Unsupported computer.press")

        default:
            throw LiveBrainError.unsupportedCommand(kind)
        }
    }

    /// Extracts user-visible text annotation from `computer.label.updated`, `computer.label`, or `computer.ink`.
    public static func extractAnnotation(from payload: [String: Any]) -> (text: String, kind: LiveAnnotationKind)? {
        guard let kind = payload["type"] as? String else { return nil }
        switch kind {
        case "computer.label.updated", "computer.label":
            let raw = (payload["title"] ?? payload["text"] ?? payload["label"] ?? payload["message"]) as? String
            guard let clean = cleanAnnotationText(raw) else { return nil }
            return (clean, .label)

        case "computer.ink":
            let ink = payload["ink"] as? [String: Any] ?? payload
            if let tool = (ink["tool"] ?? payload["tool"]) as? String {
                let lower = tool.lowercased()
                guard lower == "text1" || lower == "text" else { return nil }
            }
            let raw = (ink["text"] ?? payload["text"] ?? ink["label"] ?? payload["label"]) as? String
            guard let clean = cleanAnnotationText(raw) else { return nil }
            let lower = clean.lowercased()
            if lower.hasPrefix("[done]") {
                let body = cleanAnnotationText(String(clean.dropFirst("[done]".count))) ?? clean
                return (body, .done)
            }
            if lower.hasPrefix("[help]") {
                let body = cleanAnnotationText(String(clean.dropFirst("[help]".count))) ?? clean
                return (body, .help)
            }
            return (clean, .reply)

        default:
            return nil
        }
    }

    /// Extracts a normalized `[0, 1]` highlight region (and optional label) from `computer.rect`,
    /// `computer.move`, `computer.click`, `computer.ink`, `computer.label`, or `computer.label.updated`.
    public func extractHighlight(from payload: [String: Any]) -> (region: LiveScreenRegion, label: String?)? {
        guard let kind = payload["type"] as? String else { return nil }
        let vw = Double(max(1, width))
        let vh = Double(max(1, height))

        func num(_ value: Any?) -> Double? {
            if let n = value as? NSNumber {
                let d = n.doubleValue
                return d.isFinite ? d : nil
            }
            if let dict = value as? [String: Any], let abs = dict["absolute"] as? NSNumber {
                let d = abs.doubleValue
                return d.isFinite ? d : nil
            }
            return nil
        }

        func makeRegion(x: Double, y: Double, w: Double = 0, h: Double = 0) -> LiveScreenRegion {
            let nx = min(1, max(0, x / vw))
            let ny = min(1, max(0, y / vh))
            let nw = min(1 - nx, max(0, w / vw))
            let nh = min(1 - ny, max(0, h / vh))
            return LiveScreenRegion(x: nx, y: ny, width: nw, height: nh)
        }

        switch kind {
        case "computer.rect":
            let container = payload["rect"] as? [String: Any] ?? payload
            let label = Self.cleanAnnotationText(
                (payload["label"] ?? payload["text"] ?? payload["title"] ?? container["label"] ?? container["text"]) as? String
            )
            if let x = num(container["x"]), let y = num(container["y"]) {
                let w = num(container["width"]) ?? num(container["w"]) ?? 0
                let h = num(container["height"]) ?? num(container["h"]) ?? 0
                return (makeRegion(x: x, y: y, w: w, h: h), label)
            }
            if let x1 = num(container["x1"]), let y1 = num(container["y1"]),
               let x2 = num(container["x2"]), let y2 = num(container["y2"]) {
                let minX = min(x1, x2), minY = min(y1, y2)
                return (makeRegion(x: minX, y: minY, w: abs(x2 - x1), h: abs(y2 - y1)), label)
            }
            return nil

        case "computer.move", "computer.click":
            guard let x = num(payload["x"]) ?? cursorX,
                  let y = num(payload["y"]) ?? cursorY
            else { return nil }
            let label = Self.cleanAnnotationText((payload["label"] ?? payload["text"]) as? String)
            return (makeRegion(x: x, y: y), label)

        case "computer.ink":
            let ink = payload["ink"] as? [String: Any] ?? payload
            let label = Self.cleanAnnotationText(
                (ink["text"] ?? payload["text"] ?? ink["label"] ?? payload["label"]) as? String
            )
            if let x = num(ink["x"]) ?? num(payload["x"]),
               let y = num(ink["y"]) ?? num(payload["y"]) {
                let w = num(ink["width"]) ?? num(ink["w"]) ?? num(payload["width"]) ?? num(payload["w"]) ?? 0
                let h = num(ink["height"]) ?? num(ink["h"]) ?? num(payload["height"]) ?? num(payload["h"]) ?? 0
                return (makeRegion(x: x, y: y, w: w, h: h), label)
            }
            if let rectDict = (ink["rect"] ?? payload["rect"]) as? [String: Any],
               let x = num(rectDict["x"]), let y = num(rectDict["y"]) {
                let w = num(rectDict["width"]) ?? num(rectDict["w"]) ?? 0
                let h = num(rectDict["height"]) ?? num(rectDict["h"]) ?? 0
                return (makeRegion(x: x, y: y, w: w, h: h), label)
            }
            if let points = (ink["points"] ?? payload["points"]) as? [[String: Any]], !points.isEmpty {
                let xs = points.compactMap { num($0["x"]) }
                let ys = points.compactMap { num($0["y"]) }
                if let minX = xs.min(), let maxX = xs.max(), let minY = ys.min(), let maxY = ys.max() {
                    return (makeRegion(x: minX, y: minY, w: maxX - minX, h: maxY - minY), label)
                }
            }
            return nil

        case "computer.label", "computer.label.updated":
            guard let x = num(payload["x"]), let y = num(payload["y"]) else { return nil }
            let w = num(payload["width"]) ?? num(payload["w"]) ?? 0
            let h = num(payload["height"]) ?? num(payload["h"]) ?? 0
            let label = Self.cleanAnnotationText((payload["title"] ?? payload["text"] ?? payload["label"]) as? String)
            return (makeRegion(x: x, y: y, w: w, h: h), label)

        default:
            return nil
        }
    }

    private static func cleanAnnotationText(_ raw: String?) -> String? {
        guard let raw else { return nil }
        let filtered = String(raw.unicodeScalars.filter {
            !CharacterSet.controlCharacters.contains($0) || CharacterSet.whitespacesAndNewlines.contains($0)
        }).trimmingCharacters(in: .whitespacesAndNewlines)
        return filtered.isEmpty ? nil : filtered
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
        return min(Double(max(0, limit - 1)), max(0, result))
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

        case "computer.label.updated":
            if let highlight = decoder.extractHighlight(from: event) {
                continuation.yield(.screenHighlight(region: highlight.region, label: highlight.label))
            }
            if let note = SkydiveCommandDecoder.extractAnnotation(from: event) {
                KairosLog.info(.brain, source: "SkydiveBrain", "Label updated: \(String(note.text.prefix(120)))")
                continuation.yield(.activity)
                continuation.yield(.annotation(text: note.text, kind: note.kind))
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
                        if commandType == "computer.click", let highlight = decoder.extractHighlight(from: body) {
                            continuation.yield(.screenHighlight(region: highlight.region, label: highlight.label))
                        }
                        continuation.yield(.action(commandID: id, action: action))
                    } else {
                        var emittedAny = false
                        if let highlight = decoder.extractHighlight(from: body) {
                            KairosLog.info(.brain, source: "SkydiveBrain", "Decoded highlight \(commandType)", metadata: [
                                "id": id,
                                "x": String(format: "%.3f", highlight.region.x),
                                "y": String(format: "%.3f", highlight.region.y),
                                "w": String(format: "%.3f", highlight.region.width),
                                "h": String(format: "%.3f", highlight.region.height)
                            ])
                            continuation.yield(.activity)
                            continuation.yield(.screenHighlight(region: highlight.region, label: highlight.label))
                            emittedAny = true
                        }
                        if let note = SkydiveCommandDecoder.extractAnnotation(from: body) {
                            KairosLog.info(.brain, source: "SkydiveBrain", "Decoded annotation \(commandType) (\(note.kind.rawValue)): \(String(note.text.prefix(120)))", metadata: ["id": id])
                            continuation.yield(.activity)
                            continuation.yield(.annotation(text: note.text, kind: note.kind))
                            emittedAny = true
                        }
                        if !emittedAny {
                            KairosLog.debug(.brain, source: "SkydiveBrain", "Acknowledged no-op command: \(commandType)", metadata: ["id": id])
                            if commandType == "computer.label" || commandType == "computer.ink" || commandType == "computer.rect" {
                                continuation.yield(.activity)
                            }
                        }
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
