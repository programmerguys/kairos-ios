import AVFoundation
import Foundation

/// Keychain secret injection protocol for speech services (zero hardcoded API keys).
public protocol SpeechSecretProvider: Sendable {
    func fishAudioAPIKey() throws -> String?
}

public struct InMemorySpeechSecretProvider: SpeechSecretProvider {
    private let key: String?
    public init(fishAudioAPIKey: String? = nil) {
        self.key = fishAudioAPIKey
    }
    public func fishAudioAPIKey() throws -> String? { key }
}

/// Supported speech rate presets for on-device `AVSpeechSynthesizer`.
public enum OnDeviceSpeechRate: Double, Sendable, CaseIterable, Codable {
    case normal = 1.0
    case fast = 1.15
    case faster = 1.2

    /// Maps the logical multiplier (1.0x / 1.15x / 1.2x) to `AVSpeechUtterance` rate space.
    public var avSpeechRate: Float {
        let base = AVSpeechUtteranceDefaultSpeechRate
        let scaled = base * Float(rawValue)
        return min(AVSpeechUtteranceMaximumSpeechRate, max(AVSpeechUtteranceMinimumSpeechRate, scaled))
    }
}

/// Configuration for Fish Audio `s2-pro` TTS.
public struct FishAudioConfig: Sendable, Equatable {
    public var endpointURL: URL
    public var model: String
    public var referenceID: String?
    public var format: String
    /// Default `true`: buffers the complete audio stream before playback to prevent mid-sentence stutter.
    public var fullSentenceBuffering: Bool
    /// Automatic fallback timeout to on-device TTS (default 2.5 seconds).
    public var timeoutSeconds: TimeInterval

    public init(
        endpointURL: URL = URL(string: "https://api.fish.audio/v1/tts")!,
        model: String = "s2-pro",
        referenceID: String? = nil,
        format: String = "mp3",
        fullSentenceBuffering: Bool = true,
        timeoutSeconds: TimeInterval = 2.5
    ) {
        self.endpointURL = endpointURL
        self.model = model
        self.referenceID = referenceID
        self.format = format
        self.fullSentenceBuffering = fullSentenceBuffering
        self.timeoutSeconds = timeoutSeconds
    }
}

/// Three switchable TTS tiers in Kairos.
public enum KairosTTSMode: Sendable, Equatable {
    /// Realtime brain's native audio output (no external/local TTS invoked).
    case nativeRealtimeAudio
    /// On-device `AVSpeechSynthesizer` at 1.0x / 1.15x / 1.2x.
    case onDeviceTTS(rate: OnDeviceSpeechRate = .fast)
    /// Fish Audio `s2-pro` with default full-sentence buffering and 2.5s auto-fallback to on-device TTS.
    case fishAudio(config: FishAudioConfig = .init(), fallbackRate: OnDeviceSpeechRate = .fast)
}

/// Outcome of a `KairosTTSRouter.speak(_:)` request.
public struct TTSSpeakResult: Sendable, Equatable {
    public enum EngineUsed: String, Sendable, Equatable {
        case nativeRealtimeAudio
        case onDeviceTTS
        case fishAudioBuffered
        case fishAudioStreamed
    }

    public let engineUsed: EngineUsed
    public let didFallbackToOnDevice: Bool
    public let fallbackReason: String?
    public let bufferedByteCount: Int

    public init(
        engineUsed: EngineUsed,
        didFallbackToOnDevice: Bool = false,
        fallbackReason: String? = nil,
        bufferedByteCount: Int = 0
    ) {
        self.engineUsed = engineUsed
        self.didFallbackToOnDevice = didFallbackToOnDevice
        self.fallbackReason = fallbackReason
        self.bufferedByteCount = bufferedByteCount
    }
}

// MARK: - Injectable Backends (for production & unit tests)

public protocol OnDeviceTTSBackend: Sendable {
    func speak(text: String, rate: OnDeviceSpeechRate, language: String) async
    func stop() async
}

public protocol AudioDataPlayerBackend: Sendable {
    func play(audioData: Data) async throws
    func stop() async
}

