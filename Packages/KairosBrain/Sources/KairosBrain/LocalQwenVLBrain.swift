import Foundation

/// Configuration for the Mac mini LAN OpenAI-compatible local VLM endpoint (`Qwen3-VL-2B`, 0 CNY cost).
public struct LocalQwenVLConfig: Sendable, Equatable {
    public var endpointURL: URL
    public var model: String
    public var coordinates: ModelCoordinates
    public var temperature: Double

    public init(
        endpointURL: URL = URL(string: "http://kairos-mac.local:8080/v1/chat/completions")!,
        model: String = "Qwen3-VL-2B",
        coordinates: ModelCoordinates = .normalized1000,
        temperature: Double = 0.0
    ) {
        self.endpointURL = endpointURL
        self.model = model
        self.coordinates = coordinates
        self.temperature = temperature
    }
}

/// Mac mini LAN OpenAI-compatible local VLM brain (`Qwen3-VL-2B`, 0 CNY cost).
/// Conforms to both `ActionModel` (for direct use with `KairosLoop.AgentLoop`) and `LiveBrainProtocol`.
public actor LocalQwenVLBrain: LiveBrainProtocol, ActionModel {
    public nonisolated let providerID: BrainProviderID = .localQwenVL
    public nonisolated let modelName: String
    public nonisolated var name: String { modelName }
    public nonisolated let events: AsyncStream<LiveBrainEvent>

    private let continuation: AsyncStream<LiveBrainEvent>.Continuation
    private let config: LocalQwenVLConfig
    private let httpTransport: any HTTPTransportProtocol
    private let secretProvider: (any KeychainSecretProvider)?

    private var sessionConfig = LiveBrainSessionConfig()
    private var latestFrame: LiveScreenFrame?
    private var isConnected = false

    public init(
        config: LocalQwenVLConfig = .init(),
        httpTransport: any HTTPTransportProtocol = URLSessionHTTPTransport(),
        secretProvider: (any KeychainSecretProvider)? = nil
    ) {
        self.config = config
        self.modelName = config.model
        self.httpTransport = httpTransport
        self.secretProvider = secretProvider
        (events, continuation) = AsyncStream.makeStream(of: LiveBrainEvent.self)
    }

    // MARK: - LiveBrainProtocol

    public func connect(configuration: LiveBrainSessionConfig) async throws {
        self.sessionConfig = configuration
        self.isConnected = true
        continuation.yield(.connected)
    }

    public func disconnect() async {
        self.isConnected = false
        continuation.yield(.disconnected(reason: "Disconnected by client"))
        continuation.finish()
    }

    public func sendScreenFrame(_ frame: LiveScreenFrame) async throws {
        guard isConnected else { throw LiveBrainError.notConnected }
        latestFrame = frame
        if frame.width != sessionConfig.viewportWidth || frame.height != sessionConfig.viewportHeight {
            await updateViewportSize(width: frame.width, height: frame.height)
        }
    }

    public func sendAudioPCM16(_ pcmData: Data, sampleRate: Int) async throws {
        // Local VLM endpoint consumes transcribed text via commitAudioTurn(userText:).
        guard isConnected else { throw LiveBrainError.notConnected }
    }

    public func commitAudioTurn(userText: String?) async throws {
        guard isConnected else { throw LiveBrainError.notConnected }
        let instruction = userText ?? sessionConfig.goal
        let observation = Observation(
            jpeg: latestFrame?.jpegData,
            width: Double(sessionConfig.viewportWidth),
            height: Double(sessionConfig.viewportHeight),
            elements: []
        )
        let request = ModelRequest(instruction: instruction, observation: observation)
        continuation.yield(.turnCommitted(itemID: nil))

        for try await event in actions(for: request) {
            switch event {
            case .action(let action):
                continuation.yield(.action(commandID: nil, action: action))
            case .finished(let timing):
                let tokens = ModalityTokens(textInput: timing.promptTokens, textOutput: timing.completionTokens)
                // Local Mac mini inference is always 0 CNY.
                continuation.yield(.usage(tokens: tokens, costCNYEst: 0.0))
            }
        }
    }

    public func sendCommandResults(_ results: [LiveCommandReceipt]) async throws {
        guard isConnected else { throw LiveBrainError.notConnected }
    }

    public func updateViewportSize(width: Int, height: Int) async {
        sessionConfig.viewportWidth = max(1, width)
        sessionConfig.viewportHeight = max(1, height)
    }

    // MARK: - ActionModel (SSE Streaming)

    public nonisolated func actions(for request: ModelRequest) -> AsyncThrowingStream<ModelEvent, Error> {
        let config = self.config
        let transport = self.httpTransport
        let secretProvider = self.secretProvider

        return AsyncThrowingStream { continuation in
            let task = Task {
                do {
                    let startedAt = Date()
                    var urlRequest = URLRequest(url: config.endpointURL)
                    urlRequest.httpMethod = "POST"
                    urlRequest.setValue("application/json", forHTTPHeaderField: "Content-Type")
                    if let key = try? secretProvider?.secret(for: .localQwenVLAPIKey), !key.isEmpty {
                        urlRequest.setValue("Bearer \(key)", forHTTPHeaderField: "Authorization")
                    }

                    let body = try Self.buildRequestBody(for: request, config: config)
                    urlRequest.httpBody = body

                    let (byteStream, response) = try await transport.streamBytes(for: urlRequest)
                    guard (200...299).contains(response.statusCode) else {
                        throw LiveBrainError.invalidResponse("HTTP \(response.statusCode)")
                    }

                    var parser = ActionLineParser()
                    var lineBuffer = Data()
                    var firstTokenMs: Double?
                    var firstActionMs: Double?
                    var promptTokens = 0
                    var completionTokens = 0

                    for try await byte in byteStream {
                        try Task.checkCancellation()
                        if byte == UInt8(ascii: "\n") {
                            if let line = String(data: lineBuffer, encoding: .utf8) {
                                Self.processSSELine(
                                    line,
                                    parser: &parser,
                                    request: request,
                                    coordinates: config.coordinates,
                                    startedAt: startedAt,
                                    firstTokenMs: &firstTokenMs,
                                    firstActionMs: &firstActionMs,
                                    promptTokens: &promptTokens,
                                    completionTokens: &completionTokens,
                                    continuation: continuation
                                )
                            }
                            lineBuffer.removeAll(keepingCapacity: true)
                        } else if byte != UInt8(ascii: "\r") {
                            lineBuffer.append(byte)
                        }
                    }

                    if !lineBuffer.isEmpty, let line = String(data: lineBuffer, encoding: .utf8) {
                        Self.processSSELine(
                            line,
                            parser: &parser,
                            request: request,
                            coordinates: config.coordinates,
                            startedAt: startedAt,
                            firstTokenMs: &firstTokenMs,
                            firstActionMs: &firstActionMs,
                            promptTokens: &promptTokens,
                            completionTokens: &completionTokens,
                            continuation: continuation
                        )
                    }

                    for action in parser.finish() {
                        let scaled = config.coordinates.toScreen(
                            action,
                            width: request.observation.width,
                            height: request.observation.height
                        )
                        if firstActionMs == nil {
                            firstActionMs = Date().timeIntervalSince(startedAt) * 1000
                        }
                        continuation.yield(.action(scaled))
                    }

                    let totalMs = Date().timeIntervalSince(startedAt) * 1000
                    continuation.yield(.finished(ModelTiming(
                        firstTokenMs: firstTokenMs ?? totalMs,
                        firstActionMs: firstActionMs ?? totalMs,
                        totalMs: totalMs,
                        promptTokens: promptTokens,
                        completionTokens: completionTokens
                    )))
                    continuation.finish()
                } catch {
                    continuation.finish(throwing: error)
                }
            }
            continuation.onTermination = { _ in task.cancel() }
        }
    }

    // MARK: - Request & SSE Helpers

    static func buildRequestBody(for request: ModelRequest, config: LocalQwenVLConfig) throws -> Data {
        var userContent: [[String: Any]] = [
            ["type": "text", "text": ActionPrompt.userText(for: request, coordinates: config.coordinates)],
        ]
        if let jpeg = request.observation.jpeg, !jpeg.isEmpty {
            userContent.append([
                "type": "image_url",
                "image_url": ["url": "data:image/jpeg;base64,\(jpeg.base64EncodedString())"],
            ])
        }

        let payload: [String: Any] = [
            "model": config.model,
            "stream": true,
            "stream_options": ["include_usage": true],
            "temperature": config.temperature,
            "messages": [
                ["role": "system", "content": ActionPrompt.system(coordinates: config.coordinates)],
                ["role": "user", "content": userContent],
            ],
        ]
        return try JSONSerialization.data(withJSONObject: payload)
    }

    private static func processSSELine(
        _ line: String,
        parser: inout ActionLineParser,
        request: ModelRequest,
        coordinates: ModelCoordinates,
        startedAt: Date,
        firstTokenMs: inout Double?,
        firstActionMs: inout Double?,
        promptTokens: inout Int,
        completionTokens: inout Int,
        continuation: AsyncThrowingStream<ModelEvent, Error>.Continuation
    ) {
        let trimmed = line.trimmingCharacters(in: .whitespaces)
        guard trimmed.hasPrefix("data:") else { return }
        let payload = trimmed.dropFirst(5).trimmingCharacters(in: .whitespaces)
        guard payload != "[DONE]", let data = payload.data(using: .utf8),
              let json = try? JSONSerialization.jsonObject(with: data) as? [String: Any]
        else { return }

        if let usage = json["usage"] as? [String: Any] {
            promptTokens = usage["prompt_tokens"] as? Int ?? promptTokens
            completionTokens = usage["completion_tokens"] as? Int ?? completionTokens
        }

        if let choices = json["choices"] as? [[String: Any]],
           let delta = choices.first?["delta"] as? [String: Any],
           let content = delta["content"] as? String, !content.isEmpty {
            if firstTokenMs == nil {
                firstTokenMs = Date().timeIntervalSince(startedAt) * 1000
            }
            for action in parser.feed(content) {
                let scaled = coordinates.toScreen(
                    action,
                    width: request.observation.width,
                    height: request.observation.height
                )
                if firstActionMs == nil {
                    firstActionMs = Date().timeIntervalSince(startedAt) * 1000
                }
                continuation.yield(.action(scaled))
            }
        }
    }
}
