import Foundation
#if canImport(CoreBluetooth)
@preconcurrency import CoreBluetooth
#endif
#if canImport(UIKit)
import UIKit
#endif

// MARK: - Connection State & Errors

public enum BLEHIDConnectionState: Equatable, Sendable {
    case idle
    case bluetoothUnavailable(String)
    case scanning
    case connecting(peripheralName: String)
    case discoveringServices
    case ready(peripheralName: String, board: String?, firmwareVersion: String?)
    case reconnecting(reason: String)
    case failed(String)

    public var isReady: Bool {
        if case .ready = self { return true }
        return false
    }

    public var isBusy: Bool {
        switch self {
        case .scanning, .connecting, .discoveringServices, .reconnecting:
            return true
        default:
            return false
        }
    }

    public var summary: String {
        switch self {
        case .idle:
            return "Kairos-HID 未连接"
        case .bluetoothUnavailable(let reason):
            return "蓝牙不可用：\(reason)"
        case .scanning:
            return "正在扫描 Kairos-HID…"
        case .connecting(let name):
            return "正在连接 \(name)…"
        case .discoveringServices:
            return "正在发现 HID 控制通道…"
        case .ready(let name, let board, let fw):
            let extra = [board, fw.map { "v\($0)" }].compactMap { $0 }.joined(separator: " ")
            return extra.isEmpty ? "\(name) 已就绪" : "\(name) 已就绪（\(extra)）"
        case .reconnecting(let reason):
            return reason.isEmpty ? "正在重连 Kairos-HID…" : "正在重连：\(reason)"
        case .failed(let reason):
            return reason.isEmpty ? "Kairos-HID 连接失败" : "Kairos-HID 异常：\(reason)"
        }
    }
}

public enum BLEHIDDriverError: Error, LocalizedError, Equatable, Sendable {
    case bluetoothUnavailable(String)
    case notConnected
    case characteristicUnavailable
    case commandTimedOut(String)
    case firmwareReportedError(String)
    case clipboardWriteFailed(String)
    case screenCaptureUnavailable
    case invalidPayload(String)

    public var errorDescription: String? {
        switch self {
        case .bluetoothUnavailable(let reason):
            "蓝牙未就绪：\(reason)"
        case .notConnected:
            "ESP32-S3 硬件桥（Kairos-HID）尚未连接，请插入转接头并在抽屉点击扫描重连"
        case .characteristicUnavailable:
            "Kairos-HID 控制特征值未就绪，请重新插拔 ESP32-S3 后重试"
        case .commandTimedOut(let cmd):
            "ESP32-S3 硬件桥指令超时（\(cmd)），请检查连接状态"
        case .firmwareReportedError(let message):
            "ESP32-S3 固件返回错误：\(message)"
        case .clipboardWriteFailed(let reason):
            "写入系统剪贴板失败（无法粘贴中文）：\(reason)"
        case .screenCaptureUnavailable:
            "画面采集通道未连接：硬件桥仅负责触控与键盘，请同时连接「这台 iPhone」开发者服务获取画面"
        case .invalidPayload(let reason):
            "BLE-HID 数据编码/解码失败：\(reason)"
        }
    }
}

// MARK: - Transport & Clipboard Seams (Unit-Testable)

@MainActor
public protocol BLEHIDTransport: AnyObject {
    var onStateChange: (@MainActor (BLEHIDConnectionState) -> Void)? { get set }
    var onStatusData: (@MainActor (Data) -> Void)? { get set }
    var maxWriteChunkBytes: Int { get }
    func startScanningAndConnect()
    func disconnect()
    func writeCommandData(_ data: Data) async throws
}

public typealias BLEHIDClipboardWriter = @MainActor (String) throws -> Void

public enum BLEHIDDefaultClipboard {
    @MainActor
    public static func write(_ text: String) throws {
        #if canImport(UIKit)
        let pb = UIPasteboard.general
        let before = pb.changeCount
        pb.string = text
        let after = pb.changeCount
        if after == before && pb.string != text {
            throw BLEHIDDriverError.clipboardWriteFailed("iOS 后台限制了剪贴板写入，请确认 Kairos 处于活跃状态或启用前台粘贴")
        }
        #else
        _ = text
        #endif
    }
}

