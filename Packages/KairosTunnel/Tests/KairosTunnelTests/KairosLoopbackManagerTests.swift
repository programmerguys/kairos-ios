import Foundation
import Network
import Testing
@testable import KairosTunnel

private final class FakeProbe: LoopbackProbing, @unchecked Sendable {
    private let lock = NSLock()
    private var answers: [Bool]
    private(set) var timeouts: [Duration] = []
    init(_ answers: [Bool]) { self.answers = answers }
    func isReachable(_ endpoint: LoopbackEndpoint, timeout: Duration) async -> Bool {
        lock.withLock {
            timeouts.append(timeout)
            return answers.isEmpty ? false : answers.removeFirst()
        }
    }
    var calls: Int { lock.withLock { timeouts.count } }
}

private struct FakeDetector: ForeignVPNDetecting {
    let active: Bool
    func isOtherVPNActive() -> Bool { active }
}

@MainActor private final class FakeTunnel: EmbeddedTunnelControlling {
    var isLoopbackConnected = false
    var startError: Error?
    var starts = 0, stops = 0
    func startLoopback() async throws {
        starts += 1
        if let startError { throw startError }
        isLoopbackConnected = true
    }
    func stopLoopback() { stops += 1; isLoopbackConnected = false }
}

@MainActor private func manager(_ mode: LoopbackTransportMode = .auto, probe: FakeProbe, tunnel: FakeTunnel,
                                otherVPN: Bool = false, policy: ForeignVPNPolicy = .yield) -> KairosLoopbackManager {
    KairosLoopbackManager(tunnel: tunnel, mode: mode, foreignVPNPolicy: policy, probe: probe,
                          vpnDetector: FakeDetector(active: otherVPN))
}

@Suite @MainActor struct KairosLoopbackManagerTests {
    @Test func autoReusesExistingProxyRouteAndNeverStartsVPN() async throws {
        for egress in [ModelEgress.domesticDirect, .needsProxy] {
            let probe = FakeProbe([true]), tunnel = FakeTunnel()
            let decision = try await manager(probe: probe, tunnel: tunnel, otherVPN: true).activate(for: egress)
            #expect(decision.outcome == .ready(.externalProxy))
            #expect(decision.serviceReachable && !decision.startedEmbeddedTunnel)
            #expect(tunnel.starts == 0)
            #expect(probe.timeouts == [.milliseconds(300)])
        }
    }

    @Test func autoStartsEmbeddedTunnelForDomesticModelWhenNothingElseIsUp() async throws {
        let probe = FakeProbe([false, true]), tunnel = FakeTunnel()
        let m = manager(probe: probe, tunnel: tunnel)
        let decision = try await m.activate(for: .domesticDirect)
        #expect(decision.outcome == .ready(.embeddedTunnel))
        #expect(decision.startedEmbeddedTunnel && decision.serviceReachable)
        #expect(tunnel.starts == 1)
        #expect(probe.timeouts == [.milliseconds(300), .seconds(2)])
        m.deactivate()
        #expect(tunnel.stops == 1)
        m.deactivate()
        #expect(tunnel.stops == 1)
    }

    @Test func autoNeverDisplacesTheProxyAnOverseasModelNeeds() async throws {
        let probe = FakeProbe([false]), tunnel = FakeTunnel()
        let decision = try await manager(probe: probe, tunnel: tunnel).activate(for: .needsProxy)
        #expect(decision.outcome == .unavailable(.proxyLoopbackMissing))
        #expect(tunnel.starts == 0)
    }

