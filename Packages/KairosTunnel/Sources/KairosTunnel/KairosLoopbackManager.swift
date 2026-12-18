#if canImport(Darwin)
import Darwin
#endif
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
            "未检测到 10.7.0.1 回环路由。请打开 Shadowrocket → 设置 → 其他 → 开启 Include Route 10.7.0.1/32 并重连小火箭后重试。"
        case .proxyLoopbackMissing:
            "当前模型需要代理出海，但尚未配置 10.7.0.1 回环。为避免断开小火箭，Kairos 不会启动内置 VPN。请在 Shadowrocket → 设置 → 其他 → 开启 Include Route 10.7.0.1/32 并重连小火箭。"
        case .foreignVPNWouldBeDisplaced:
            "检测到外部 VPN（如小火箭）正在运行且未配置 10.7.0.1 回环。为避免顶掉小火箭，Kairos 不会启动内置 VPN。请在 Shadowrocket → 设置 → 其他 → 开启 Include Route 10.7.0.1/32 并重连小火箭。"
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
    /// Exact underlying error detail (stage, NSError domain & code, description) when unavailable.
    public let lastErrorDetail: String?

    public init(outcome: Outcome,
                serviceReachable: Bool,
                startedEmbeddedTunnel: Bool,
                lastErrorDetail: String? = nil) {
        self.outcome = outcome
        self.serviceReachable = serviceReachable
        self.startedEmbeddedTunnel = startedEmbeddedTunnel
        self.lastErrorDetail = lastErrorDetail
    }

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
    public private(set) var lastEmbeddedTunnelError: String?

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

    /// Prepares the loopback route for DeviceHub discovery, 6-digit pairing, and session connect.
    /// Unlike `activate(for:)`, pairing may run before developer services are listening on port 49152,
    /// so an existing kernel `utun` route to 10.7.0.1 (`hasTunnelRoute`) is already sufficient to reuse
    /// the external proxy without ever starting Kairos' embedded VPN.
    public func prepareForDeviceLink(
        hasTunnelRoute: @escaping @Sendable () -> Bool = { false }
    ) async throws -> LoopbackDecision {
        guard !busy else { throw TunnelError.operationInProgress }
        busy = true
        defer { busy = false }
        let decision = await decideForDeviceLink(hasTunnelRoute: hasTunnelRoute)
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

    private func decideForDeviceLink(
        hasTunnelRoute: @Sendable () -> Bool
    ) async -> LoopbackDecision {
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
            if hasTunnelRoute() {
                let reachable = await probe.isReachable(endpoint, timeout: probeTimeout)
                return LoopbackDecision(outcome: .ready(.externalProxy), serviceReachable: reachable,
                                        startedEmbeddedTunnel: false)
            }
            if await probe.isReachable(endpoint, timeout: probeTimeout) {
                return LoopbackDecision(outcome: .ready(.externalProxy), serviceReachable: true,
                                        startedEmbeddedTunnel: false)
            }
            return unavailable(.externalRouteUnreachable)
        case .auto:
            if hasTunnelRoute() {
                let reachable = await probe.isReachable(endpoint, timeout: probeTimeout)
                return LoopbackDecision(outcome: .ready(.externalProxy), serviceReachable: reachable,
                                        startedEmbeddedTunnel: false)
            }
            if await probe.isReachable(endpoint, timeout: probeTimeout) {
                return LoopbackDecision(outcome: .ready(.externalProxy), serviceReachable: true,
                                        startedEmbeddedTunnel: false)
            }
            if foreignVPNPolicy == .yield && vpnDetector.isOtherVPNActive() {
                return unavailable(.foreignVPNWouldBeDisplaced)
            }
            return await startEmbedded()
        }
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
        lastEmbeddedTunnelError = nil
        do {
            try await tunnel.startLoopback()
        } catch {
            let detail = Self.formatError(error)
            lastEmbeddedTunnelError = detail
            return unavailable(.embeddedTunnelFailed, detail: detail)
        }
        ownsEmbeddedTunnel = true
        let reachable = await probe.isReachable(endpoint, timeout: postStartProbeTimeout)
        return LoopbackDecision(outcome: .ready(.embeddedTunnel), serviceReachable: reachable,
                                startedEmbeddedTunnel: true)
    }

    private func unavailable(_ reason: LoopbackUnavailableReason, detail: String? = nil) -> LoopbackDecision {
        LoopbackDecision(outcome: .unavailable(reason), serviceReachable: false,
                         startedEmbeddedTunnel: false, lastErrorDetail: detail)
    }

    private static func formatError(_ error: Error) -> String {
        if let tunnelError = error as? TunnelError, let desc = tunnelError.errorDescription {
            return desc
        }
        let ns = error as NSError
        return "\(ns.domain) (\(ns.code)): \(ns.localizedDescription)"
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
/// tunnel-like interface; as a fallback on iOS, an active IPv4 `utun` interface
/// also indicates a running TUN-mode VPN (e.g. Shadowrocket / WireGuard).
/// Call it only while Kairos' own tunnel is down.
public struct SystemVPNDetector: ForeignVPNDetecting {
    public init() {}
    public func isOtherVPNActive() -> Bool {
        if let settings = CFNetworkCopySystemProxySettings()?.takeRetainedValue() as? [String: Any],
           let scoped = settings["__SCOPED__"] as? [String: Any],
           Self.containsTunnelInterface(Array(scoped.keys)) {
            return true
        }
        #if os(iOS)
        return Self.hasActiveIPv4TunnelInterface()
        #else
        return false
        #endif
    }
    static func containsTunnelInterface(_ names: [String]) -> Bool {
        names.contains { name in ["utun", "tun", "tap", "ppp", "ipsec"].contains { name.hasPrefix($0) } }
    }
    #if os(iOS)
    private static func hasActiveIPv4TunnelInterface() -> Bool {
        var interfaces: UnsafeMutablePointer<ifaddrs>?
        guard getifaddrs(&interfaces) == 0 else { return false }
        defer { freeifaddrs(interfaces) }
        var cursor = interfaces
        let requiredFlags = UInt32(IFF_UP | IFF_RUNNING)
        while let item = cursor {
            defer { cursor = item.pointee.ifa_next }
            let flags = item.pointee.ifa_flags
            guard (flags & requiredFlags) == requiredFlags,
                  let addr = item.pointee.ifa_addr,
                  Int32(addr.pointee.sa_family) == AF_INET else { continue }
            let name = String(cString: item.pointee.ifa_name)
            if name.hasPrefix("utun") || name.hasPrefix("tun") || name.hasPrefix("ipsec") {
                return true
            }
        }
        return false
    }
    #endif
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