// MARK: - CoreBluetooth Live Transport

#if canImport(CoreBluetooth)
@MainActor
public final class CoreBluetoothHIDTransport: NSObject, BLEHIDTransport {
    public var onStateChange: (@MainActor (BLEHIDConnectionState) -> Void)?
    public var onStatusData: (@MainActor (Data) -> Void)?

    public var maxWriteChunkBytes: Int {
        guard let peripheral = connectedPeripheral else {
            return BLEHIDConstants.defaultWriteMTUChunkBytes
        }
        let writeType: CBCharacteristicWriteType =
            commandCharacteristic?.properties.contains(.writeWithoutResponse) == true
            ? .withoutResponse
            : .withResponse
        let negotiated = peripheral.maximumWriteValueLength(for: writeType)
        return max(20, min(negotiated, 240))
    }

    private let serviceUUID = CBUUID(string: BLEHIDConstants.serviceUUIDString)
    private let commandUUID = CBUUID(string: BLEHIDConstants.commandCharacteristicUUIDString)
    private let statusUUID = CBUUID(string: BLEHIDConstants.statusCharacteristicUUIDString)

    private var central: CBCentralManager?
    private var connectedPeripheral: CBPeripheral?
    private var commandCharacteristic: CBCharacteristic?
    private var statusCharacteristic: CBCharacteristic?
    private var wantConnected = false
    private var autoReconnectAttempt = 0
    private var reconnectTask: Task<Void, Never>?
    private var pendingWriteContinuation: CheckedContinuation<Void, Error>?
    private var rxBuffer = Data()
    private let restoreIdentifier: String?

    public init(restoreIdentifier: String? = "io.haipro.kairos.blehid.central") {
        self.restoreIdentifier = restoreIdentifier
        super.init()
    }

    public func startScanningAndConnect() {
        wantConnected = true
        reconnectTask?.cancel()
        reconnectTask = nil
        autoReconnectAttempt = 0

        if central == nil {
            var options: [String: Any] = [
                CBCentralManagerOptionShowPowerAlertKey: true
            ]
            #if os(iOS)
            if let restoreIdentifier {
                options[CBCentralManagerOptionRestoreIdentifierKey] = restoreIdentifier
            }
            #endif
            central = CBCentralManager(delegate: self, queue: .main, options: options)
        }
        guard let central else { return }
        handleCentralState(central)
    }

    public func disconnect() {
        wantConnected = false
        reconnectTask?.cancel()
        reconnectTask = nil
        autoReconnectAttempt = 0
        rxBuffer.removeAll()
        if let cont = pendingWriteContinuation {
            pendingWriteContinuation = nil
            cont.resume(throwing: BLEHIDDriverError.notConnected)
        }
        central?.stopScan()
        if let peripheral = connectedPeripheral {
            central?.cancelPeripheralConnection(peripheral)
        }
        connectedPeripheral = nil
        commandCharacteristic = nil
        statusCharacteristic = nil
        onStateChange?(.idle)
    }

    public func writeCommandData(_ data: Data) async throws {
        guard let peripheral = connectedPeripheral,
              peripheral.state == .connected,
              let characteristic = commandCharacteristic else {
            throw BLEHIDDriverError.characteristicUnavailable
        }

        let chunks = BLEHIDPacketCodec.chunkPayload(data, maxChunkBytes: maxWriteChunkBytes)
        let supportsNoResponse = characteristic.properties.contains(.writeWithoutResponse)

        for chunk in chunks {
            if supportsNoResponse {
                peripheral.writeValue(chunk, for: characteristic, type: .withoutResponse)
                if chunks.count > 1 {
                    try await Task.sleep(for: .milliseconds(10))
                }
            } else {
                try await withCheckedThrowingContinuation { (continuation: CheckedContinuation<Void, Error>) in
                    self.pendingWriteContinuation = continuation
                    peripheral.writeValue(chunk, for: characteristic, type: .withResponse)
                }
            }
        }
    }

