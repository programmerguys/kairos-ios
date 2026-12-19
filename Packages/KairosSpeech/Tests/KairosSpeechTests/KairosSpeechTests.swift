import AVFoundation
import CoreMedia
import CoreVideo
import Foundation
import Testing
@testable import KairosSpeech

// MARK: - Mocks

final class MockAudioSessionBackend: AudioSessionBackend, @unchecked Sendable {
    private let lock = NSLock()
    private(set) var appliedProfiles: [KairosAudioSessionProfile] = []
    private(set) var deactivatedCount = 0

    func apply(profile: KairosAudioSessionProfile) throws {
        lock.withLock { appliedProfiles.append(profile) }
    }

    func deactivate() throws {
        lock.withLock { deactivatedCount += 1 }
    }
}

actor MockOnDeviceTTSBackend: OnDeviceTTSBackend {
    struct SpokenRecord: Equatable {
        let text: String
        let rate: OnDeviceSpeechRate
        let language: String
    }
    private(set) var spoken: [SpokenRecord] = []
    private(set) var stopCount = 0

    func speak(text: String, rate: OnDeviceSpeechRate, language: String) async {
        spoken.append(SpokenRecord(text: text, rate: rate, language: language))
    }

    func stop() async {
        stopCount += 1
    }
}

actor MockAudioDataPlayerBackend: AudioDataPlayerBackend {
    private(set) var playedClips: [Data] = []
    private(set) var stopCount = 0

    func play(audioData: Data) async throws {
        playedClips.append(audioData)
    }

    func stop() async {
        stopCount += 1
    }
}

struct MockFishAudioHTTPBackend: FishAudioHTTPBackend {
    let chunks: [Data]
    let chunkDelayNs: UInt64
    let errorToThrow: Error?

    init(chunks: [Data] = [], chunkDelayNs: UInt64 = 0, errorToThrow: Error? = nil) {
        self.chunks = chunks
        self.chunkDelayNs = chunkDelayNs
        self.errorToThrow = errorToThrow
    }

    func streamAudioChunks(for request: URLRequest) async throws -> AsyncThrowingStream<Data, Error> {
        if let errorToThrow { throw errorToThrow }
        let chunks = self.chunks
        let delay = self.chunkDelayNs
        return AsyncThrowingStream { continuation in
            let task = Task {
                for chunk in chunks {
                    if delay > 0 {
                        try? await Task.sleep(nanoseconds: delay)
                    }
                    if Task.isCancelled { break }
                    continuation.yield(chunk)
                }
                continuation.finish()
            }
            continuation.onTermination = { _ in task.cancel() }
        }
    }
}

actor MockPhotoLibrarySaver: PhotoLibrarySaverProtocol {
    private(set) var savedURLs: [URL] = []

    func saveVideoToPhotos(fileURL: URL) async throws {
        savedURLs.append(fileURL)
    }
}

// MARK: - Tests

@Suite("KairosAudioSessionManager & TapVibrationGate")
struct AudioSessionTests {
    @Test("Configures playAndRecord + voiceChat hardware AEC and enforces 300ms tap suppression")
    func configuresVoiceChatAECAnd300msTapGate() async throws {
        let backend = MockAudioSessionBackend()
        let manager = KairosAudioSessionManager(backend: backend, tapSuppressionWindow: 0.300)

        try await manager.activateVoiceChatAEC()
        let profile = await manager.activeProfile
        #expect(profile == .voiceChatAEC)
        #expect(profile?.category == "playAndRecord")
        #expect(profile?.mode == "voiceChat")
        #expect(profile?.hardwareAECEnabled == true)

        let tapTime = Date(timeIntervalSince1970: 1_700_000_000)
        await manager.notifyScreenTap(at: tapTime)

        #expect(await manager.shouldSuppressMicInput(at: tapTime.addingTimeInterval(0.050)) == true)
        #expect(await manager.shouldSuppressMicInput(at: tapTime.addingTimeInterval(0.299)) == true)
        #expect(await manager.shouldSuppressMicInput(at: tapTime.addingTimeInterval(0.300)) == false)
        #expect(await manager.shouldSuppressMicInput(at: tapTime.addingTimeInterval(0.500)) == false)
    }

