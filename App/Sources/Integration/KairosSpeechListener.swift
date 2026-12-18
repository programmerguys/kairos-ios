import AVFoundation
import CoreMedia
import Foundation
import KairosBrain
import KairosSpeech
import Speech

/// Microphone in: one `AVAudioEngine` input with Apple's voice-processing I/O (hardware echo
/// cancellation), so Kairos hears the user and not its own voice. The same tap feeds
///   - on-device speech recognition (partials + committed utterances for `AgentLoop`),
///   - a level meter for the orb, and
///   - PCM16 copies for the passive screen recorder (no second capture session is ever opened).
@MainActor
final class KairosSpeechListener {
    enum Failure: Error, LocalizedError {
        case microphoneDenied, speechDenied, recognizerUnavailable
        var errorDescription: String? {
            switch self {
            case .microphoneDenied: "未获得麦克风权限"
            case .speechDenied: "未获得语音识别权限"
            case .recognizerUnavailable: "本机语音识别暂不可用"
            }
        }
    }

    var onPartial: ((String) -> Void)?
    var onUtterance: ((String) -> Void)?
    var onVoiceActivity: (() -> Void)?
    var onLevel: ((Float) -> Void)?
    /// PCM16 mono copies of what the mic hears, for the screen recorder.
    var onPCM: (@Sendable (RecordedPCMBuffer) -> Void)?
    /// Returns true while input must be ignored (muted, or the 300 ms after a simulated tap).
    var isSuppressed: () -> Bool = { false }

    private let engine = AVAudioEngine()
    private let recognizer = SFSpeechRecognizer(locale: Locale(identifier: "zh-CN"))
    private var request: SFSpeechAudioBufferRecognitionRequest?
    private var task: SFSpeechRecognitionTask?
    private var running = false
    private var lastPartial = ""
    private var speaking = false
    private var endpointTask: Task<Void, Never>?
    private let hostStart = CMClockGetTime(CMClockGetHostTimeClock())

    var isRunning: Bool { running }
    /// The mic's hardware rate, known after `start()`.
    private(set) var sampleRate: Double = 48_000
    private let player = AVAudioPlayerNode()
    private var playerFormat: AVAudioFormat?

    func start() async throws {
        guard !running else { return }
        guard await AVAudioApplication.requestRecordPermission() else { throw Failure.microphoneDenied }
        let speechStatus = await withCheckedContinuation { continuation in
            SFSpeechRecognizer.requestAuthorization { continuation.resume(returning: $0) }
        }
        guard speechStatus == .authorized else { throw Failure.speechDenied }
        guard let recognizer, recognizer.isAvailable else { throw Failure.recognizerUnavailable }

        let input = engine.inputNode
        try? input.setVoiceProcessingEnabled(true)
        let format = input.outputFormat(forBus: 0)
        sampleRate = format.sampleRate
        input.removeTap(onBus: 0)
        let tapHandler = makeTapHandler(sampleRate: format.sampleRate)
        input.installTap(onBus: 0, bufferSize: 1024, format: format, block: tapHandler)
        engine.prepare()
        try engine.start()
        running = true
        KairosLog.info(.audio, source: "SpeechListener", "AVAudioEngine started", metadata: [
            "sampleRate": "\(Int(sampleRate))",
            "onDeviceASR": "\(recognizer.supportsOnDeviceRecognition)"
        ])
        beginRecognition(with: recognizer)
    }

    func stop() {
        guard running else { return }
        running = false
        endpointTask?.cancel()
        endpointTask = nil
        task?.cancel()
        task = nil
        request?.endAudio()
        request = nil
        player.stop()
        engine.inputNode.removeTap(onBus: 0)
        engine.stop()
        onLevel?(0)
        KairosLog.info(.audio, source: "SpeechListener", "AVAudioEngine stopped")
    }

    /// Plays a realtime brain's native voice through the same engine, so the voice-processing
    /// unit has it as the echo reference and the mic does not hear Kairos talking.
    func play(pcm16: Data, sampleRate rate: Int) {
        guard running, rate > 0, !pcm16.isEmpty,
              let format = AVAudioFormat(commonFormat: .pcmFormatFloat32, sampleRate: Double(rate), channels: 1, interleaved: false)
        else { return }
        if playerFormat?.sampleRate != format.sampleRate {
            if engine.attachedNodes.contains(player) { engine.disconnectNodeOutput(player) } else { engine.attach(player) }
            engine.connect(player, to: engine.mainMixerNode, format: format)
            playerFormat = format
        }
        let frames = pcm16.count / 2
        guard let buffer = AVAudioPCMBuffer(pcmFormat: format, frameCapacity: AVAudioFrameCount(frames)),
              let dst = buffer.floatChannelData?[0] else { return }
        buffer.frameLength = AVAudioFrameCount(frames)
        pcm16.withUnsafeBytes { raw in
            let src = raw.bindMemory(to: Int16.self)
            for i in 0..<frames { dst[i] = Float(src[i]) / Float(Int16.max) }
        }
        player.scheduleBuffer(buffer)
        if !player.isPlaying { player.play() }
    }