    private func handleCentralState(_ central: CBCentralManager) {
        switch central.state {
        case .poweredOn:
            guard wantConnected else { return }
            if let existing = connectedPeripheral, existing.state == .connected,
               commandCharacteristic != nil, statusCharacteristic != nil {
                onStateChange?(.ready(
                    peripheralName: existing.name ?? BLEHIDConstants.deviceName,
                    board: nil,
                    firmwareVersion: nil
                ))
                return
            }
            // Check already-connected peripherals exposing our HID service first (fast reconnect).
            let alreadyConnected = central.retrieveConnectedPeripherals(withServices: [serviceUUID])
            if let peripheral = alreadyConnected.first {
                connect(to: peripheral)
                return
            }
            onStateChange?(.scanning)
            central.scanForPeripherals(
                withServices: [serviceUUID],
                options: [CBCentralManagerScanOptionAllowDuplicatesKey: false]
            )
        case .poweredOff:
            onStateChange?(.bluetoothUnavailable("系统蓝牙已关闭，请在控制中心开启蓝牙"))
        case .unauthorized:
            onStateChange?(.bluetoothUnavailable("未授权蓝牙权限，请在 设置 → Kairos 中开启蓝牙"))
        case .unsupported:
            onStateChange?(.bluetoothUnavailable("当前设备或模拟器不支持低功耗蓝牙"))
        case .resetting:
            onStateChange?(.reconnecting(reason: "系统蓝牙正在重置"))
        case .unknown:
            if wantConnected {
                onStateChange?(.scanning)
            }
        @unknown default:
            onStateChange?(.bluetoothUnavailable("未知蓝牙状态"))
        }
    }

    private func connect(to peripheral: CBPeripheral) {
        central?.stopScan()
        connectedPeripheral = peripheral
        peripheral.delegate = self
        commandCharacteristic = nil
        statusCharacteristic = nil
        rxBuffer.removeAll()
        onStateChange?(.connecting(peripheralName: peripheral.name ?? BLEHIDConstants.deviceName))
        central?.connect(peripheral, options: [
            CBConnectPeripheralOptionNotifyOnDisconnectionKey: true
        ])
    }

    private func scheduleReconnect(reason: String) {
        guard wantConnected else {
            onStateChange?(.idle)
            return
        }
        autoReconnectAttempt += 1
        let delayMs = min(3000, 400 * (1 << min(autoReconnectAttempt - 1, 3)))
        onStateChange?(.reconnecting(reason: reason))
        reconnectTask?.cancel()
        reconnectTask = Task { @MainActor [weak self] in
            try? await Task.sleep(for: .milliseconds(delayMs))
            guard !Task.isCancelled, let self, self.wantConnected, let central = self.central else { return }
            self.handleCentralState(central)
        }
    }
}

extension CoreBluetoothHIDTransport: CBCentralManagerDelegate {
    nonisolated public func centralManagerDidUpdateState(_ central: CBCentralManager) {
        MainActor.assumeIsolated {
            self.handleCentralState(central)
        }
    }

    nonisolated public func centralManager(
        _ central: CBCentralManager,
        willRestoreState dict: [String: Any]
    ) {
        nonisolated(unsafe) let restoredPeripheral = (dict[CBCentralManagerRestoredStatePeripheralsKey] as? [CBPeripheral])?.first
        MainActor.assumeIsolated {
            if let first = restoredPeripheral {
                self.wantConnected = true
                self.connectedPeripheral = first
                first.delegate = self
            }
        }
    }

    nonisolated public func centralManager(
        _ central: CBCentralManager,
        didDiscover peripheral: CBPeripheral,
        advertisementData: [String: Any],
        rssi RSSI: NSNumber
    ) {
        let localName = (advertisementData[CBAdvertisementDataLocalNameKey] as? String) ?? peripheral.name ?? ""
        let advertisedUUIDStrings = ((advertisementData[CBAdvertisementDataServiceUUIDsKey] as? [CBUUID]) ?? []).map(\.uuidString)
        MainActor.assumeIsolated {
            guard self.wantConnected else { return }
            let matchesService = advertisedUUIDStrings.contains { $0.caseInsensitiveCompare(BLEHIDConstants.serviceUUIDString) == .orderedSame }
            let matchesName = localName == BLEHIDConstants.deviceName || localName.hasPrefix(BLEHIDConstants.deviceName)
            guard matchesService || matchesName else { return }
            self.connect(to: peripheral)
        }
    }