    @Test("Configures playAndRecord + Mode.default (non-VoIP) with speaker, Bluetooth HFP, and mixWithOthers")
    func configuresDefaultPlayAndRecordNonVoIP() async throws {
        let backend = MockAudioSessionBackend()
        let manager = KairosAudioSessionManager(backend: backend, tapSuppressionWindow: 0.300)

        try await manager.activateDefaultPlayAndRecord()
        let profile = await manager.activeProfile
        #expect(profile == .defaultPlayAndRecord)
        #expect(profile?.category == "playAndRecord")
        #expect(profile?.mode == "default")
        #expect(profile?.hardwareAECEnabled == false)
        #expect(profile?.defaultToSpeaker == true)
        #expect(profile?.allowBluetoothHFP == true)
        #expect(profile?.mixWithOthers == true)

        try await manager.deactivate()
        #expect(await manager.activeProfile == nil)
        #expect(backend.deactivatedCount == 1)
    }
}

@Suite("KairosTTSRouter (3 Tiers & Fish Audio Buffering/Fallback)")
struct TTSRouterTests {
    @Test("Supports switching across nativeRealtimeAudio, onDeviceTTS (1.0x/1.15x/1.2x), and fishAudio")
    func supportsThreeTTSTiersAndRates() async {
        let onDevice = MockOnDeviceTTSBackend()
        let player = MockAudioDataPlayerBackend()
        let router = KairosTTSRouter(
            mode: .nativeRealtimeAudio,
            onDeviceBackend: onDevice,
            audioPlayer: player
        )

        let nativeResult = await router.speak("实时语音")
        #expect(nativeResult.engineUsed == .nativeRealtimeAudio)
        #expect(await onDevice.spoken.isEmpty)

        for rate in [OnDeviceSpeechRate.normal, .fast, .faster] {
            await router.setMode(.onDeviceTTS(rate: rate))
            let res = await router.speak("测试语速 \(rate.rawValue)")
            #expect(res.engineUsed == .onDeviceTTS)
            #expect(!res.didFallbackToOnDevice)
        }
        let records = await onDevice.spoken
        #expect(records.count == 3)
        #expect(records.map(\.rate) == [.normal, .fast, .faster])
    }

    @Test("Fish Audio s2-pro defaults to full-sentence buffering and plays complete assembled audio once")
    func fishAudioFullSentenceBuffering() async {
        let onDevice = MockOnDeviceTTSBackend()
        let player = MockAudioDataPlayerBackend()
        let chunks = [Data([0x01, 0x02]), Data([0x03, 0x04]), Data([0x05, 0x06])]
        let fishHTTP = MockFishAudioHTTPBackend(chunks: chunks, chunkDelayNs: 5_000_000)

        let config = FishAudioConfig()
        #expect(config.model == "s2-pro")
        #expect(config.fullSentenceBuffering == true)
        #expect(config.timeoutSeconds == 2.5)

        let router = KairosTTSRouter(
            mode: .fishAudio(config: config, fallbackRate: .fast),
            secretProvider: InMemorySpeechSecretProvider(fishAudioAPIKey: "test-fish-key"),
            onDeviceBackend: onDevice,
            audioPlayer: player,
            fishHTTPBackend: fishHTTP
        )

        let result = await router.speak("已经帮你打开微信了")
        #expect(result.engineUsed == .fishAudioBuffered)
        #expect(result.didFallbackToOnDevice == false)
        #expect(result.bufferedByteCount == 6)

        // Played exactly ONCE with the complete assembled buffer (anti-stutter)
        let clips = await player.playedClips
        #expect(clips.count == 1)
        #expect(clips[0] == Data([0x01, 0x02, 0x03, 0x04, 0x05, 0x06]))
        #expect(await onDevice.spoken.isEmpty)
    }

