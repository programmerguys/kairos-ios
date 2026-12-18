import Foundation
import Network

// Kairos dual-channel loopback.
//
// The phone talks to its own developer services at 10.7.0.1:49152. That address
// must be reflected back on-device by *some* packet tunnel. iOS runs only one
// VPN at a time, so starting the embedded CellUse tunnel silently stops whatever
// VPN the user already has up (a proxy for overseas models, RoamRun, ...).
//
// Channel 1 (`externalProxyRoute`): the user's proxy app already reflects the
// loopback address. Reuse it and never touch VPN preferences.
// Channel 2 (`embeddedTunnel`): no one reflects it yet. Start our own tunnel,
// but only when that cannot take down a route the user depends on.

/// How Kairos reaches the on-device developer-service address.
public enum LoopbackTransportMode: String, Codable, Sendable, CaseIterable {
    /// Probe first; reuse an existing route, else start the embedded tunnel when safe.
    case auto
    /// Only ever use a route configured in another VPN/proxy app. Never start ours.
    case externalProxyRoute
    /// Always use the embedded packet tunnel (explicit user choice).
    case embeddedTunnel
}

/// Where the active model's traffic has to go. A model that needs an overseas
/// proxy cannot survive the proxy VPN being replaced by ours.
public enum ModelEgress: String, Codable, Sendable {
    case domesticDirect
    case needsProxy
}

/// What to do when another VPN is up but does not reflect the loopback address.
public enum ForeignVPNPolicy: String, Codable, Sendable {
    /// Leave the other VPN alone and report why the loopback is unavailable.
    case yield
    /// Start the embedded tunnel anyway (iOS stops the other VPN).
    case displace
}

public struct LoopbackEndpoint: Equatable, Hashable, Sendable {
    public let host: String
    public let port: UInt16
    public init(host: String, port: UInt16) { self.host = host; self.port = port }
    /// RemoteXPC / developer-service port behind the standard tunnel peer.
    public static let developerServices = LoopbackEndpoint(
        host: TunnelConfiguration.standard.deviceAddress, port: 49152)
}

public enum LoopbackRoute: String, Codable, Equatable, Sendable {
    case externalProxy
    case embeddedTunnel
}

public enum LoopbackUnavailableReason: String, Codable, Equatable, Sendable, Error, LocalizedError {
    /// `.externalProxyRoute` was forced but nothing answers on the loopback address.
    case externalRouteUnreachable
    /// The model needs the user's proxy VPN, and that VPN has no loopback rule.
    case proxyLoopbackMissing
    /// Another VPN is up without a loopback rule; starting ours would stop it.
    case foreignVPNWouldBeDisplaced
    /// The embedded tunnel could not be started (consent denied, signing, timeout).
    case embeddedTunnelFailed

    public var errorDescription: String? {
        switch self {
        case .externalRouteUnreachable:
            "代理 App 没有回环 10.7.0.1。请在 Shadowrocket / Karing 中为 10.7.0.1/32 配置本机回环规则，或改用自动模式。"
        case .proxyLoopbackMissing:
            "当前模型需要代理出海，但代理没有配置 10.7.0.1 回环。为避免断开代理，Kairos 不会启动内置 VPN。"
        case .foreignVPNWouldBeDisplaced:
            "检测到其它 VPN 正在运行且未配置回环。启动内置 VPN 会把它顶掉，已暂停。"
        case .embeddedTunnelFailed:
            "内置回环 VPN 未能启动。请允许 VPN 配置后重试。"
        }
    }
}

public struct LoopbackDecision: Equatable, Sendable {
    public enum Outcome: Equatable, Sendable {
        case ready(LoopbackRoute)
        case unavailable(LoopbackUnavailableReason)
    }
    public let outcome: Outcome
    /// Whether the developer-service port answered on the chosen route. An
    /// embedded tunnel can be up before the phone's services are prepared.
    public let serviceReachable: Bool
    /// True only when this decision started our tunnel (and so may stop it).
    public let startedEmbeddedTunnel: Bool

