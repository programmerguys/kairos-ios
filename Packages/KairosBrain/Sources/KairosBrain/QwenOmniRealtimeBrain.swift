import Foundation

/// Tracks conversation items for Qwen-Omni Realtime and trims stale image/audio items
/// using a sliding window: keeps the original goal, a compact step summary, and the most
/// recent `maxRetainedFrames` (default 3–4) screen frames. Once the step count exceeds
/// `cleanupThresholdSteps` (default 8), older image/audio item IDs are returned for
/// `conversation.item.delete` eviction.
public struct SlidingWindowContextManager: Sendable, Equatable {
    public struct TrackedItem: Sendable, Equatable {
        public enum Kind: String, Sendable, Equatable {
            case image
            case audio
        }
        public let itemID: String
        public let kind: Kind
        public let stepIndex: Int
        public let summaryNote: String?

        public init(itemID: String, kind: Kind, stepIndex: Int, summaryNote: String? = nil) {
            self.itemID = itemID
            self.kind = kind
            self.stepIndex = stepIndex
            self.summaryNote = summaryNote
        }
    }

    public let goal: String
    public let maxRetainedFrames: Int
    public let cleanupThresholdSteps: Int
    public private(set) var currentStep: Int = 0
    public private(set) var compactSummary: [String] = []
    public private(set) var retainedImages: [TrackedItem] = []
    public private(set) var retainedAudios: [TrackedItem] = []

    public init(
        goal: String,
        maxRetainedFrames: Int = 4,
        cleanupThresholdSteps: Int = 8
    ) {
        self.goal = goal
        self.maxRetainedFrames = max(1, maxRetainedFrames)
        self.cleanupThresholdSteps = max(1, cleanupThresholdSteps)
    }

    /// Registers a newly added image or audio conversation item for the current step and
    /// returns any stale item IDs that should be evicted via `conversation.item.delete`.
    @discardableResult
    public mutating func recordStep(
        itemID: String,
        kind: TrackedItem.Kind,
        summaryNote: String? = nil
    ) -> [String] {
        currentStep += 1
        let item = TrackedItem(itemID: itemID, kind: kind, stepIndex: currentStep, summaryNote: summaryNote)
        switch kind {
        case .image:
            retainedImages.append(item)
        case .audio:
            retainedAudios.append(item)
        }
        if let summaryNote, !summaryNote.isEmpty {
            compactSummary.append("S\(currentStep): \(summaryNote)")
        }
        return collectItemsToDelete()
    }

    /// Collects item IDs to delete once `currentStep > cleanupThresholdSteps`.
    public mutating func collectItemsToDelete() -> [String] {
        guard currentStep > cleanupThresholdSteps else { return [] }
        var toDelete: [String] = []

        if retainedImages.count > maxRetainedFrames {
            let overflow = retainedImages.count - maxRetainedFrames
            let evicted = retainedImages.prefix(overflow)
            toDelete.append(contentsOf: evicted.map(\.itemID))
            retainedImages.removeFirst(overflow)
        }

        // Keep at most `maxRetainedFrames` recent audio turns as well; evict older audio blobs.
        if retainedAudios.count > maxRetainedFrames {
            let overflow = retainedAudios.count - maxRetainedFrames
            let evicted = retainedAudios.prefix(overflow)
            toDelete.append(contentsOf: evicted.map(\.itemID))
            retainedAudios.removeFirst(overflow)
        }

        return toDelete
    }

    /// Builds the compact context header (goal + minimal summary) sent to the model.
    public func compactContextText() -> String {
        var lines: [String] = []
        if !goal.isEmpty {
            lines.append("Goal: \(goal)")
        }
        if !compactSummary.isEmpty {
            let recentSummary = compactSummary.suffix(6).joined(separator: " | ")
            lines.append("Summary: \(recentSummary)")
        }
        return lines.joined(separator: "\n")
    }

    public var framesKeptCount: Int {
        retainedImages.count
    }
}

/// Configuration for Aliyun Qwen3.8-Omni-Flash-Realtime Beijing direct WebSocket.
public struct QwenOmniRealtimeConfig: Sendable, Equatable {
    public var endpointURL: URL
    public var model: String
    public var presencePenalty: Double
    public var keepaliveIntervalSeconds: TimeInterval
    public var maxRetainedFrames: Int
    public var cleanupThresholdSteps: Int
    public var voice: String

