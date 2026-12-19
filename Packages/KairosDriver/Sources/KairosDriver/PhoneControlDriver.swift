import Foundation

/// Which mechanism actually moves the phone. Upper layers (KairosLoop /
/// KairosBrain) must not care; they only see `PhoneControlDriver`.
public enum PhoneControlBackend: String, Codable, Sendable {
    /// Developer-service session over the 10.7.0.1 loopback (CellUse / DeviceHub runtime).
    case developerServices
    /// Hardware ESP32-S3 USB-HID dongle controlled over BLE GATT ("Kairos-HID") with zero Automation overlay.
    case bleHIDBridge
    /// Out-of-process bridge (e.g. a paired Mac running an automation host).
    case remoteBridge
    /// In-memory driver for tests, previews and replay.
    case simulated
}

public struct PhoneScreenSize: Equatable, Hashable, Codable, Sendable {
    public let width: Int
    public let height: Int
    public init(width: Int, height: Int) { self.width = width; self.height = height }
    public var isPortrait: Bool { height >= width }
}

/// One captured screen. PNG bytes go to the model, never into diagnostics.
public struct PhoneScreenCapture: Sendable {
    public let frame: PhoneFrame
    public let png: Data
    public init(frame: PhoneFrame, png: Data) { self.frame = frame; self.png = png }
}

/// The single seam between "decide what to do" and "do it on the phone".
///
/// Contract:
/// - `capture` returns the freshest frame with its *current* geometry; a rotated
///   phone simply yields a landscape frame (no disconnect).
/// - `send` delivers one transient input event; acceptance means the transport
///   took it, not that the app reacted.
/// - `currentScreenSize` changes the moment the backend learns about a rotation,
///   so in-flight commands for the old geometry can be fenced.
@MainActor public protocol PhoneControlDriver: AnyObject {
    var backend: PhoneControlBackend { get }
    var state: PhoneConnectionState { get }
    var inputReady: Bool { get }
    var currentScreenSize: PhoneScreenSize? { get }
    func connect(deviceID: String?) async throws
    func capture(runID: UUID) async throws -> PhoneScreenCapture
    func send(_ event: PhoneInputEvent) async throws
    func disconnect() async
}

public enum PhoneControlError: Error, Equatable, Sendable {
    case notReady
    case geometryChanged
}

extension PhoneControlDriver {
    /// Delivers one runner command. Delivery stops (and releases any touch) as
    /// soon as the session drops or the screen geometry differs from the one
    /// the decision was made on: a rotated screen would put the tap elsewhere.
    public func perform(_ command: PhoneActionRunner.InputCommand,
                        sleep: @escaping @MainActor (Double) async throws -> Void = { try await Task.sleep(for: .seconds($0)) })
        async throws {
        let decidedOn = PhoneScreenSize(width: command.imageWidth, height: command.imageHeight)
        guard state.isReady, inputReady else { throw PhoneControlError.notReady }
        guard currentScreenSize == decidedOn else { throw PhoneControlError.geometryChanged }
        try await PhoneInputDelivery.deliver(
            command.action,
            contextIsValid: { [weak self] in
                guard let self else { return false }
                return self.state.isReady && self.inputReady && self.currentScreenSize == decidedOn
            },
            send: { [weak self] event in
                guard let self else { throw PhoneControlError.notReady }
                try await self.send(event)
            },
            sleep: sleep)
    }
}
