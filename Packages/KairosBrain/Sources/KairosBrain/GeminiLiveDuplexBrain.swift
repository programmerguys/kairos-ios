import Foundation

/// Transparent real-time quota ledger for Google `gemini-live-duplex-1`.
///
/// Tracks per-second billing at `$0.105/min` (`$0.00175/sec`) and deducts in real time
/// from the `$100` credit pool. Obeys the 0-hard-cutoff rule: it reports usage and
/// remaining credit transparently without ever forcibly terminating a session.
public actor GeminiQuotaLedger {
    public struct Snapshot: Sendable, Equatable, Codable {
        public let initialCreditUSD: Double
        public let ratePerMinuteUSD: Double
        public let usedSeconds: Double
        public let usedUSD: Double
        public let remainingUSD: Double
        public let usdToCNYRate: Double

        public var usedCNYEst: Double {
            usedUSD * usdToCNYRate
        }
    }

    public let initialCreditUSD: Double
    public let ratePerMinuteUSD: Double
    public let usdToCNYRate: Double

    private var usedSeconds: Double = 0
    private var usedUSD: Double = 0

    public init(
        initialCreditUSD: Double = 100.0,
        ratePerMinuteUSD: Double = 0.105,
        usdToCNYRate: Double = 7.25
    ) {
        self.initialCreditUSD = initialCreditUSD
        self.ratePerMinuteUSD = ratePerMinuteUSD
        self.usdToCNYRate = usdToCNYRate
    }

    /// Charges `seconds` of active duplex connection at `$0.105/min` and returns the updated snapshot.
    @discardableResult
    public func charge(seconds: Double) -> Snapshot {
        let clamped = max(0, seconds)
        usedSeconds += clamped
        usedUSD += clamped * (ratePerMinuteUSD / 60.0)
        return snapshot()
    }

    public func snapshot() -> Snapshot {
        Snapshot(
            initialCreditUSD: initialCreditUSD,
            ratePerMinuteUSD: ratePerMinuteUSD,
            usedSeconds: usedSeconds,
            usedUSD: usedUSD,
            remainingUSD: initialCreditUSD - usedUSD,
            usdToCNYRate: usdToCNYRate
        )
    }

    public func reset() {
        usedSeconds = 0
        usedUSD = 0
    }
}

/// Configuration for Google `gemini-live-duplex-1` Live Interactions API.
public struct GeminiLiveDuplexConfig: Sendable, Equatable {
    public var endpointURL: URL
    public var model: String
    public var billingTickSeconds: TimeInterval

    public init(
        endpointURL: URL = URL(string: "wss://generativelanguage.googleapis.com/ws/google.ai.generativelanguage.v1alpha.GenerativeService.BidiGenerateContent")!,
        model: String = "gemini-live-duplex-1",
        billingTickSeconds: TimeInterval = 1.0
    ) {
        self.endpointURL = endpointURL
        self.model = model
        self.billingTickSeconds = billingTickSeconds
    }
}