public protocol FishAudioHTTPBackend: Sendable {
    func streamAudioChunks(for request: URLRequest) async throws -> AsyncThrowingStream<Data, Error>
}

/// Native `AVSpeechSynthesizer` backend.
public actor SystemOnDeviceTTSBackend: OnDeviceTTSBackend {
    private let synthesizer = AVSpeechSynthesizer()

    public init() {}

    public func speak(text: String, rate: OnDeviceSpeechRate, language: String) async {
        let utterance = AVSpeechUtterance(string: text)
        utterance.voice = AVSpeechSynthesisVoice(language: language)
        utterance.rate = rate.avSpeechRate
        synthesizer.speak(utterance)
    }

    public func stop() async {
        synthesizer.stopSpeaking(at: .immediate)
    }
}

/// Native `AVAudioPlayer` backend for complete buffered Fish Audio clips.
public actor SystemAudioDataPlayerBackend: AudioDataPlayerBackend {
    private var player: AVAudioPlayer?

    public init() {}

    public func play(audioData: Data) async throws {
        let audioPlayer = try AVAudioPlayer(data: audioData)
        self.player = audioPlayer
        audioPlayer.prepareToPlay()
        audioPlayer.play()
    }

    public func stop() async {
        player?.stop()
        player = nil
    }
}

/// Native `URLSession` streaming backend for Fish Audio `s2-pro`.
public struct URLSessionFishAudioHTTPBackend: FishAudioHTTPBackend {
    private let session: URLSession

    public init(session: URLSession = .shared) {
        self.session = session
    }

    public func streamAudioChunks(for request: URLRequest) async throws -> AsyncThrowingStream<Data, Error> {
        let (bytes, response) = try await session.bytes(for: request)
        guard let http = response as? HTTPURLResponse, (200...299).contains(http.statusCode) else {
            let code = (response as? HTTPURLResponse)?.statusCode ?? -1
            throw KairosSpeechError.fishAudioHTTPError(code)
        }
        return AsyncThrowingStream { continuation in
            let task = Task {
                do {
                    var chunk = Data()
                    chunk.reserveCapacity(4096)
                    for try await byte in bytes {
                        chunk.append(byte)
                        if chunk.count >= 4096 {
                            continuation.yield(chunk)
                            chunk.removeAll(keepingCapacity: true)
                        }
                    }
                    if !chunk.isEmpty {
                        continuation.yield(chunk)
                    }
                    continuation.finish()
                } catch {
                    continuation.finish(throwing: error)
                }
            }
            continuation.onTermination = { _ in task.cancel() }
        }
    }
}

public enum KairosSpeechError: Error, LocalizedError, Sendable, Equatable {
    case missingFishAudioAPIKey
    case fishAudioTimeout
    case fishAudioHTTPError(Int)
    case emptyAudioStream

    public var errorDescription: String? {
        switch self {
        case .missingFishAudioAPIKey: "Missing Fish Audio API key"
        case .fishAudioTimeout: "Fish Audio request timed out"
        case .fishAudioHTTPError(let code): "Fish Audio HTTP error \(code)"
        case .emptyAudioStream: "Fish Audio returned an empty audio stream"
        }
    }
}

