import Testing
@testable import KairosDriver

@Suite("AudioSessionRecoveryPolicy")
struct AudioSessionRecoveryPolicyTests {
    @Test("Recovers when interruption ends during active sending session")
    func recoversOnInterruptionEnd() {
        var policy = AudioSessionRecoveryPolicy()
        policy.setSending(true)

        policy.handleInterruptionBegan()
        #expect(policy.isInterrupted == true)

        let action = policy.handleInterruptionEnded()
        #expect(action == .recover(reason: "interruption_ended"))
        #expect(policy.isInterrupted == false)
    }

    @Test("Never re-grabs microphone while user-paused")
    func respectsUserPause() {
        var policy = AudioSessionRecoveryPolicy()
        policy.setSending(true)
        policy.suspend()

        policy.handleInterruptionBegan()
        #expect(policy.handleInterruptionEnded() == .none)
        #expect(policy.handleMediaServicesReset() == .none)
        #expect(policy.handlePostHIDBurstCheck() == .none)
    }

    @Test("Post-HID burst recovers if interruption began without ended notification")
    func postHIDBurstRecoversStuckInterruption() {
        var policy = AudioSessionRecoveryPolicy()
        policy.setSending(true)

        policy.handleInterruptionBegan()
        let action = policy.handlePostHIDBurstCheck()
        #expect(action == .recover(reason: "post_hid_burst"))
        #expect(policy.isInterrupted == false)
        // Second check is a no-op once recovered.
        #expect(policy.handlePostHIDBurstCheck() == .none)
    }

    @Test("Post-HID burst is a no-op when no interruption occurred")
    func postHIDBurstNoOpWithoutInterruption() {
        var policy = AudioSessionRecoveryPolicy()
        policy.setSending(true)
        #expect(policy.handlePostHIDBurstCheck() == .none)
    }

    @Test("Media services reset triggers recovery only when active and unsuspended")
    func mediaServicesResetRecovery() {
        var policy = AudioSessionRecoveryPolicy()
        #expect(policy.handleMediaServicesReset() == .none)

        policy.setSending(true)
        #expect(policy.handleMediaServicesReset() == .recover(reason: "media_services_reset"))

        policy.setSending(false)
        #expect(policy.handleMediaServicesReset() == .none)
    }
}
