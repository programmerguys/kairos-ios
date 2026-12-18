import KairosTunnel

/// Principal class of the packet-tunnel extension. All behaviour (a /32 route
/// that reflects 10.7.1.1 <-> 10.7.0.1, no DNS, no default route) lives in the
/// upstream-derived `CellUsePacketTunnelProvider`.
final class KairosPacketTunnelProvider: CellUsePacketTunnelProvider, @unchecked Sendable {}