    nonisolated public func centralManager(_ central: CBCentralManager, didConnect peripheral: CBPeripheral) {
        MainActor.assumeIsolated {
            self.autoReconnectAttempt = 0
            self.onStateChange?(.discoveringServices)
            peripheral.discoverServices([self.serviceUUID])
        }
    }

    nonisolated public func centralManager(
        _ central: CBCentralManager,
        didFailToConnect peripheral: CBPeripheral,
        error: Error?
    ) {
        MainActor.assumeIsolated {
            if self.connectedPeripheral?.identifier == peripheral.identifier {
                self.connectedPeripheral = nil
            }
            self.scheduleReconnect(reason: error?.localizedDescription ?? "连接失败")
        }
    }

    nonisolated public func centralManager(
        _ central: CBCentralManager,
        didDisconnectPeripheral peripheral: CBPeripheral,
        error: Error?
    ) {
        MainActor.assumeIsolated {
            if let cont = self.pendingWriteContinuation {
                self.pendingWriteContinuation = nil
                cont.resume(throwing: BLEHIDDriverError.notConnected)
            }
            if self.connectedPeripheral?.identifier == peripheral.identifier {
                self.connectedPeripheral = nil
                self.commandCharacteristic = nil
                self.statusCharacteristic = nil
            }
            self.rxBuffer.removeAll()
            self.scheduleReconnect(reason: error?.localizedDescription ?? "连接已断开")
        }
    }
}

extension CoreBluetoothHIDTransport: CBPeripheralDelegate {
    nonisolated public func peripheral(_ peripheral: CBPeripheral, didDiscoverServices error: Error?) {
        MainActor.assumeIsolated {
            if let error {
                self.scheduleReconnect(reason: "发现服务失败：\(error.localizedDescription)")
                return
            }
            guard let service = peripheral.services?.first(where: { $0.uuid == self.serviceUUID }) else {
                self.scheduleReconnect(reason: "未找到 Kairos-HID 服务")
                return
            }
            peripheral.discoverCharacteristics([self.commandUUID, self.statusUUID], for: service)
        }
    }

    nonisolated public func peripheral(
        _ peripheral: CBPeripheral,
        didDiscoverCharacteristicsFor service: CBService,
        error: Error?
    ) {
        MainActor.assumeIsolated {
            if let error {
                self.scheduleReconnect(reason: "发现特征值失败：\(error.localizedDescription)")
                return
            }
            for characteristic in service.characteristics ?? [] {
                if characteristic.uuid == self.commandUUID {
                    self.commandCharacteristic = characteristic
                } else if characteristic.uuid == self.statusUUID {
                    self.statusCharacteristic = characteristic
                    peripheral.setNotifyValue(true, for: characteristic)
                }
            }
            guard self.commandCharacteristic != nil, self.statusCharacteristic != nil else {
                self.scheduleReconnect(reason: "缺少 Command/Status 特征值")
                return
            }
            self.onStateChange?(.ready(
                peripheralName: peripheral.name ?? BLEHIDConstants.deviceName,
                board: nil,
                firmwareVersion: nil
            ))
        }
    }

    nonisolated public func peripheral(
        _ peripheral: CBPeripheral,
        didWriteValueFor characteristic: CBCharacteristic,
        error: Error?
    ) {
        MainActor.assumeIsolated {
            guard let cont = self.pendingWriteContinuation else { return }
            self.pendingWriteContinuation = nil
            if let error {
                cont.resume(throwing: error)
            } else {
                cont.resume()
            }
        }
    }

