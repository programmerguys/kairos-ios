import Foundation

/// Pure state machine deciding when WebRTC's `RTCAudioSession` should be re-activated after
/// iOS system audio interruptions (e.g. CoreDevice `displayservice` HID-auth bursts, phone calls,
/// Siri, or media server resets) without ever re-grabbing the microphone while the user paused.
public struct AudioSessionRecoveryPolicy: Sendable, Equatable {
    public enum Action: Sendable, Equatable {
        case none
        case recover(reason: String)
    }

    public private(set) var isSending: Bool = false
    public private(set) var isSuspended: Bool = false
    public private(set) var isInterrupted: Bool = false

    public init() {}

    public mutating func setSending(_ sending: Bool) {
        isSending = sending
        if !sending {
            isInterrupted = false
        }
    }

    public mutating func suspend() {
        isSuspended = true
    }

    public mutating func resume() {
        isSuspended = false
        isInterrupted = false
    }

    public mutating func handleInterruptionBegan() {
        isInterrupted = true
    }

    public mutating func handleInterruptionEnded() -> Action {
        isInterrupted = false
        guard isSending, !isSuspended else { return .none }
        return .recover(reason: "interruption_ended")
    }

    public mutating func handleMediaServicesReset() -> Action {
        isInterrupted = false
        guard isSending, !isSuspended else { return .none }
        return .recover(reason: "media_services_reset")
    }

    /// Called ~1.6s after the last HID command completes (just after DeviceHub tears down its
    /// on-demand `displayservice` HID-auth stream). If iOS delivered an interruption `.began`
    /// without a matching `.ended` (common while backgrounded), force a clean recovery.
    public mutating func handlePostHIDBurstCheck() -> Action {
        guard isSending, !isSuspended, isInterrupted else { return .none }
        isInterrupted = false
        return .recover(reason: "post_hid_burst")
    }
}