/// Routes speech synthesis across the 3 switchable TTS modes:
/// 1. `.nativeRealtimeAudio`
/// 2. `.onDeviceTTS` (`AVSpeechSynthesizer` at 1.0x / 1.15x / 1.2x)
/// 3. `.fishAudio` (`s2-pro`, default full-sentence buffering + 2.5s timeout/error fallback to on-device TTS)
public actor KairosTTSRouter {
    public private(set) var mode: KairosTTSMode
    private let language: String
    private let secretProvider: any SpeechSecretProvider
    private let onDeviceBackend: any OnDeviceTTSBackend
    private let audioPlayer: any AudioDataPlayerBackend
    private let fishHTTPBackend: any FishAudioHTTPBackend

    public init(
        mode: KairosTTSMode = .nativeRealtimeAudio,
        language: String = "zh-CN",
        secretProvider: any SpeechSecretProvider = InMemorySpeechSecretProvider(),
        onDeviceBackend: any OnDeviceTTSBackend = SystemOnDeviceTTSBackend(),
        audioPlayer: any AudioDataPlayerBackend = SystemAudioDataPlayerBackend(),
        fishHTTPBackend: any FishAudioHTTPBackend = URLSessionFishAudioHTTPBackend()
    ) {
        self.mode = mode
        self.language = language
        self.secretProvider = secretProvider
        self.onDeviceBackend = onDeviceBackend
        self.audioPlayer = audioPlayer
        self.fishHTTPBackend = fishHTTPBackend
    }

    public func setMode(_ newMode: KairosTTSMode) {
        self.mode = newMode
    }

    public func stop() async {
        await onDeviceBackend.stop()
        await audioPlayer.stop()
    }

    @discardableResult
    public func speak(_ text: String) async -> TTSSpeakResult {
        let trimmed = text.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty else {
            return TTSSpeakResult(engineUsed: .nativeRealtimeAudio)
        }

        switch mode {
        case .nativeRealtimeAudio:
            return TTSSpeakResult(engineUsed: .nativeRealtimeAudio)

        case .onDeviceTTS(let rate):
            await onDeviceBackend.speak(text: trimmed, rate: rate, language: language)
            return TTSSpeakResult(engineUsed: .onDeviceTTS)

        case .fishAudio(let config, let fallbackRate):
            do {
                let data = try await synthesizeFishAudio(text: trimmed, config: config)
                try await audioPlayer.play(audioData: data)
                return TTSSpeakResult(
                    engineUsed: config.fullSentenceBuffering ? .fishAudioBuffered : .fishAudioStreamed,
                    didFallbackToOnDevice: false,
                    bufferedByteCount: data.count
                )
            } catch {
                // Automatic fallback to on-device TTS on 2.5s timeout or network error.
                await onDeviceBackend.speak(text: trimmed, rate: fallbackRate, language: language)
                return TTSSpeakResult(
                    engineUsed: .onDeviceTTS,
                    didFallbackToOnDevice: true,
                    fallbackReason: error.localizedDescription,
                    bufferedByteCount: 0
                )
            }
        }
    }

    // MARK: - Fish Audio s2-pro Synthesis

    private func synthesizeFishAudio(text: String, config: FishAudioConfig) async throws -> Data {
        guard let apiKey = try secretProvider.fishAudioAPIKey(), !apiKey.isEmpty else {
            throw KairosSpeechError.missingFishAudioAPIKey
        }

        var request = URLRequest(url: config.endpointURL)
        request.httpMethod = "POST"
        request.timeoutInterval = config.timeoutSeconds
        request.setValue("Bearer \(apiKey)", forHTTPHeaderField: "Authorization")
        request.setValue("application/json", forHTTPHeaderField: "Content-Type")
        request.setValue(config.model, forHTTPHeaderField: "model")

        var body: [String: Any] = [
            "text": text,
            "format": config.format,
        ]
        if let referenceID = config.referenceID, !referenceID.isEmpty {
            body["reference_id"] = referenceID
        }
        request.httpBody = try JSONSerialization.data(withJSONObject: body)

        let immutableRequest = request
        let httpBackend = self.fishHTTPBackend
        let timeoutNs = UInt64(max(0.05, config.timeoutSeconds) * 1_000_000_000)

        return try await withThrowingTaskGroup(of: Data.self) { group in
            group.addTask {
                let stream = try await httpBackend.streamAudioChunks(for: immutableRequest)
                var completeBuffer = Data()
                for try await chunk in stream {
                    try Task.checkCancellation()
                    completeBuffer.append(chunk)
                }
                guard !completeBuffer.isEmpty else {
                    throw KairosSpeechError.emptyAudioStream
                }
                return completeBuffer
            }

            group.addTask {
                try await Task.sleep(nanoseconds: timeoutNs)
                throw KairosSpeechError.fishAudioTimeout
            }

            guard let result = try await group.next() else {
                throw KairosSpeechError.emptyAudioStream
            }
            group.cancelAll()
            return result
        }
    }
}