    nonisolated public func peripheral(
        _ peripheral: CBPeripheral,
        didUpdateValueFor characteristic: CBCharacteristic,
        error: Error?
    ) {
        MainActor.assumeIsolated {
            guard error == nil, characteristic.uuid == self.statusUUID, let chunk = characteristic.value, !chunk.isEmpty else {
                return
            }
            self.rxBuffer.append(chunk)
            while let newlineIndex = self.rxBuffer.firstIndex(of: 0x0A) {
                let lineData = self.rxBuffer.subdata(in: 0..<newlineIndex)
                self.rxBuffer.removeSubrange(0...newlineIndex)
                if !lineData.isEmpty {
                    self.onStatusData?(lineData)
                }
            }
            // Support single-packet JSON replies without trailing newline as well.
            if self.rxBuffer.first == UInt8(ascii: "{"), self.rxBuffer.last == UInt8(ascii: "}") {
                let packet = self.rxBuffer
                self.rxBuffer.removeAll()
                self.onStatusData?(packet)
            }
        }
    }
}
#endif

// MARK: - BLEHIDBridgeDriver (PhoneControlDriver)

/// Hardware USB-HID bridge driver communicating with `Kairos-HID` (ESP32-S3) over CoreBluetooth.
///
/// - Implements `PhoneControlDriver` so `DriverPhoneControl` / `AgentLoop` can seamlessly switch
///   between XCTest Runner and zero-black-screen ESP32-S3 hardware HID.
/// - Screen frames are supplied via `captureProvider` (e.g. DeviceHub `screencaptureservice`),
///   while every touch, drag, scroll, Home (`Cmd+H`), ASCII typing, and Chinese clipboard paste
///   (`Cmd+V`) executes on the physical ESP32-S3 USB-HID dongle.
@MainActor
public final class BLEHIDBridgeDriver: PhoneControlDriver {
    public let backend: PhoneControlBackend = .bleHIDBridge

    public private(set) var bridgeState: BLEHIDConnectionState = .idle {
        didSet {
            if oldValue != bridgeState {
                onBridgeStateChange?(bridgeState)
            }
        }
    }

    public var calibration: BLEHIDDualScreenCalibration {
        didSet {
            if oldValue != calibration {
                calibrationDirty = true
            }
        }
    }

    public var onBridgeStateChange: (@MainActor (BLEHIDConnectionState) -> Void)?
    public var onCommandCompleted: (@MainActor (BLEHIDStatusReply) -> Void)?

    /// Optional screenshot provider (typically `DeviceHubPhoneConnection.capture(runID:)`).
    public var captureProvider: (@MainActor (UUID) async throws -> PhoneScreenCapture)?
    /// Optional screen geometry provider (typically `DeviceHubPhoneConnection.currentScreenSize`).
    public var screenSizeProvider: (@MainActor () -> PhoneScreenSize?)?

    public var state: PhoneConnectionState {
        switch bridgeState {
        case .ready:
            return .ready
        case .scanning, .connecting, .discoveringServices, .reconnecting:
            return .connecting
        case .bluetoothUnavailable, .failed:
            return .needsAction(.inputUnavailable)
        case .idle:
            return .idle
        }
    }

    public var inputReady: Bool { bridgeState.isReady }

    public var currentScreenSize: PhoneScreenSize? {
        screenSizeProvider?()
    }

    public private(set) var lastReply: BLEHIDStatusReply?
    public private(set) var activeDisplayMode: BLEHIDDisplayMode = .foldedOuter

    private let transport: any BLEHIDTransport
    private let clipboardWriter: BLEHIDClipboardWriter
    private let commandTimeout: Duration
    private let pasteSettleDelay: Duration

    private var nextCommandID: UInt32 = 1
    private var pendingReplies: [UInt32: CheckedContinuation<BLEHIDStatusReply, Error>] = [:]
    private var commandQueueTail: Task<Void, Never>?
    private var handshakeTask: Task<Void, Never>?
    private var lastSyncedScreenSize: PhoneScreenSize?
    private var calibrationDirty = true
    private var movesSinceRehome = 0
    private var activeTouchStart: (x: Double, y: Double, beganAt: Date)?

