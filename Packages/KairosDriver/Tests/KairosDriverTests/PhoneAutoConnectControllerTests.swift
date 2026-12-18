import Foundation
import Testing
@testable import KairosDriver

@Suite("PhoneAutoConnectController")
@MainActor
struct PhoneAutoConnectControllerTests {
    @Test("Auto-connects on launch when paired and idle, and blocks concurrent re-entrancy")
    func launchAutoConnectAndReentrancyGuard() {
        var now = Date(timeIntervalSince1970: 1_700_000_000)
        let controller = PhoneAutoConnectController(baseBackoffSeconds: 3, maxBackoffSeconds: 30, now: { now })

        // First launch evaluation triggers connect
        #expect(controller.evaluate(trigger: .launch, hasSavedPairing: true, isConnectedOrBusy: false) == .connect)
        #expect(controller.inFlight == true)

        // Concurrent re-entrancy while in-flight is blocked
        #expect(controller.evaluate(trigger: .foreground, hasSavedPairing: true, isConnectedOrBusy: false) == .skip(reason: "in_flight"))

        // Once connected, clears inFlight and resets failures
        controller.markConnected()
        #expect(controller.inFlight == false)
        #expect(controller.consecutiveFailures == 0)

        // Already connected -> skipped
        #expect(controller.evaluate(trigger: .foreground, hasSavedPairing: true, isConnectedOrBusy: true) == .skip(reason: "already_connected_or_busy"))
        now = now.addingTimeInterval(10)
    }

    @Test("Skips auto-connect when no saved pairing exists")
    func skipsWithoutSavedPairing() {
        let controller = PhoneAutoConnectController()
        #expect(controller.evaluate(trigger: .launch, hasSavedPairing: false, isConnectedOrBusy: false) == .skip(reason: "no_saved_pairing"))
        #expect(controller.inFlight == false)
    }

    @Test("Manual disconnect suppresses auto-reconnect until manual connect or pair")
    func manualDisconnectSuppressesAutoReconnect() {
        var now = Date(timeIntervalSince1970: 1_700_000_000)
        let controller = PhoneAutoConnectController(baseBackoffSeconds: 3, maxBackoffSeconds: 30, now: { now })

        controller.markUserManualDisconnect()
        #expect(controller.userManuallyDisconnected == true)
        #expect(controller.evaluate(trigger: .launch, hasSavedPairing: true, isConnectedOrBusy: false) == .skip(reason: "user_manually_disconnected"))
        #expect(controller.evaluate(trigger: .foreground, hasSavedPairing: true, isConnectedOrBusy: false) == .skip(reason: "user_manually_disconnected"))

        // User manually reconnects -> auto-connect resumes
        controller.markUserManualConnectOrPair()
        #expect(controller.userManuallyDisconnected == false)
        now = now.addingTimeInterval(10)
        #expect(controller.evaluate(trigger: .foreground, hasSavedPairing: true, isConnectedOrBusy: false) == .connect)
    }

    @Test("Foreground reconnect applies exponential backoff on repeated failures")
    func foregroundReconnectBackoff() {
        var now = Date(timeIntervalSince1970: 1_700_000_000)
        let controller = PhoneAutoConnectController(baseBackoffSeconds: 3, maxBackoffSeconds: 30, now: { now })

        // Attempt 1 (launch) fails -> consecutiveFailures = 1, next backoff = 3s
        #expect(controller.evaluate(trigger: .launch, hasSavedPairing: true, isConnectedOrBusy: false) == .connect)
        controller.markFailedOrEnded()
        #expect(controller.consecutiveFailures == 1)

        // Too soon (2s < 3s) -> skipped due to backoff
        now = now.addingTimeInterval(2)
        #expect(controller.evaluate(trigger: .foreground, hasSavedPairing: true, isConnectedOrBusy: false) == .skip(reason: "backoff"))

        // After 3s -> allowed, then fails again -> consecutiveFailures = 2, next backoff = 6s
        now = now.addingTimeInterval(1.5)
        #expect(controller.evaluate(trigger: .foreground, hasSavedPairing: true, isConnectedOrBusy: false) == .connect)
        controller.markFailedOrEnded()
        #expect(controller.consecutiveFailures == 2)

        // 4s < 6s -> still backed off
        now = now.addingTimeInterval(4)
        #expect(controller.evaluate(trigger: .foreground, hasSavedPairing: true, isConnectedOrBusy: false) == .skip(reason: "backoff"))

        // After 6s -> allowed
        now = now.addingTimeInterval(2.5)
        #expect(controller.evaluate(trigger: .foreground, hasSavedPairing: true, isConnectedOrBusy: false) == .connect)
    }
}
