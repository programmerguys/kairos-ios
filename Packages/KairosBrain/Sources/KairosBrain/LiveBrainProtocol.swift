import Foundation

/// Supported multi-brain providers in Kairos.
public enum BrainProviderID: String, Sendable, Codable, CaseIterable {
    /// Default primary brain: ChatGPT Skydive over WebRTC + DataChannel 0.
    case chatgptSkydive = "chatgpt_skydive"
    /// Aliyun Qwen3.8-Omni-Flash-Realtime Beijing direct WebSocket.
    case qwenOmniRealtime = "qwen_omni_realtime"
    /// Google Gemini Live Duplex (`gemini-live-duplex-1`) Live Interactions API.
    case geminiLiveDuplex = "gemini_live_duplex"
    /// Mac mini LAN OpenAI-compatible local VLM (`Qwen3-VL-2B`, 0 cost).
    case localQwenVL = "local_qwen_vl"
}

/// A screen frame submitted to a live brain.
public struct LiveScreenFrame: Sendable, Equatable {
    public var jpegData: Data
    public var width: Int
    public var height: Int
    public var capturedAt: Date

    public init(jpegData: Data, width: Int, height: Int, capturedAt: Date = Date()) {
        self.jpegData = jpegData
        self.width = width
        self.height = height
        self.capturedAt = capturedAt
    }
}

/// Receipt returned to a live brain after executing a command.
public struct LiveCommandReceipt: Sendable, Equatable, Codable {
    public var commandID: String
    public var succeeded: Bool
    public var errorCode: String?
    public var timestampMicros: Int64

    public init(commandID: String, succeeded: Bool, errorCode: String? = nil, timestampMicros: Int64 = 0) {
        self.commandID = commandID
        self.succeeded = succeeded
        self.errorCode = errorCode
        self.timestampMicros = timestampMicros
    }
}

/// Unified session configuration passed to `LiveBrainProtocol.connect`.
public struct LiveBrainSessionConfig: Sendable, Equatable {
    public var sessionID: String
    public var goal: String
    public var systemPrompt: String
    public var viewportWidth: Int
    public var viewportHeight: Int
    public var coordinates: ModelCoordinates

    public init(
        sessionID: String = UUID().uuidString,
        goal: String = "",
        systemPrompt: String = ActionPrompt.system(coordinates: .normalized1000),
        viewportWidth: Int = 393,
        viewportHeight: Int = 852,
        coordinates: ModelCoordinates = .normalized1000
    ) {
        self.sessionID = sessionID
        self.goal = goal
        self.systemPrompt = systemPrompt
        self.viewportWidth = viewportWidth
        self.viewportHeight = viewportHeight
        self.coordinates = coordinates
    }
}

/// Classification of screen-text annotations emitted by realtime computer-use brains
/// (`computer.label`, `computer.label.updated`, `computer.ink`).
public enum LiveAnnotationKind: String, Sendable, Equatable {
    /// Progress or status label (e.g. `computer.label` / `computer.label.updated`).
    case label
    /// Direct text reply to the user (e.g. `computer.ink` text).
    case reply
    /// Model is asking the user for help (`computer.ink` with `[help]` prefix).
    case help
    /// Task completion summary (`computer.ink` with `[done]` prefix).
    case done

    /// True when the annotation should surface as a high-priority Live Activity alert banner
    /// so the user sees it immediately even while inside a third-party app.
    public var needsAlertBanner: Bool {
        switch self {
        case .reply, .help, .done: return true
        case .label: return false
        }
    }
}

/// Normalized screen coordinate region in `[0, 1]` relative to the brain's active viewport
/// (origin at top-left). Used for HID virtual pointer highlight and PiP red-box overlays.
public struct LiveScreenRegion: Sendable, Equatable {
    public var x: Double
    public var y: Double
    public var width: Double
    public var height: Double

    public init(x: Double, y: Double, width: Double = 0, height: Double = 0) {
        self.x = min(1, max(0, x))
        self.y = min(1, max(0, y))
        self.width = min(1 - self.x, max(0, width))
        self.height = min(1 - self.y, max(0, height))
    }

    public var isPoint: Bool { width <= 0.001 && height <= 0.001 }
    public var centerX: Double { min(1, max(0, x + width * 0.5)) }
    public var centerY: Double { min(1, max(0, y + height * 0.5)) }
}

/// Events emitted by any live brain session.
public enum LiveBrainEvent: Sendable, Equatable {
    case connected
    case disconnected(reason: String)
    case action(commandID: String?, action: Action)
    case textDelta(String)
    case annotation(text: String, kind: LiveAnnotationKind)
    case screenHighlight(region: LiveScreenRegion, label: String?)
    case audioPCM16(Data, sampleRate: Int)
    case turnCommitted(itemID: String?)
    case contextItemDeleted(itemID: String)
    case usage(tokens: ModalityTokens, costCNYEst: Double)
    case activity
    case error(String)
}

/// Unified protocol implemented by all Kairos live brains.
public protocol LiveBrainProtocol: Sendable {
    var providerID: BrainProviderID { get }
    var modelName: String { get }
    var events: AsyncStream<LiveBrainEvent> { get }