    public init(
        transport: (any BLEHIDTransport)? = nil,
        calibration: BLEHIDDualScreenCalibration = .default,
        clipboardWriter: @escaping BLEHIDClipboardWriter = BLEHIDDefaultClipboard.write,
        commandTimeout: Duration = .seconds(8),
        pasteSettleDelay: Duration = .milliseconds(80)
    ) {
        if let transport {
            self.transport = transport
        } else {
            #if canImport(CoreBluetooth)
            self.transport = CoreBluetoothHIDTransport()
            #else
            fatalError("BLEHIDBridgeDriver requires an explicit BLEHIDTransport on platforms without CoreBluetooth")
            #endif
        }
        self.calibration = calibration
        self.clipboardWriter = clipboardWriter
        self.commandTimeout = commandTimeout
        self.pasteSettleDelay = pasteSettleDelay

        self.transport.onStateChange = { [weak self] newState in
            self?.handleTransportStateChange(newState)
        }
        self.transport.onStatusData = { [weak self] data in
            self?.handleStatusData(data)
        }
    }

    // MARK: - Connection Management

    public func scanAndConnect() {
        calibrationDirty = true
        lastSyncedScreenSize = nil
        movesSinceRehome = 0
        transport.startScanningAndConnect()
    }

    /// Waits for any in-flight post-connect `ping` + `setCalibration` handshake to settle.
    public func waitForHandshake() async {
        await handshakeTask?.value
    }

    public func connect(deviceID: String?) async throws {
        _ = deviceID
        scanAndConnect()
    }

    public func disconnect() async {
        handshakeTask?.cancel()
        handshakeTask = nil
        failAllPending(with: BLEHIDDriverError.notConnected)
        transport.disconnect()
        calibrationDirty = true
        lastSyncedScreenSize = nil
        movesSinceRehome = 0
        bridgeState = .idle
    }

    public func capture(runID: UUID) async throws -> PhoneScreenCapture {
        guard let captureProvider else {
            throw BLEHIDDriverError.screenCaptureUnavailable
        }
        let capture = try await captureProvider(runID)
        let capturedSize = PhoneScreenSize(width: capture.frame.width, height: capture.frame.height)
        activeDisplayMode = BLEHIDDualScreenCalibration.displayMode(for: capturedSize)
        return capture
    }

    /// Implements low-level `PhoneControlDriver.send(_:)` for compatibility with `PhoneInputDelivery`.
    public func send(_ event: PhoneInputEvent) async throws {
        switch event {
        case let .tap(x, y):
            _ = try await tap(nx: x, ny: y)
        case let .character(ch):
            _ = try await typeText(String(ch))
        case let .touch(x, y, phase):
            switch phase {
            case .began:
                activeTouchStart = (x, y, Date())
            case .moved:
                break
            case .ended:
                if let start = activeTouchStart {
                    activeTouchStart = nil
                    let elapsed = max(0.2, Date().timeIntervalSince(start.beganAt))
                    if abs(x - start.x) < 0.005 && abs(y - start.y) < 0.005 {
                        _ = try await longPress(nx: x, ny: y, duration: elapsed)
                    } else {
                        _ = try await drag(fromX: start.x, fromY: start.y, toX: x, toY: y, duration: elapsed)
                    }
                }
            }
        case .releaseAll:
            activeTouchStart = nil
        }
    }

    // MARK: - High-Level ESP32-S3 Hardware HID Operations

    @discardableResult
    public func ping() async throws -> BLEHIDStatusReply {
        let reply = try await enqueueCommand(.ping)
        if case .ready(let name, _, _) = bridgeState {
            bridgeState = .ready(
                peripheralName: name,
                board: reply.board,
                firmwareVersion: reply.fw
            )
        }
        return reply
    }

    @discardableResult
    public func home() async throws -> BLEHIDStatusReply {
        try await enqueueCommand(.home)
    }

    @discardableResult
    public func rehome() async throws -> BLEHIDStatusReply {
        let reply = try await enqueueCommand(.rehome)
        movesSinceRehome = 0
        return reply
    }

    @discardableResult
    public func tap(nx: Double, ny: Double) async throws -> BLEHIDStatusReply {
        try await syncCalibrationIfNeeded(forPointerMove: true)
        let reply = try await enqueueCommand(.tap(x: nx, y: ny))
        movesSinceRehome += 1
        return reply
    }

