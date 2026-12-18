import Foundation

/// Reason an automatic loopback connection attempt was considered.
public enum AutoConnectTrigger: String, Sendable {
    case launch
    case foreground
}

/// Outcome of evaluating whether Kairos should silently auto-connect the on-device loopback.
public enum AutoConnectDecision: Equatable, Sendable {
    case connect
    case skip(reason: String)
}

/// Pure, testable coordinator for automatic loopback connection on app launch and foreground resume.
///
/// Rules:
/// - Auto-connects only when a saved pairing exists and the link is currently idle/disconnected.
/// - Respects explicit user disconnect (`userManuallyDisconnected`) until the user manually
///   connects/pairs again or relaunches the app.
/// - Guards against concurrent re-entrancy (`inFlight`) and applies exponential backoff on
///   repeated foreground reconnect failures so it never fights an active session or proxy change.
@MainActor
public final class PhoneAutoConnectController {
    public private(set) var userManuallyDisconnected = false
    public private(set) var inFlight = false
    public private(set) var consecutiveFailures = 0
    public private(set) var lastAttemptAt: Date?

    private let now: () -> Date
    private let baseBackoffSeconds: TimeInterval
    private let maxBackoffSeconds: TimeInterval

    public init(
        baseBackoffSeconds: TimeInterval = 3.0,
        maxBackoffSeconds: TimeInterval = 30.0,
        now: @escaping () -> Date = Date.init
    ) {
        self.baseBackoffSeconds = baseBackoffSeconds
        self.maxBackoffSeconds = maxBackoffSeconds
        self.now = now
    }

    public func markUserManualDisconnect() {
        userManuallyDisconnected = true
        inFlight = false
    }

    public func markUserManualConnectOrPair() {
        userManuallyDisconnected = false
        consecutiveFailures = 0
    }

    public func markConnected() {
        inFlight = false
        consecutiveFailures = 0
    }

    public func markFailedOrEnded() {
        if inFlight {
            inFlight = false
            consecutiveFailures += 1
        }
    }

    public func evaluate(
        trigger: AutoConnectTrigger,
        hasSavedPairing: Bool,
        isConnectedOrBusy: Bool
    ) -> AutoConnectDecision {
        guard !userManuallyDisconnected else {
            return .skip(reason: "user_manually_disconnected")
        }
        guard hasSavedPairing else {
            return .skip(reason: "no_saved_pairing")
        }
        guard !isConnectedOrBusy else {
            return .skip(reason: "already_connected_or_busy")
        }
        guard !inFlight else {
            return .skip(reason: "in_flight")
        }
        if trigger == .foreground, let last = lastAttemptAt {
            let multiplier = consecutiveFailures > 0 ? pow(2.0, Double(consecutiveFailures - 1)) : 1.0
            let requiredDelay = min(maxBackoffSeconds, baseBackoffSeconds * multiplier)
            if now().timeIntervalSince(last) < requiredDelay {
                return .skip(reason: "backoff")
            }
        }
        inFlight = true
        lastAttemptAt = now()
        return .connect
    }
}