/// Google `gemini-live-duplex-1` Live Interactions API brain.
/// Supports bidirectional audio/video streaming, normalized 0-1000 coordinates, and
/// real-time per-second `$0.105/min` billing against `GeminiQuotaLedger`.
public actor GeminiLiveDuplexBrain: LiveBrainProtocol {
    public nonisolated let providerID: BrainProviderID = .geminiLiveDuplex
    public nonisolated let modelName: String
    public nonisolated let events: AsyncStream<LiveBrainEvent>
    public nonisolated let quotaLedger: GeminiQuotaLedger

    private let continuation: AsyncStream<LiveBrainEvent>.Continuation
    private let transport: any WebSocketTransportProtocol
    private let secretProvider: any KeychainSecretProvider
    private let config: GeminiLiveDuplexConfig

    private var sessionConfig = LiveBrainSessionConfig()
    private var parser = ActionLineParser()
    private var isConnected = false
    private var connectedAt: Date?
    private var receiveTask: Task<Void, Never>?
    private var billingTask: Task<Void, Never>?

    public init(
        config: GeminiLiveDuplexConfig = .init(),
        quotaLedger: GeminiQuotaLedger = GeminiQuotaLedger(),
        transport: any WebSocketTransportProtocol = URLSessionWebSocketTransport(),
        secretProvider: any KeychainSecretProvider
    ) {
        self.config = config
        self.modelName = config.model
        self.quotaLedger = quotaLedger
        self.transport = transport
        self.secretProvider = secretProvider
        (events, continuation) = AsyncStream.makeStream(of: LiveBrainEvent.self)
    }

    public func connect(configuration: LiveBrainSessionConfig) async throws {
        guard let apiKey = try secretProvider.secret(for: .geminiAPIKey), !apiKey.isEmpty else {
            throw LiveBrainError.missingSecret(.geminiAPIKey)
        }
        self.sessionConfig = configuration
        self.parser = ActionLineParser()

        try await transport.connect(
            url: config.endpointURL,
            headers: [
                "x-goog-api-key": apiKey,
            ]
        )

        let setup: [String: Any] = [
            "setup": [
                "model": "models/\(config.model)",
                "generationConfig": [
                    "responseModalities": ["AUDIO", "TEXT"],
                ],
                "systemInstruction": [
                    "parts": [
                        ["text": configuration.systemPrompt],
                    ],
                ],
            ],
        ]
        try await sendJSON(setup)

        isConnected = true
        connectedAt = Date()
        continuation.yield(.connected)

        receiveTask = Task { [weak self] in
            await self?.consumeIncoming()
        }
        startBillingLoop()
    }

    public func disconnect() async {
        billingTask?.cancel()
        billingTask = nil
        receiveTask?.cancel()
        receiveTask = nil
        isConnected = false
        connectedAt = nil
        await transport.close()
        continuation.yield(.disconnected(reason: "Disconnected by client"))
        continuation.finish()
    }

    public func sendScreenFrame(_ frame: LiveScreenFrame) async throws {
        guard isConnected else { throw LiveBrainError.notConnected }
        if frame.width != sessionConfig.viewportWidth || frame.height != sessionConfig.viewportHeight {
            await updateViewportSize(width: frame.width, height: frame.height)
        }
        let payload: [String: Any] = [
            "realtimeInput": [
                "mediaChunks": [
                    [
                        "mimeType": "image/jpeg",
                        "data": frame.jpegData.base64EncodedString(),
                    ],
                ],
            ],
        ]
        try await sendJSON(payload)
    }

    public func sendAudioPCM16(_ pcmData: Data, sampleRate: Int) async throws {
        guard isConnected else { throw LiveBrainError.notConnected }
        let payload: [String: Any] = [
            "realtimeInput": [
                "mediaChunks": [
                    [
                        "mimeType": "audio/pcm;rate=\(sampleRate)",
                        "data": pcmData.base64EncodedString(),
                    ],
                ],
            ],
        ]
        try await sendJSON(payload)
    }

    public func commitAudioTurn(userText: String?) async throws {
        guard isConnected else { throw LiveBrainError.notConnected }
        var parts: [[String: Any]] = []
        if let userText, !userText.isEmpty {
            parts.append(["text": userText])
        }
        let payload: [String: Any] = [
            "clientContent": [
                "turns": [
                    [
                        "role": "user",
                        "parts": parts,
                    ],
                ],
                "turnComplete": true,
            ],
        ]
        try await sendJSON(payload)
        continuation.yield(.turnCommitted(itemID: nil))
    }

    public func sendCommandResults(_ results: [LiveCommandReceipt]) async throws {
        guard isConnected else { throw LiveBrainError.notConnected }
        let responses: [[String: Any]] = results.map { receipt in
            [
                "id": receipt.commandID,
                "name": "phone_action",
                "response": [
                    "succeeded": receipt.succeeded,
                    "error": receipt.errorCode ?? "",
                ],
            ]
        }
        let payload: [String: Any] = [
            "toolResponse": [
                "functionResponses": responses,
            ],
        ]
        try await sendJSON(payload)
    }

    public func updateViewportSize(width: Int, height: Int) async {
        sessionConfig.viewportWidth = max(1, width)
        sessionConfig.viewportHeight = max(1, height)
    }

    // MARK: - Private

    private func startBillingLoop() {
        billingTask?.cancel()
        let tick = config.billingTickSeconds
        billingTask = Task { [weak self] in
            while !Task.isCancelled {
                do {
                    try await Task.sleep(nanoseconds: UInt64(max(0.01, tick) * 1_000_000_000))
                } catch {
                    return
                }
                guard let self, await self.isConnected else { return }
                let snap = await self.quotaLedger.charge(seconds: tick)
                await self.emitBillingTick(snap)
            }
        }
    }

    private func emitBillingTick(_ snapshot: GeminiQuotaLedger.Snapshot) {
        let deltaCostCNY = (config.billingTickSeconds * (snapshot.ratePerMinuteUSD / 60.0)) * snapshot.usdToCNYRate
        continuation.yield(.usage(tokens: ModalityTokens(), costCNYEst: deltaCostCNY))
    }

    private func sendJSON(_ object: [String: Any]) async throws {
        let data = try JSONSerialization.data(withJSONObject: object)
        guard let text = String(data: data, encoding: .utf8) else {
            throw LiveBrainError.invalidResponse("Failed to encode JSON")
        }
        try await transport.send(.text(text))
    }

    private func consumeIncoming() async {
        for await message in transport.incoming {
            if Task.isCancelled { break }
            let data: Data? = switch message {
            case .text(let text): text.data(using: .utf8)
            case .data(let raw): raw
            }
            if let data {
                handleServerEvent(data)
            }
        }
        if isConnected {
            isConnected = false
            billingTask?.cancel()
            continuation.yield(.disconnected(reason: "Gemini Live WebSocket closed"))
        }
    }

    private func handleServerEvent(_ data: Data) {
        guard let json = try? JSONSerialization.jsonObject(with: data) as? [String: Any] else { return }

        if let serverContent = json["serverContent"] as? [String: Any] {
            if let modelTurn = serverContent["modelTurn"] as? [String: Any],
               let parts = modelTurn["parts"] as? [[String: Any]] {
                for part in parts {
                    if let text = part["text"] as? String {
                        continuation.yield(.textDelta(text))
                        emitParsedActions(parser.feed(text))
                    }
                    if let inlineData = part["inlineData"] as? [String: Any],
                       let mime = inlineData["mimeType"] as? String,
                       mime.hasPrefix("audio/pcm"),
                       let b64 = inlineData["data"] as? String,
                       let pcm = Data(base64Encoded: b64) {
                        continuation.yield(.audioPCM16(pcm, sampleRate: 24_000))
                    }
                }
            }
            if serverContent["turnComplete"] as? Bool == true {
                emitParsedActions(parser.finish())
            }
        }
    }

    private func emitParsedActions(_ actions: [Action]) {
        for rawAction in actions {
            let scaled = ModelCoordinates.normalized1000.toScreen(
                rawAction,
                width: Double(sessionConfig.viewportWidth),
                height: Double(sessionConfig.viewportHeight)
            )
            continuation.yield(.action(commandID: nil, action: scaled))
        }
    }
}