    @discardableResult
    public func doubleTap(nx: Double, ny: Double) async throws -> BLEHIDStatusReply {
        try await syncCalibrationIfNeeded(forPointerMove: true)
        let reply = try await enqueueCommand(.doubleTap(x: nx, y: ny))
        movesSinceRehome += 1
        return reply
    }

    @discardableResult
    public func longPress(nx: Double, ny: Double, duration: Double = 0.8) async throws -> BLEHIDStatusReply {
        try await syncCalibrationIfNeeded(forPointerMove: true)
        let ms = Int((min(5.0, max(0.15, duration)) * 1000.0).rounded())
        let reply = try await enqueueCommand(.longPress(x: nx, y: ny, durationMs: ms))
        movesSinceRehome += 1
        return reply
    }

    @discardableResult
    public func drag(
        fromX: Double,
        fromY: Double,
        toX: Double,
        toY: Double,
        duration: Double = 0.35
    ) async throws -> BLEHIDStatusReply {
        try await syncCalibrationIfNeeded(forPointerMove: true)
        let ms = Int((min(4.0, max(0.12, duration)) * 1000.0).rounded())
        let reply = try await enqueueCommand(.drag(x1: fromX, y1: fromY, x2: toX, y2: toY, durationMs: ms))
        movesSinceRehome += 2
        return reply
    }

    @discardableResult
    public func scroll(nx: Double, ny: Double, dx: Int, dy: Int) async throws -> BLEHIDStatusReply {
        try await syncCalibrationIfNeeded(forPointerMove: true)
        let reply = try await enqueueCommand(.scroll(x: nx, y: ny, dx: dx, dy: dy))
        movesSinceRehome += 1
        return reply
    }

    /// Pure ASCII travels via native USB-HID keystrokes (`typeAscii`); any Chinese/Unicode/Emoji
    /// writes the clipboard and executes hardware `Cmd+V` (`paste`).
    @discardableResult
    public func typeText(_ text: String) async throws -> BLEHIDStatusReply {
        guard !text.isEmpty else {
            return BLEHIDStatusReply(id: 0, ok: true, cmd: "typeAscii")
        }
        await handshakeTask?.value
        let plan = BLEHIDTextInputPlanner.plan(text)
        var finalReply = BLEHIDStatusReply(id: 0, ok: true, cmd: "typeAscii")
        for segment in plan {
            switch segment {
            case .ascii(let chunk):
                finalReply = try await enqueueCommand(.typeAscii(text: chunk))
            case .newline:
                finalReply = try await enqueueCommand(.key(name: "return", mods: []))
            case .clipboardPaste(let unicodeText):
                try clipboardWriter(unicodeText)
                if pasteSettleDelay > .zero {
                    try await Task.sleep(for: pasteSettleDelay)
                }
                finalReply = try await enqueueCommand(.paste)
            }
        }
        return finalReply
    }

    @discardableResult
    public func pressKey(_ name: String, mods: [BLEHIDKeyModifier] = []) async throws -> BLEHIDStatusReply {
        try await enqueueCommand(.key(name: name, mods: mods))
    }

    @discardableResult
    public func pushCalibration(forceRehome: Bool = false) async throws -> BLEHIDStatusReply {
        let size = currentScreenSize
        activeDisplayMode = BLEHIDDualScreenCalibration.displayMode(for: size)
        let cmd = calibration.calibrationCommand(for: size, forceRehome: forceRehome)
        let reply = try await enqueueCommand(cmd)
        lastSyncedScreenSize = size
        calibrationDirty = false
        if forceRehome {
            movesSinceRehome = 0
        }
        return reply
    }

    // MARK: - Calibration & Anti-Drift Synchronization

    private func syncCalibrationIfNeeded(forPointerMove: Bool) async throws {
        guard forPointerMove else { return }
        let liveSize = currentScreenSize
        let sizeChanged = liveSize != nil && liveSize != lastSyncedScreenSize
        if calibrationDirty || sizeChanged {
            _ = try await pushCalibration(forceRehome: sizeChanged || movesSinceRehome == 0)
            if sizeChanged {
                movesSinceRehome = 0
            }
        } else if BLEHIDStepPlanner.shouldAutoRehome(
            previousSize: lastSyncedScreenSize,
            currentSize: liveSize,
            movesSinceRehome: movesSinceRehome
        ) {
            _ = try await rehome()
        }
    }