    @Test func autoYieldsToForeignVPNUnlessPolicySaysDisplace() async throws {
        var probe = FakeProbe([false]); var tunnel = FakeTunnel()
        let yielded = try await manager(probe: probe, tunnel: tunnel, otherVPN: true).activate(for: .domesticDirect)
        #expect(yielded.outcome == .unavailable(.foreignVPNWouldBeDisplaced))
        #expect(tunnel.starts == 0)
        probe = FakeProbe([false, false]); tunnel = FakeTunnel()
        let displaced = try await manager(probe: probe, tunnel: tunnel, otherVPN: true, policy: .displace)
            .activate(for: .domesticDirect)
        #expect(displaced.outcome == .ready(.embeddedTunnel))
        #expect(!displaced.serviceReachable) // tunnel up, developer services not yet answering
        #expect(tunnel.starts == 1)
    }

    @Test func forcedExternalModeFailsInsteadOfFallingBack() async throws {
        let probe = FakeProbe([false]), tunnel = FakeTunnel()
        let decision = try await manager(.externalProxyRoute, probe: probe, tunnel: tunnel).activate(for: .domesticDirect)
        #expect(decision.outcome == .unavailable(.externalRouteUnreachable))
        #expect(tunnel.starts == 0)
    }

    @Test func forcedEmbeddedModeSkipsThePreProbeAndReportsStartFailure() async throws {
        let probe = FakeProbe([true]), tunnel = FakeTunnel()
        let ok = try await manager(.embeddedTunnel, probe: probe, tunnel: tunnel).activate(for: .needsProxy)
        #expect(ok.outcome == .ready(.embeddedTunnel) && probe.calls == 1)
        let failing = FakeTunnel(); failing.startError = TunnelError.connectionTimedOut
        let m = manager(.embeddedTunnel, probe: FakeProbe([]), tunnel: failing)
        let failed = try await m.activate(for: .domesticDirect)
        #expect(failed.outcome == .unavailable(.embeddedTunnelFailed))
        #expect(failed.lastErrorDetail == TunnelError.connectionTimedOut.errorDescription)
        #expect(m.lastEmbeddedTunnelError == TunnelError.connectionTimedOut.errorDescription)
        m.deactivate()
        #expect(failing.stops == 0) // never started, so never ours to stop
    }

    @Test func alreadyConnectedEmbeddedTunnelIsReusedButNotOwned() async throws {
        let probe = FakeProbe([true]), tunnel = FakeTunnel(); tunnel.isLoopbackConnected = true
        let m = manager(.externalProxyRoute, probe: probe, tunnel: tunnel)
        let decision = try await m.activate(for: .needsProxy)
        #expect(decision.outcome == .ready(.embeddedTunnel) && !decision.startedEmbeddedTunnel)
        #expect(tunnel.starts == 0)
        m.deactivate()
        #expect(tunnel.stops == 0)
    }

    @Test func vpnInterfaceHeuristic() {
        #expect(SystemVPNDetector.containsTunnelInterface(["en0", "utun4"]))
        #expect(SystemVPNDetector.containsTunnelInterface(["ipsec0"]))
        #expect(!SystemVPNDetector.containsTunnelInterface(["en0", "pdp_ip0", "lo0"]))
    }

    @Test func deviceLinkExternalProxyReusesKernelRouteBeforeServiceListens() async throws {
        // Before pairing completes, 10.7.0.1:49152 may not answer TCP yet,
        // but Shadowrocket's Include Route 10.7.0.1/32 already routes it to utun.
        let probe = FakeProbe([false]), tunnel = FakeTunnel()
        let m = manager(.externalProxyRoute, probe: probe, tunnel: tunnel, otherVPN: true)
        let decision = try await m.prepareForDeviceLink(hasTunnelRoute: { true })
        #expect(decision.outcome == .ready(.externalProxy))
        #expect(!decision.startedEmbeddedTunnel)
        #expect(tunnel.starts == 0)
        m.deactivate()
        #expect(tunnel.stops == 0)
    }