    func connect(configuration: LiveBrainSessionConfig) async throws
    func disconnect() async
    func sendScreenFrame(_ frame: LiveScreenFrame) async throws
    func sendAudioPCM16(_ pcmData: Data, sampleRate: Int) async throws
    func commitAudioTurn(userText: String?) async throws
    func sendCommandResults(_ results: [LiveCommandReceipt]) async throws
    func updateViewportSize(width: Int, height: Int) async
}

// MARK: - Transport Protocols

public enum WebSocketMessage: Sendable, Equatable {
    case text(String)
    case data(Data)
}

/// Pluggable WebSocket transport for real network sessions and deterministic unit tests.
public protocol WebSocketTransportProtocol: Sendable {
    var incoming: AsyncStream<WebSocketMessage> { get }
    func connect(url: URL, headers: [String: String]) async throws
    func send(_ message: WebSocketMessage) async throws
    func sendPing() async throws
    func close() async
}

/// Native `URLSessionWebSocketTask` transport.
public actor URLSessionWebSocketTransport: WebSocketTransportProtocol {
    public nonisolated let incoming: AsyncStream<WebSocketMessage>
    private let continuation: AsyncStream<WebSocketMessage>.Continuation
    private let session: URLSession
    private var task: URLSessionWebSocketTask?
    private var receiveLoop: Task<Void, Never>?

    public init(session: URLSession = .shared) {
        self.session = session
        (incoming, continuation) = AsyncStream.makeStream(of: WebSocketMessage.self)
    }

    public func connect(url: URL, headers: [String: String]) async throws {
        var request = URLRequest(url: url)
        for (key, value) in headers {
            request.setValue(value, forHTTPHeaderField: key)
        }
        let wsTask = session.webSocketTask(with: request)
        self.task = wsTask
        wsTask.resume()
        receiveLoop = Task { [weak self] in
            await self?.runReceiveLoop(wsTask)
        }
    }

    public func send(_ message: WebSocketMessage) async throws {
        guard let task else { throw LiveBrainError.notConnected }
        switch message {
        case .text(let string):
            try await task.send(.string(string))
        case .data(let data):
            try await task.send(.data(data))
        }
    }

    public func sendPing() async throws {
        guard let task else { throw LiveBrainError.notConnected }
        try await withCheckedThrowingContinuation { (cont: CheckedContinuation<Void, Error>) in
            task.sendPing { error in
                if let error {
                    cont.resume(throwing: error)
                } else {
                    cont.resume()
                }
            }
        }
    }

    public func close() async {
        receiveLoop?.cancel()
        receiveLoop = nil
        task?.cancel(with: .normalClosure, reason: nil)
        task = nil
        continuation.finish()
    }

    private func runReceiveLoop(_ wsTask: URLSessionWebSocketTask) async {
        while !Task.isCancelled {
            do {
                let message = try await wsTask.receive()
                switch message {
                case .string(let text):
                    continuation.yield(.text(text))
                case .data(let data):
                    continuation.yield(.data(data))
                @unknown default:
                    break
                }
            } catch {
                break
            }
        }
        continuation.finish()
    }
}

/// Pluggable HTTP transport for streaming OpenAI-compatible endpoints and unit tests.
public protocol HTTPTransportProtocol: Sendable {
    func streamBytes(for request: URLRequest) async throws -> (AsyncThrowingStream<UInt8, Error>, HTTPURLResponse)
}

/// Native `URLSession` streaming HTTP transport.
public struct URLSessionHTTPTransport: HTTPTransportProtocol {
    private let session: URLSession

    public init(session: URLSession = .shared) {
        self.session = session
    }

    public func streamBytes(for request: URLRequest) async throws -> (AsyncThrowingStream<UInt8, Error>, HTTPURLResponse) {
        let (bytes, response) = try await session.bytes(for: request)
        guard let http = response as? HTTPURLResponse else {
            throw LiveBrainError.invalidResponse("Non-HTTP response")
        }
        let stream = AsyncThrowingStream<UInt8, Error> { continuation in
            let task = Task {
                do {
                    for try await byte in bytes {
                        continuation.yield(byte)
                    }
                    continuation.finish()
                } catch {
                    continuation.finish(throwing: error)
                }
            }
            continuation.onTermination = { _ in task.cancel() }
        }
        return (stream, http)
    }
}

public enum LiveBrainError: Error, LocalizedError, Sendable, Equatable {
    case missingSecret(KairosSecretKey)
    case notConnected
    case invalidResponse(String)
    case transportError(String)
    case unsupportedCommand(String)

    public var errorDescription: String? {
        switch self {
        case .missingSecret(let key): "Missing secret for \(key.rawValue)"
        case .notConnected: "Brain session is not connected"
        case .invalidResponse(let detail): "Invalid response: \(detail)"
        case .transportError(let detail): "Transport error: \(detail)"
        case .unsupportedCommand(let detail): "Unsupported command: \(detail)"
        }
    }
}