    // MARK: - Serialized Command Execution

    private func enqueueCommand(_ command: BLEHIDCommand) async throws -> BLEHIDStatusReply {
        let previous = commandQueueTail
        let task = Task<BLEHIDStatusReply, Error> { @MainActor in
            if let previous {
                await previous.value
            }
            return try await self.executeCommandNow(command)
        }
        commandQueueTail = Task { @MainActor in
            _ = try? await task.value
        }
        return try await task.value
    }

    private func executeCommandNow(_ command: BLEHIDCommand) async throws -> BLEHIDStatusReply {
        guard bridgeState.isReady else {
            if case .bluetoothUnavailable(let reason) = bridgeState {
                throw BLEHIDDriverError.bluetoothUnavailable(reason)
            }
            throw BLEHIDDriverError.notConnected
        }

        let cmdID = nextCommandID
        nextCommandID &+= 1
        if nextCommandID == 0 { nextCommandID = 1 }

        let payload: Data
        do {
            payload = try BLEHIDPacketCodec.encode(id: cmdID, command: command)
        } catch {
            throw BLEHIDDriverError.invalidPayload(error.localizedDescription)
        }

        let timeout = commandTimeout
        let reply: BLEHIDStatusReply = try await withCheckedThrowingContinuation { continuation in
            self.pendingReplies[cmdID] = continuation

            let timeoutTask = Task { @MainActor [weak self] in
                try? await Task.sleep(for: timeout)
                guard !Task.isCancelled, let self else { return }
                if let pending = self.pendingReplies.removeValue(forKey: cmdID) {
                    pending.resume(throwing: BLEHIDDriverError.commandTimedOut(command.wireName))
                }
            }

            Task { @MainActor [weak self] in
                guard let self else {
                    timeoutTask.cancel()
                    return
                }
                do {
                    try await self.transport.writeCommandData(payload)
                } catch {
                    timeoutTask.cancel()
                    if let pending = self.pendingReplies.removeValue(forKey: cmdID) {
                        pending.resume(throwing: error)
                    }
                }
            }
        }

        lastReply = reply
        onCommandCompleted?(reply)

        guard reply.ok else {
            throw BLEHIDDriverError.firmwareReportedError(reply.error ?? "unknown_error")
        }
        return reply
    }

    // MARK: - Transport Callbacks

    private func handleTransportStateChange(_ newState: BLEHIDConnectionState) {
        let becameReady = !bridgeState.isReady && newState.isReady
        let droppedReady = bridgeState.isReady && !newState.isReady
        bridgeState = newState

        if droppedReady {
            handshakeTask?.cancel()
            handshakeTask = nil
            failAllPending(with: BLEHIDDriverError.notConnected)
            calibrationDirty = true
            movesSinceRehome = 0
        }

        if becameReady {
            calibrationDirty = true
            movesSinceRehome = 0
            // Automatically probe board/firmware metadata and push active dual-screen calibration.
            handshakeTask?.cancel()
            handshakeTask = Task { @MainActor [weak self] in
                guard let self, self.bridgeState.isReady else { return }
                _ = try? await self.ping()
                _ = try? await self.pushCalibration(forceRehome: true)
            }
        }
    }

    private func handleStatusData(_ data: Data) {
        guard let reply = try? BLEHIDPacketCodec.decodeStatus(from: data) else { return }
        if reply.id != 0, let continuation = pendingReplies.removeValue(forKey: reply.id) {
            continuation.resume(returning: reply)
        } else if reply.cmd == "ready", case .ready(let name, _, _) = bridgeState {
            bridgeState = .ready(
                peripheralName: name,
                board: reply.board,
                firmwareVersion: reply.fw
            )
        }
    }

    private func failAllPending(with error: Error) {
        let all = pendingReplies
        pendingReplies.removeAll()
        for (_, cont) in all {
            cont.resume(throwing: error)
        }
    }
}