    public var route: LoopbackRoute? {
        if case let .ready(route) = outcome { return route }
        return nil
    }
}

// MARK: - Seams (all injectable for tests)

public protocol LoopbackProbing: Sendable {
    func isReachable(_ endpoint: LoopbackEndpoint, timeout: Duration) async -> Bool
}

public protocol ForeignVPNDetecting: Sendable {
    /// Whether a VPN other than Kairos' own embedded tunnel is currently up.
    func isOtherVPNActive() -> Bool
}

@MainActor public protocol EmbeddedTunnelControlling: AnyObject {
    var isLoopbackConnected: Bool { get }
    func startLoopback() async throws
    func stopLoopback()
}

// MARK: - Manager

@MainActor
public final class KairosLoopbackManager {
    public var mode: LoopbackTransportMode
    public var foreignVPNPolicy: ForeignVPNPolicy
    public let endpoint: LoopbackEndpoint
    public let probeTimeout: Duration
    /// Longer probe after starting our own tunnel (route installation is async).
    public let postStartProbeTimeout: Duration
    public private(set) var lastDecision: LoopbackDecision?

    private let probe: any LoopbackProbing
    private let vpnDetector: any ForeignVPNDetecting
    private let tunnel: any EmbeddedTunnelControlling
    private var ownsEmbeddedTunnel = false
    private var busy = false

    public init(tunnel: any EmbeddedTunnelControlling,
                mode: LoopbackTransportMode = .auto,
                foreignVPNPolicy: ForeignVPNPolicy = .yield,
                endpoint: LoopbackEndpoint = .developerServices,
                probe: any LoopbackProbing = TCPLoopbackProbe(),
                vpnDetector: any ForeignVPNDetecting = SystemVPNDetector(),
                probeTimeout: Duration = .milliseconds(300),
                postStartProbeTimeout: Duration = .seconds(2)) {
        self.tunnel = tunnel; self.mode = mode; self.foreignVPNPolicy = foreignVPNPolicy
        self.endpoint = endpoint; self.probe = probe; self.vpnDetector = vpnDetector
        self.probeTimeout = probeTimeout; self.postStartProbeTimeout = postStartProbeTimeout
    }

    /// Chooses and, if needed, brings up a loopback route for this model.
    /// Never stops or reconfigures a VPN that Kairos did not start.
    public func activate(for egress: ModelEgress) async throws -> LoopbackDecision {
        guard !busy else { throw TunnelError.operationInProgress }
        busy = true
        defer { busy = false }
        let decision = await decide(for: egress)
        lastDecision = decision
        return decision
    }

    /// Stops the embedded tunnel only if this manager started it.
    public func deactivate() {
        guard ownsEmbeddedTunnel else { return }
        ownsEmbeddedTunnel = false
        tunnel.stopLoopback()
        lastDecision = nil
    }

    private func decide(for egress: ModelEgress) async -> LoopbackDecision {
        // Our own tunnel from an earlier activation is already the route.
        if tunnel.isLoopbackConnected {
            let reachable = await probe.isReachable(endpoint, timeout: probeTimeout)
            return LoopbackDecision(outcome: .ready(.embeddedTunnel), serviceReachable: reachable,
                                    startedEmbeddedTunnel: false)
        }
        switch mode {
        case .embeddedTunnel:
            return await startEmbedded()
        case .externalProxyRoute:
            let reachable = await probe.isReachable(endpoint, timeout: probeTimeout)
            return reachable
                ? LoopbackDecision(outcome: .ready(.externalProxy), serviceReachable: true, startedEmbeddedTunnel: false)
                : unavailable(.externalRouteUnreachable)
        case .auto:
            if await probe.isReachable(endpoint, timeout: probeTimeout) {
                // Someone already reflects 10.7.0.1: never replace their VPN.
                return LoopbackDecision(outcome: .ready(.externalProxy), serviceReachable: true,
                                        startedEmbeddedTunnel: false)
            }
            guard egress == .domesticDirect else { return unavailable(.proxyLoopbackMissing) }
            if foreignVPNPolicy == .yield && vpnDetector.isOtherVPNActive() {
                return unavailable(.foreignVPNWouldBeDisplaced)
            }
            return await startEmbedded()
        }
    }

