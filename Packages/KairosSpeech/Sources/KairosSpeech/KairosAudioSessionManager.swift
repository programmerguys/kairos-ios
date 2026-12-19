import AVFoundation
import Foundation

/// Audio session profile applied by `KairosAudioSessionManager`.
public struct KairosAudioSessionProfile: Sendable, Equatable {
    public var category: String
    public var mode: String
    public var hardwareAECEnabled: Bool
    public var defaultToSpeaker: Bool
    public var allowBluetoothHFP: Bool
    public var mixWithOthers: Bool

    /// Non-VoIP full-duplex profile (`.playAndRecord` + `.default` + speaker/Bluetooth HFP/mixWithOthers).
    /// Avoids iOS marking the app as a VoIP call, which otherwise causes `displayservice` to reject
    /// screen/HID capture with `CoreDeviceError 9022`.
    public static let defaultPlayAndRecord = KairosAudioSessionProfile(
        category: "playAndRecord",
        mode: "default",
        hardwareAECEnabled: false,
        defaultToSpeaker: true,
        allowBluetoothHFP: true,
        mixWithOthers: true
    )

    public static let voiceChatAEC = KairosAudioSessionProfile(
        category: "playAndRecord",
        mode: "voiceChat",
        hardwareAECEnabled: true,
        defaultToSpeaker: true,
        allowBluetoothHFP: true,
        mixWithOthers: true
    )

    public init(
        category: String = "playAndRecord",
        mode: String = "default",
        hardwareAECEnabled: Bool = false,
        defaultToSpeaker: Bool = true,
        allowBluetoothHFP: Bool = true,
        mixWithOthers: Bool = true
    ) {
        self.category = category
        self.mode = mode
        self.hardwareAECEnabled = hardwareAECEnabled
        self.defaultToSpeaker = defaultToSpeaker
        self.allowBluetoothHFP = allowBluetoothHFP
        self.mixWithOthers = mixWithOthers
    }
}

/// Platform audio session backend abstraction so macOS unit tests can verify configuration
/// without requiring an iOS audio hardware daemon.
public protocol AudioSessionBackend: Sendable {
    func apply(profile: KairosAudioSessionProfile) throws
    func deactivate() throws
}

/// Default Apple `AVAudioSession` backend (honors `profile.mode`, defaulting to `.default` to avoid VoIP 9022).
public struct SystemAudioSessionBackend: AudioSessionBackend {
    public init() {}

    public func apply(profile: KairosAudioSessionProfile) throws {
        #if os(iOS)
        let session = AVAudioSession.sharedInstance()
        var options: AVAudioSession.CategoryOptions = []
        if profile.defaultToSpeaker { options.insert(.defaultToSpeaker) }
        if profile.allowBluetoothHFP { options.insert(.allowBluetoothHFP) }
        if profile.mixWithOthers { options.insert(.mixWithOthers) }
        let avMode: AVAudioSession.Mode = (profile.mode == "voiceChat") ? .voiceChat : .default
        try session.setCategory(.playAndRecord, mode: avMode, options: options)
        try? session.setPreferredSampleRate(48_000)
        try? session.setPreferredIOBufferDuration(0.01)
        try? session.setAllowHapticsAndSystemSoundsDuringRecording(true)
        try session.setActive(true)
        #endif
    }

    public func deactivate() throws {
        #if os(iOS)
        try AVAudioSession.sharedInstance().setActive(false, options: .notifyOthersOnDeactivation)
        #endif
    }
}

/// 300ms post-tap vibration suppression gate.
/// Drops or mutes microphone capture frames for `suppressionWindow` (default 0.300s) after
/// every simulated screen tap so haptic/taptic clicks do not trigger false voice barge-in.
public actor TapVibrationGate {
    public let suppressionWindow: TimeInterval
    private var lastTapAt: Date?

    public init(suppressionWindow: TimeInterval = 0.300) {
        self.suppressionWindow = max(0, suppressionWindow)
    }

    public func recordTap(at date: Date = Date()) {
        lastTapAt = date
    }

    public func isSuppressed(at date: Date = Date()) -> Bool {
        guard let lastTapAt else { return false }
        let elapsed = date.timeIntervalSince(lastTapAt)
        return elapsed >= 0 && elapsed < (suppressionWindow - 1e-6)
    }

    public func reset() {
        lastTapAt = nil
    }
}

/// Manages `AVAudioSession` (`.playAndRecord` + `.voiceChat` hardware AEC) and the 300ms tap-vibration gate.
public actor KairosAudioSessionManager {
    public nonisolated let vibrationGate: TapVibrationGate
    private let backend: any AudioSessionBackend
    public private(set) var activeProfile: KairosAudioSessionProfile?

    public init(
        backend: any AudioSessionBackend = SystemAudioSessionBackend(),
        tapSuppressionWindow: TimeInterval = 0.300
    ) {
        self.backend = backend
        self.vibrationGate = TapVibrationGate(suppressionWindow: tapSuppressionWindow)
    }

    public func activateDefaultPlayAndRecord() throws {
        let profile = KairosAudioSessionProfile.defaultPlayAndRecord
        try backend.apply(profile: profile)
        activeProfile = profile
    }

    public func activateVoiceChatAEC() throws {
        let profile = KairosAudioSessionProfile.voiceChatAEC
        try backend.apply(profile: profile)
        activeProfile = profile
    }

    public func deactivate() throws {
        try backend.deactivate()
        activeProfile = nil
    }

    public func notifyScreenTap(at date: Date = Date()) async {
        await vibrationGate.recordTap(at: date)
    }

    public func shouldSuppressMicInput(at date: Date = Date()) async -> Bool {
        await vibrationGate.isSuppressed(at: date)
    }
}