    @Test("Fish Audio falls back to onDeviceTTS on timeout")
    func fishAudioTimeoutFallsBackToOnDevice() async {
        let onDevice = MockOnDeviceTTSBackend()
        let player = MockAudioDataPlayerBackend()
        // Slow stream that exceeds the timeout
        let slowFish = MockFishAudioHTTPBackend(chunks: [Data([0x01])], chunkDelayNs: 500_000_000)
        let config = FishAudioConfig(fullSentenceBuffering: true, timeoutSeconds: 0.08)

        let router = KairosTTSRouter(
            mode: .fishAudio(config: config, fallbackRate: .faster),
            secretProvider: InMemorySpeechSecretProvider(fishAudioAPIKey: "test-fish-key"),
            onDeviceBackend: onDevice,
            audioPlayer: player,
            fishHTTPBackend: slowFish
        )

        let result = await router.speak("超时自动回退本机播报")
        #expect(result.engineUsed == .onDeviceTTS)
        #expect(result.didFallbackToOnDevice == true)
        #expect(result.fallbackReason != nil)
        #expect(await player.playedClips.isEmpty)
        let spoken = await onDevice.spoken
        #expect(spoken.count == 1)
        #expect(spoken[0].text == "超时自动回退本机播报")
        #expect(spoken[0].rate == .faster)
    }

    @Test("Fish Audio falls back to onDeviceTTS on network error")
    func fishAudioNetworkErrorFallsBackToOnDevice() async {
        let onDevice = MockOnDeviceTTSBackend()
        let player = MockAudioDataPlayerBackend()
        let failingFish = MockFishAudioHTTPBackend(errorToThrow: URLError(.notConnectedToInternet))

        let router = KairosTTSRouter(
            mode: .fishAudio(config: FishAudioConfig(), fallbackRate: .normal),
            secretProvider: InMemorySpeechSecretProvider(fishAudioAPIKey: "test-fish-key"),
            onDeviceBackend: onDevice,
            audioPlayer: player,
            fishHTTPBackend: failingFish
        )

        let result = await router.speak("断网自动回退")
        #expect(result.engineUsed == .onDeviceTTS)
        #expect(result.didFallbackToOnDevice == true)
        #expect(await onDevice.spoken.count == 1)
    }
}

@Suite("AutoScreenRecorder")
struct AutoScreenRecorderTests {
    @Test("Muxes bypassed PCM audio + video frames into an MP4 file and invokes PhotoLibrarySaver")
    func recordsBypassedPCMAndVideoToMP4() async throws {
        let photoSaver = MockPhotoLibrarySaver()
        let recorder = AutoScreenRecorder(photoSaver: photoSaver)

        let outputURL = FileManager.default.temporaryDirectory
            .appendingPathComponent("kairos-test-rec-\(UUID().uuidString).mp4")
        defer { try? FileManager.default.removeItem(at: outputURL) }

        try await recorder.startRecording(
            outputURL: outputURL,
            videoWidth: 160,
            videoHeight: 160,
            audioSampleRate: 24_000,
            audioChannels: 1
        )
        #expect(await recorder.isRecording == true)

        func makePixelBuffer() throws -> CVPixelBuffer {
            var pixelBuffer: CVPixelBuffer?
            let status = CVPixelBufferCreate(
                kCFAllocatorDefault,
                160,
                160,
                kCVPixelFormatType_32BGRA,
                [
                    kCVPixelBufferCGImageCompatibilityKey: true,
                    kCVPixelBufferCGBitmapContextCompatibilityKey: true,
                ] as CFDictionary,
                &pixelBuffer
            )
            #expect(status == kCVReturnSuccess)
            return try #require(pixelBuffer)
        }

        let frame0 = await recorder.appendVideoFrame(try makePixelBuffer(), presentationTime: CMTime(value: 0, timescale: 30))
        let frame1 = await recorder.appendVideoFrame(try makePixelBuffer(), presentationTime: CMTime(value: 1, timescale: 30))
        #expect(frame0 == true)
        #expect(frame1 == true)

        // Feed 1024 samples of silent PCM16 from the bypassed audio pipeline
        let pcmData = Data(count: 1024 * 2)
        let audioOK = await recorder.appendAudioPCM(
            RecordedPCMBuffer(
                pcm16Data: pcmData,
                sampleRate: 24_000,
                channelCount: 1,
                presentationTime: CMTime(value: 0, timescale: 24_000)
            )
        )
        #expect(audioOK == true)

        let finalURL = try await recorder.stopRecording(saveToPhotos: true)
        #expect(finalURL == outputURL)
        #expect(FileManager.default.fileExists(atPath: finalURL.path))
        let attrs = try FileManager.default.attributesOfItem(atPath: finalURL.path)
        let fileSize = attrs[.size] as? Int ?? 0
        #expect(fileSize > 0)
        #expect(await photoSaver.savedURLs == [outputURL])
    }
}