    private func startEmbedded() async -> LoopbackDecision {
        do {
            try await tunnel.startLoopback()
        } catch {
            return unavailable(.embeddedTunnelFailed)
        }
        ownsEmbeddedTunnel = true
        let reachable = await probe.isReachable(endpoint, timeout: postStartProbeTimeout)
        return LoopbackDecision(outcome: .ready(.embeddedTunnel), serviceReachable: reachable,
                                startedEmbeddedTunnel: true)
    }

    private func unavailable(_ reason: LoopbackUnavailableReason) -> LoopbackDecision {
        LoopbackDecision(outcome: .unavailable(reason), serviceReachable: false, startedEmbeddedTunnel: false)
    }
}

// MARK: - Default implementations

/// One TCP connect attempt with a hard deadline. `.waiting` (refused / no route)
/// counts as unreachable immediately instead of waiting for the deadline.
public struct TCPLoopbackProbe: LoopbackProbing {
    public init() {}

    public func isReachable(_ endpoint: LoopbackEndpoint, timeout: Duration) async -> Bool {
        guard let port = NWEndpoint.Port(rawValue: endpoint.port) else { return false }
        let parameters = NWParameters.tcp
        // Do not let a proxy-aware path or a cached connection answer for us.
        parameters.preferNoProxies = true
        let connection = NWConnection(host: NWEndpoint.Host(endpoint.host), port: port, using: parameters)
        let queue = DispatchQueue(label: "io.haipro.kairos.loopback-probe")
        let seconds = Double(timeout.components.seconds) + Double(timeout.components.attoseconds) / 1e18
        return await withCheckedContinuation { continuation in
            let once = ProbeOnce(connection: connection, continuation: continuation)
            connection.stateUpdateHandler = { state in
                switch state {
                case .ready: once.finish(true)
                case .waiting, .failed, .cancelled: once.finish(false)
                default: break
                }
            }
            connection.start(queue: queue)
            queue.asyncAfter(deadline: .now() + max(0, seconds)) { once.finish(false) }
        }
    }
}

/// Resumes the probe exactly once; every call happens on the probe's serial queue.
private final class ProbeOnce: @unchecked Sendable {
    private var connection: NWConnection?
    private var continuation: CheckedContinuation<Bool, Never>?
    init(connection: NWConnection, continuation: CheckedContinuation<Bool, Never>) {
        self.connection = connection; self.continuation = continuation
    }
    func finish(_ value: Bool) {
        guard let continuation else { return }
        self.continuation = nil
        connection?.stateUpdateHandler = nil
        connection?.cancel(); connection = nil
        continuation.resume(returning: value)
    }
}

/// Heuristic: the system proxy settings list one scoped entry per active
/// tunnel-like interface. Call it only while Kairos' own tunnel is down.
public struct SystemVPNDetector: ForeignVPNDetecting {
    public init() {}
    public func isOtherVPNActive() -> Bool {
        guard let settings = CFNetworkCopySystemProxySettings()?.takeRetainedValue() as? [String: Any],
              let scoped = settings["__SCOPED__"] as? [String: Any] else { return false }
        return Self.containsTunnelInterface(Array(scoped.keys))
    }
    static func containsTunnelInterface(_ names: [String]) -> Bool {
        names.contains { name in ["utun", "tun", "tap", "ppp", "ipsec"].contains { name.hasPrefix($0) } }
    }
}

#if os(iOS)
extension CellUseTunnelController: EmbeddedTunnelControlling {
    public var isLoopbackConnected: Bool { status == .connected }
    public func startLoopback() async throws {
        try await connect(configuration: .standard, displayName: "Kairos 本机回环")
    }
    public func stopLoopback() { disconnect() }
}
#endif