    @Test func deviceLinkExternalProxyNeverStartsEmbeddedTunnelWhenUnrouted() async throws {
        let probe = FakeProbe([false]), tunnel = FakeTunnel()
        let m = manager(.externalProxyRoute, probe: probe, tunnel: tunnel, otherVPN: true)
        let decision = try await m.prepareForDeviceLink(hasTunnelRoute: { false })
        #expect(decision.outcome == .unavailable(.externalRouteUnreachable))
        #expect(tunnel.starts == 0)
        #expect(LoopbackUnavailableReason.externalRouteUnreachable.errorDescription?.contains("Include Route 10.7.0.1/32") == true)
    }

    @Test func deviceLinkAutoSkipsEmbeddedTunnelWhenExternalVPNRoutesLoopback() async throws {
        let probe = FakeProbe([false]), tunnel = FakeTunnel()
        let m = manager(.auto, probe: probe, tunnel: tunnel, otherVPN: true)
        let decision = try await m.prepareForDeviceLink(hasTunnelRoute: { true })
        #expect(decision.outcome == .ready(.externalProxy))
        #expect(!decision.startedEmbeddedTunnel)
        #expect(tunnel.starts == 0)
        m.deactivate()
        #expect(tunnel.stops == 0)
    }

    @Test func deviceLinkAutoNeverDisplacesRunningExternalVPNWhenRouteMissing() async throws {
        let probe = FakeProbe([false]), tunnel = FakeTunnel()
        let m = manager(.auto, probe: probe, tunnel: tunnel, otherVPN: true)
        let decision = try await m.prepareForDeviceLink(hasTunnelRoute: { false })
        #expect(decision.outcome == .unavailable(.foreignVPNWouldBeDisplaced))
        #expect(tunnel.starts == 0)
        #expect(LoopbackUnavailableReason.foreignVPNWouldBeDisplaced.errorDescription?.contains("Include Route 10.7.0.1/32") == true)
    }

    @Test func deviceLinkAutoStartsEmbeddedTunnelWhenNoExternalVPNIsActive() async throws {
        let probe = FakeProbe([false, true]), tunnel = FakeTunnel()
        let m = manager(.auto, probe: probe, tunnel: tunnel, otherVPN: false)
        let decision = try await m.prepareForDeviceLink(hasTunnelRoute: { false })
        #expect(decision.outcome == .ready(.embeddedTunnel))
        #expect(decision.startedEmbeddedTunnel)
        #expect(tunnel.starts == 1)
        m.deactivate()
        #expect(tunnel.stops == 1)
    }
}

/// Real sockets on 127.0.0.1: a listening port is reachable, a closed one is
/// refused well before the deadline, and an unroutable peer obeys the deadline.
@Suite struct TCPLoopbackProbeTests {
    @Test func reachableListenerAndRefusedPort() async throws {
        let listener = try NWListener(using: .tcp, on: .any)
        listener.newConnectionHandler = { $0.start(queue: .global()); $0.cancel() }
        let ready = AsyncStream<UInt16> { continuation in
            listener.stateUpdateHandler = { state in
                if case .ready = state, let port = listener.port?.rawValue { continuation.yield(port); continuation.finish() }
            }
        }
        listener.start(queue: .global())
        defer { listener.cancel() }
        var iterator = ready.makeAsyncIterator()
        let port = try #require(await iterator.next())
        let probe = TCPLoopbackProbe()
        #expect(await probe.isReachable(LoopbackEndpoint(host: "127.0.0.1", port: port), timeout: .milliseconds(300)))
        listener.cancel()
        try await Task.sleep(for: .milliseconds(50))
        let start = ContinuousClock.now
        let closed = await probe.isReachable(LoopbackEndpoint(host: "127.0.0.1", port: port), timeout: .milliseconds(300))
        #expect(!closed)
        #expect(ContinuousClock.now - start < .milliseconds(1000))
    }

    @Test func deadlineIsHonoured() async {
        let start = ContinuousClock.now
        _ = await TCPLoopbackProbe().isReachable(LoopbackEndpoint(host: "192.0.2.1", port: 49152),
                                                timeout: .milliseconds(300))
        #expect(ContinuousClock.now - start < .milliseconds(1500))
    }
}