    public init(
        endpointURL: URL = URL(string: "wss://dashscope.aliyuncs.com/api-ws/v1/realtime?model=qwen3.8-omni-flash-realtime")!,
        model: String = "qwen3.8-omni-flash-realtime",
        presencePenalty: Double = 0.0,
        keepaliveIntervalSeconds: TimeInterval = 290.0,
        maxRetainedFrames: Int = 4,
        cleanupThresholdSteps: Int = 8,
        voice: String = "Cherry"
    ) {
        self.endpointURL = endpointURL
        self.model = model
        self.presencePenalty = presencePenalty
        self.keepaliveIntervalSeconds = keepaliveIntervalSeconds
        self.maxRetainedFrames = maxRetainedFrames
        self.cleanupThresholdSteps = cleanupThresholdSteps
        self.voice = voice
    }
}

/// Aliyun `qwen3.8-omni-flash-realtime` Beijing direct WebSocket brain.
///
/// Protocol guarantees:
/// - Sends `session.update` with `presence_penalty = 0`.
/// - On `commitAudioTurn`, sends `input_audio_buffer.commit` and **waits for
///   `input_audio_buffer.committed`** before sending `response.create`.
/// - Parses `point: [x, y]` in 0-1000 normalized coordinates (as well as standard action lines).
/// - Runs a 290s keepalive heartbeat ping loop.
/// - Applies `SlidingWindowContextManager`: keeps goal + minimal summary + recent 3–4 frames,
///   and sends `conversation.item.delete` for stale image/audio items once steps > 8.
public actor QwenOmniRealtimeBrain: LiveBrainProtocol {
    public nonisolated let providerID: BrainProviderID = .qwenOmniRealtime
    public nonisolated let modelName: String
    public nonisolated let events: AsyncStream<LiveBrainEvent>

    private let continuation: AsyncStream<LiveBrainEvent>.Continuation
    private let transport: any WebSocketTransportProtocol
    private let secretProvider: any KeychainSecretProvider
    private let config: QwenOmniRealtimeConfig

    private var sessionConfig = LiveBrainSessionConfig()
    private var contextManager = SlidingWindowContextManager(goal: "")
    private var parser = ActionLineParser()
    private var isConnected = false
    private var receiveTask: Task<Void, Never>?
    private var heartbeatTask: Task<Void, Never>?

    /// Pending continuation waiting for `input_audio_buffer.committed` before `response.create`.
    private var commitWaiter: CheckedContinuation<String?, Never>?
    private var pendingCommitUserText: String?
    private var hasAppendedAudio = false

    public init(
        config: QwenOmniRealtimeConfig = .init(),
        transport: any WebSocketTransportProtocol = URLSessionWebSocketTransport(),
        secretProvider: any KeychainSecretProvider
    ) {
        self.config = config
        self.modelName = config.model
        self.transport = transport
        self.secretProvider = secretProvider
        (events, continuation) = AsyncStream.makeStream(of: LiveBrainEvent.self)
    }

    public func connect(configuration: LiveBrainSessionConfig) async throws {
        guard let apiKey = try secretProvider.secret(for: .dashscopeAPIKey), !apiKey.isEmpty else {
            throw LiveBrainError.missingSecret(.dashscopeAPIKey)
        }
        self.sessionConfig = configuration
        self.contextManager = SlidingWindowContextManager(
            goal: configuration.goal,
            maxRetainedFrames: config.maxRetainedFrames,
            cleanupThresholdSteps: config.cleanupThresholdSteps
        )
        self.parser = ActionLineParser()

        try await transport.connect(
            url: config.endpointURL,
            headers: [
                "Authorization": "Bearer \(apiKey)",
                "OpenAI-Beta": "realtime=v1",
            ]
        )
        isConnected = true
        hasAppendedAudio = false
        KairosLog.info(.brain, source: "QwenOmni", "WebSocket connected", metadata: ["model": config.model])

        // Configure session with presence_penalty = 0 and normalized 0-1000 prompt.
        let sessionUpdate: [String: Any] = [
            "event_id": UUID().uuidString,
            "type": "session.update",
            "session": [
                "model": config.model,
                "modalities": ["text", "audio"],
                "instructions": configuration.systemPrompt,
                "voice": config.voice,
                "input_audio_format": "pcm16",
                "output_audio_format": "pcm16",
                "presence_penalty": config.presencePenalty,
                "turn_detection": NSNull(),
            ],
        ]
        try await sendJSON(sessionUpdate)

        continuation.yield(.connected)

        receiveTask = Task { [weak self] in
            await self?.consumeIncoming()
        }
        startHeartbeat()
    }

    public func disconnect() async {
        heartbeatTask?.cancel()
        heartbeatTask = nil
        receiveTask?.cancel()
        receiveTask = nil
        if let waiter = commitWaiter {
            commitWaiter = nil
            waiter.resume(returning: nil)
        }
        isConnected = false
        hasAppendedAudio = false
        await transport.close()
        KairosLog.info(.brain, source: "QwenOmni", "Disconnected by client")
        continuation.yield(.disconnected(reason: "Disconnected by client"))
        continuation.finish()
    }

    public func sendScreenFrame(_ frame: LiveScreenFrame) async throws {
        guard isConnected else { throw LiveBrainError.notConnected }
        if frame.width != sessionConfig.viewportWidth || frame.height != sessionConfig.viewportHeight {
            await updateViewportSize(width: frame.width, height: frame.height)
        }
        let itemID = "img_\(UUID().uuidString.prefix(12))"
        let base64 = frame.jpegData.base64EncodedString()
        let createItem: [String: Any] = [
            "event_id": UUID().uuidString,
            "type": "conversation.item.create",
            "item": [
                "id": itemID,
                "type": "message",
                "role": "user",
                "content": [
                    [
                        "type": "input_image",
                        "image_url": "data:image/jpeg;base64,\(base64)",
                    ],
                ],
            ],
        ]
        try await sendJSON(createItem)

        let staleIDs = contextManager.recordStep(itemID: itemID, kind: .image, summaryNote: "frame \(frame.width)x\(frame.height)")
        try await evictContextItems(staleIDs)
    }

    public func sendAudioPCM16(_ pcmData: Data, sampleRate: Int) async throws {
        guard isConnected else { throw LiveBrainError.notConnected }
        let appendEvent: [String: Any] = [
            "event_id": UUID().uuidString,
            "type": "input_audio_buffer.append",
            "audio": pcmData.base64EncodedString(),
        ]
        try await sendJSON(appendEvent)
        hasAppendedAudio = true
    }

    /// Sends `input_audio_buffer.commit` (when PCM audio was buffered), waits for
    /// `input_audio_buffer.committed`, optionally appends `userText` as an `input_text` item,
    /// and then sends `response.create`.
    public func commitAudioTurn(userText: String?) async throws {
        guard isConnected else { throw LiveBrainError.notConnected }
        pendingCommitUserText = userText

        if hasAppendedAudio {
            hasAppendedAudio = false
            let commitEvent: [String: Any] = [
                "event_id": UUID().uuidString,
                "type": "input_audio_buffer.commit",
            ]
            try await sendJSON(commitEvent)

            // Wait for server `input_audio_buffer.committed` before sending `response.create`.
            let committedItemID: String? = await withCheckedContinuation { cont in
                commitWaiter = cont
            }

            if let committedItemID {
                let staleIDs = contextManager.recordStep(
                    itemID: committedItemID,
                    kind: .audio,
                    summaryNote: userText
                )
                try await evictContextItems(staleIDs)
            }
        }

        if let userText, !userText.isEmpty {
            let textItem: [String: Any] = [
                "event_id": UUID().uuidString,
                "type": "conversation.item.create",
                "item": [
                    "type": "message",
                    "role": "user",
                    "content": [
                        ["type": "input_text", "text": userText],
                    ],
                ],
            ]
            try await sendJSON(textItem)
        }

        guard isConnected else { return }
        var responsePayload: [String: Any] = [
            "modalities": ["text", "audio"],
            "presence_penalty": config.presencePenalty,
        ]
        let compactContext = contextManager.compactContextText()
        if !compactContext.isEmpty {
            responsePayload["instructions"] = "\(sessionConfig.systemPrompt)\n\n\(compactContext)"
        }
        let responseCreate: [String: Any] = [
            "event_id": UUID().uuidString,
            "type": "response.create",
            "response": responsePayload,
        ]
        KairosLog.info(.brain, source: "QwenOmni", "Sending response.create", metadata: ["hasText": "\(userText?.isEmpty == false)"])
        try await sendJSON(responseCreate)
    }

    public func sendCommandResults(_ results: [LiveCommandReceipt]) async throws {
        guard isConnected else { throw LiveBrainError.notConnected }
        let summary = results.map { "\($0.commandID):\($0.succeeded ? "ok" : ($0.errorCode ?? "failed"))" }.joined(separator: ", ")
        let item: [String: Any] = [
            "event_id": UUID().uuidString,
            "type": "conversation.item.create",
            "item": [
                "type": "message",
                "role": "user",
                "content": [
                    ["type": "input_text", "text": "Command results: \(summary)"],
                ],
            ],
        ]
        try await sendJSON(item)
    }

    public func updateViewportSize(width: Int, height: Int) async {
        sessionConfig.viewportWidth = max(1, width)
        sessionConfig.viewportHeight = max(1, height)
    }

    public func framesKeptCount() -> Int {
        contextManager.framesKeptCount
    }

    // MARK: - Coordinate & Point Parsing

    /// Converts a Qwen `point: [x, y]` (0-1000 normalized) into screen-point `Action.tapPoint`.
    public static func decodeNormalizedPoint(_ point: [Double], viewportWidth: Int, viewportHeight: Int) -> Action? {
        guard point.count == 2 else { return nil }
        let converted = ModelCoordinates.normalized1000.toScreen(
            x: point[0],
            y: point[1],
            width: Double(viewportWidth),
            height: Double(viewportHeight)
        )
        return .tapPoint(x: converted.x, y: converted.y)
    }

    // MARK: - Private Helpers

    private func startHeartbeat() {
        heartbeatTask?.cancel()
        let interval = config.keepaliveIntervalSeconds
        heartbeatTask = Task { [weak self] in
            while !Task.isCancelled {
                do {
                    try await Task.sleep(nanoseconds: UInt64(max(0.01, interval) * 1_000_000_000))
                } catch {
                    return
                }
                guard let self, await self.isConnected else { return }
                try? await self.transport.sendPing()
            }
        }
    }

    private func evictContextItems(_ itemIDs: [String]) async throws {
        for itemID in itemIDs {
            let deleteEvent: [String: Any] = [
                "event_id": UUID().uuidString,
                "type": "conversation.item.delete",
                "item_id": itemID,
            ]
            try await sendJSON(deleteEvent)
            continuation.yield(.contextItemDeleted(itemID: itemID))
        }
    }

    private func sendJSON(_ object: [String: Any]) async throws {
        let data = try JSONSerialization.data(withJSONObject: object)
        guard let text = String(data: data, encoding: .utf8) else {
            throw LiveBrainError.invalidResponse("Failed to encode JSON as UTF-8")
        }
        try await transport.send(.text(text))
    }

    private func consumeIncoming() async {
        for await message in transport.incoming {
            if Task.isCancelled { break }
            switch message {
            case .text(let text):
                if let data = text.data(using: .utf8) {
                    handleServerEvent(data)
                }
            case .data(let data):
                handleServerEvent(data)
            }
        }
        if let waiter = commitWaiter {
            commitWaiter = nil
            waiter.resume(returning: nil)
        }
        if isConnected {
            isConnected = false
            continuation.yield(.disconnected(reason: "WebSocket closed"))
        }
    }

    private func handleServerEvent(_ data: Data) {
        guard let json = try? JSONSerialization.jsonObject(with: data) as? [String: Any],
              let type = json["type"] as? String
        else { return }

        switch type {
        case "input_audio_buffer.committed":
            let itemID = json["item_id"] as? String
            continuation.yield(.turnCommitted(itemID: itemID))
            if let waiter = commitWaiter {
                commitWaiter = nil
                waiter.resume(returning: itemID)
            }

        case "response.text.delta", "response.audio_transcript.delta":
            if let delta = json["delta"] as? String {
                continuation.yield(.textDelta(delta))
                emitParsedActions(parser.feed(delta))
            }

        case "response.text.done", "response.done":
            emitParsedActions(parser.finish())
            if let response = json["response"] as? [String: Any],
               let usage = response["usage"] as? [String: Any] {
                let textIn = usage["input_tokens"] as? Int ?? 0
                let textOut = usage["output_tokens"] as? Int ?? 0
                let tokens = ModalityTokens(textInput: textIn, textOutput: textOut)
                // Qwen-Omni Flash Realtime approximate estimate (CNY)
                let costCNY = (Double(textIn) * 0.0000018) + (Double(textOut) * 0.000006)
                continuation.yield(.usage(tokens: tokens, costCNYEst: costCNY))
            }

        case "response.audio.delta":
            if let base64 = json["delta"] as? String,
               let pcm = Data(base64Encoded: base64) {
                continuation.yield(.audioPCM16(pcm, sampleRate: 24_000))
            }

        case "response.function_call_arguments.done":
            if let argsString = json["arguments"] as? String,
               let argsData = argsString.data(using: .utf8),
               let args = try? JSONSerialization.jsonObject(with: argsData) as? [String: Any],
               let rawPoint = args["point"] as? [NSNumber], rawPoint.count == 2 {
                let coords = rawPoint.map(\.doubleValue)
                if let action = Self.decodeNormalizedPoint(
                    coords,
                    viewportWidth: sessionConfig.viewportWidth,
                    viewportHeight: sessionConfig.viewportHeight
                ) {
                    continuation.yield(.action(commandID: json["call_id"] as? String, action: action))
                }
            }

        case "error":
            let errObj = json["error"] as? [String: Any]
            let msg = (errObj?["message"] as? String) ?? "Qwen-Omni server error"
            KairosLog.error(.brain, source: "QwenOmni", "Server error: \(msg)")
            if let waiter = commitWaiter {
                commitWaiter = nil
                waiter.resume(returning: nil)
            }
            continuation.yield(.error(msg))

        default:
            break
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