    func stopPlayback() { player.stop() }

    // MARK: Private

    private func beginRecognition(with recognizer: SFSpeechRecognizer) {
        let request = SFSpeechAudioBufferRecognitionRequest()
        request.shouldReportPartialResults = true
        if recognizer.supportsOnDeviceRecognition { request.requiresOnDeviceRecognition = true }
        request.addsPunctuation = true
        self.request = request
        lastPartial = ""
        task = recognizer.recognitionTask(with: request) { [weak self] result, error in
            let text = result?.bestTranscription.formattedString
            let isFinal = result?.isFinal ?? false
            let errorMessage = error?.localizedDescription
            Task { @MainActor in self?.handle(text: text, isFinal: isFinal, errorMessage: errorMessage) }
        }
    }

    private func handle(text: String?, isFinal: Bool, errorMessage: String?) {
        guard running else { return }
        if let text, !text.isEmpty, text != lastPartial {
            lastPartial = text
            if isFinal {
                endpointTask?.cancel()
                endpointTask = nil
                KairosLog.info(.audio, source: "SpeechListener", "Utterance finalized (\(text.count) chars)")
                onUtterance?(text)
            } else {
                onPartial?(text)
                scheduleSilenceEndpoint()
            }
        }
        if isFinal || errorMessage != nil, let recognizer {
            endpointTask?.cancel()
            endpointTask = nil
            if errorMessage != nil, !lastPartial.isEmpty, !isFinal {
                let committed = lastPartial
                lastPartial = ""
                KairosLog.info(.audio, source: "SpeechListener", "Committing partial on recognizer reset (\(committed.count) chars)")
                onUtterance?(committed)
            } else if let errorMessage {
                KairosLog.debug(.audio, source: "SpeechListener", "ASR cycle reset: \(errorMessage)")
            }
            // One recognition task per utterance; start the next right away (continuous listening).
            task = nil
            request?.endAudio()
            beginRecognition(with: recognizer)
        }
    }

    /// On-device `SFSpeechRecognizer` often keeps streaming partials without emitting `isFinal`
    /// between sentences. Finalize after 1.1s of quiet so non-WebRTC brains always receive utterances.
    private func scheduleSilenceEndpoint() {
        endpointTask?.cancel()
        let snapshot = lastPartial
        endpointTask = Task { [weak self] in
            try? await Task.sleep(for: .milliseconds(1100))
            guard !Task.isCancelled, let self, self.running, !self.speaking,
                  !snapshot.isEmpty, self.lastPartial == snapshot else { return }
            self.lastPartial = ""
            KairosLog.info(.audio, source: "SpeechListener", "Silence endpoint -> committing utterance (\(snapshot.count) chars)")
            self.onUtterance?(snapshot)
            self.task?.cancel()
            self.task = nil
            self.request?.endAudio()
            if let recognizer = self.recognizer {
                self.beginRecognition(with: recognizer)
            }
        }
    }

    private func receive(level: Float) {
        onLevel?(level)
        let loud = level > 0.12
        if loud && !speaking { onVoiceActivity?() }
        speaking = loud
    }

    /// Built outside the main actor: the tap runs on the audio thread.
    private nonisolated func makeTapHandler(sampleRate: Double) -> AVAudioNodeTapBlock {
        let start = hostStart
        return { [weak self] buffer, _ in
            guard let self else { return }
            let level = Self.rms(buffer)
            let pcm = Self.pcm16(buffer)
            let time = CMTimeSubtract(CMClockGetTime(CMClockGetHostTimeClock()), start)
            nonisolated(unsafe) let unsafeBuffer = buffer
            Task { @MainActor in
                guard self.running, !self.isSuppressed() else { return }
                self.request?.append(unsafeBuffer)
                self.receive(level: level)
                if let pcm { self.onPCM?(RecordedPCMBuffer(pcm16Data: pcm, sampleRate: sampleRate, presentationTime: time)) }
            }
        }
    }

    private nonisolated static func rms(_ buffer: AVAudioPCMBuffer) -> Float {
        guard let samples = buffer.floatChannelData?[0], buffer.frameLength > 0 else { return 0 }
        var sum: Float = 0
        for i in 0..<Int(buffer.frameLength) { sum += samples[i] * samples[i] }
        return min(1, sqrt(sum / Float(buffer.frameLength)) * 6)
    }

    private nonisolated static func pcm16(_ buffer: AVAudioPCMBuffer) -> Data? {
        guard let samples = buffer.floatChannelData?[0], buffer.frameLength > 0 else { return nil }
        var out = Data(count: Int(buffer.frameLength) * 2)
        out.withUnsafeMutableBytes { raw in
            let dst = raw.bindMemory(to: Int16.self)
            for i in 0..<Int(buffer.frameLength) {
                dst[i] = Int16(max(-1, min(1, samples[i])) * Float(Int16.max))
            }
        }
        return out
    }
}
