// Derived from cell-use / skydive-ios (Runtime/Sources/CellUseRuntime/CellUseConnection.swift and
// CellUseRuntime.swift @ ce85dbd4), Apache-2.0.
// Copyright 2026 Raynan Wuyep and cell-use contributors. See Licenses/cell-use-NOTICE.txt.
// Modified for Kairos (2026-12-18):
// - The connection is also Kairos' `PhoneControlDriver`: AgentLoop (through DriverPhoneControl)
//   pulls the freshest DeviceHub frame as PNG and pushes HID events, instead of upstream's
//   CellUseRuntime / PhoneActionRunner owning the decision loop.
// - No portrait lock: a landscape frame is a valid observation, and the screen size follows the
//   newest frame so in-flight input for the old geometry is fenced by the caller.
// - The embedded tunnel can be skipped when the user routes 10.7.0.1 through an external proxy.
// - Adds a Home button (`DeviceCommand.buttonTap(.home)`) for the brains' `home` action.

import DeviceHubClient
import DeviceHubCore
import DeviceHubDiagnostics
import DeviceHubLive
import DeviceHubMedia
import DeviceHubPersistence
import DeviceHubTransport
import Foundation
import ImageIO
import KairosBrain
import KairosDriver
import KairosTunnel
import os
import UIKit
import UniformTypeIdentifiers

/// Hardware buttons, special keys, and XCTest Runner direct input actions.
@MainActor protocol PhoneHardwareButtons: AnyObject {
    func pressHome() async throws
    func pressReturn() async throws
    func pressKey(_ key: SpecialKey) async throws
}

/// High-level normalized touch, gesture, and native Unicode/Chinese input routed to `KairosRunner` (`dvt/xctest`).
@MainActor protocol PhoneXCTestActions: PhoneHardwareButtons {
    var runnerState: XCTestRunnerState { get }
    func tap(nx: Double, ny: Double) async throws
    func doubleTap(nx: Double, ny: Double) async throws
    func longPress(nx: Double, ny: Double, duration: Double) async throws
    func drag(fromX: Double, fromY: Double, toX: Double, toY: Double, duration: Double) async throws
    func typeText(_ text: String) async throws
}

@_silgen_name("dh_set_diagnostic_callback")
private func dh_set_diagnostic_callback(_ callback: (@convention(c) (UInt8, UnsafePointer<CChar>?) -> Void)?)

@_silgen_name("dh_start_xctest_runner")
private func dh_start_xctest_runner(_ runnerBundleID: UnsafePointer<CChar>, _ testBundleName: UnsafePointer<CChar>, _ port: UInt16) -> Int32

@_silgen_name("dh_stop_xctest_runner")
private func dh_stop_xctest_runner() -> Int32

@_silgen_name("dh_pointer_move")
private func dh_pointer_move(_ x: UInt16, _ y: UInt16) -> Int32

@_silgen_name("dh_pointer_highlight")
private func dh_pointer_highlight(_ x: UInt16, _ y: UInt16, _ w: UInt16, _ h: UInt16) -> Int32

private enum DeviceHubFFIDiagnosticsBridge {
    private struct RunnerDiagnosticsState {
        var sawNotInstalled = false
        var failureSummary: String?
        var failureDetail: String?
        var lastStage: String?
        var lastStageDetail: String?
    }

    private static let runnerStateLock = OSAllocatedUnfairLock(initialState: RunnerDiagnosticsState())

    static var sawRunnerNotInstalled: Bool {
        runnerStateLock.withLock { $0.sawNotInstalled }
    }

    static var lastRunnerFailureSummary: String? {
        runnerStateLock.withLock { $0.failureSummary }
    }

    static var lastRunnerStage: String? {
        runnerStateLock.withLock { $0.lastStage }
    }

    static var lastRunnerFailureDetail: String? {
        runnerStateLock.withLock { state in
            if let detail = state.failureDetail, !detail.isEmpty {
                if let stage = state.lastStage, !stage.isEmpty, !detail.contains("stage=") {
                    return "stage=\(stage) | \(detail)"
                }
                return detail
            }
            if let stage = state.lastStage, !stage.isEmpty {
                if let stageDetail = state.lastStageDetail, !stageDetail.isEmpty, stageDetail != stage {
                    return "stage=\(stage) | \(stageDetail)"
                }
                return "stage=\(stage)"
            }
            return nil
        }
    }

    static func resetRunnerDiagnostics() {
        runnerStateLock.withLock {
            $0.sawNotInstalled = false
            $0.failureSummary = nil
            $0.failureDetail = nil
            $0.lastStage = nil
            $0.lastStageDetail = nil
        }
    }

    private static func extractRunnerStage(_ message: String) -> (stage: String, detail: String)? {
        if let range = message.range(of: "xctest_runner.stage ") {
            let tail = message[range.upperBound...].trimmingCharacters(in: .whitespacesAndNewlines)
            if !tail.isEmpty {
                let name = tail.split(whereSeparator: \.isWhitespace).first.map(String.init) ?? tail
                return (name, tail)
            }
        }
        if message.hasPrefix("xctest_runner=starting") {
            return ("starting", message)
        }
        if message.hasPrefix("xctest_runner=launching") {
            return ("launching", message)
        }
        if message.hasPrefix("xctest_runner=capabilities_ready") {
            return ("capabilities_ready", message)
        }
        if message.hasPrefix("xctest_runner=plan_started") {
            return ("plan_started", message)
        }
        if message.hasPrefix("xctest_runner=case_started") {
            return ("case_started", message)
        }
        return nil
    }

    private static func classifyRunnerFailure(_ message: String) -> (summary: String, detail: String)? {
        if message.contains("xctest_runner=bootstrap_failed") {
            let raw = message.replacingOccurrences(of: "xctest_runner=bootstrap_failed desc=", with: "")
            if raw.contains("code 103") || raw.localizedCaseInsensitiveContains("untrusted") {
                return ("开发者证书未受信任（请到 设置 → 通用 → VPN 与设备管理 信任）", raw)
            }
            return ("Runner 引导失败（\(raw.prefix(90))）", raw)
        }
        if message.contains("xctest_runner=ui_init_failed") {
            let raw = message.replacingOccurrences(of: "xctest_runner=ui_init_failed desc=", with: "")
            return ("UI Testing 初始化失败（\(raw.prefix(90))）", raw)
        }
        if message.contains("xctest_runner=failed reason=") {
            let raw = message.replacingOccurrences(of: "xctest_runner=failed reason=", with: "")
            return (summarizeRustError(raw), raw)
        }
        if message.contains("xctest_runner=exited_error err=") {
            let raw = message.replacingOccurrences(of: "xctest_runner=exited_error err=", with: "")
            return (summarizeRustError(raw), raw)
        }
        if message.contains("xctest_runner=exited_ok") {
            return ("Runner 测试计划意外提前退出", message)
        }
        return nil
    }

    private static func summarizeRustError(_ raw: String) -> String {
        if raw.contains("ServiceNotFound") {
            return "未找到机内 testmanagerd / dtservicehub 开发者服务（请确认 DDI 已挂载）"
        }
        if raw.contains("TestRunnerTimeout") {
            return "Runner 进程未回连 testmanagerd（驱动通道超时）"
        }
        if raw.contains("TestRunnerDisconnected") {
            return "Runner 进程连接已断开"
        }
        if raw.contains("requireContainerAccess") {
            return "AppService listapps 协议字段不兼容"
        }
        if raw.contains("code 103") || raw.localizedCaseInsensitiveContains("untrusted") {
            return "开发者证书未受信任"
        }
        let compact = raw.replacingOccurrences(of: "\n", with: " ").trimmingCharacters(in: .whitespacesAndNewlines)
        return String(compact.prefix(96))
    }

    private static let installed: Bool = {
        dh_set_diagnostic_callback { level, cMessage in
            guard let cMessage else { return }
            let message = String(cString: cMessage)
            if let stageInfo = extractRunnerStage(message) {
                runnerStateLock.withLock {
                    $0.lastStage = stageInfo.stage
                    $0.lastStageDetail = stageInfo.detail
                }
            }
            if message.contains("xctest_runner=not_installed") {
                runnerStateLock.withLock {
                    $0.sawNotInstalled = true
                    $0.failureDetail = message
                }
            } else if let classified = classifyRunnerFailure(message) {
                runnerStateLock.withLock {
                    if $0.failureSummary == nil {
                        let stageSuffix = $0.lastStage.map { " [stage=\($0)]" } ?? ""
                        $0.failureSummary = classified.summary + stageSuffix
                        $0.failureDetail = classified.detail
                    }
                }
            }
            switch level {
            case 0:
                KairosLog.debug(.device, source: "DeviceHubFFI", message)
            case 2:
                KairosLog.warn(.device, source: "DeviceHubFFI", message)
            case 3:
                KairosLog.error(.device, source: "DeviceHubFFI", message)
            default:
                KairosLog.info(.device, source: "DeviceHubFFI", message)
            }
        }
        return true
    }()

    static func installIfNeeded() {
        _ = installed
    }
}

/// Kairos' real on-device driver: DeviceHub over the 10.7.0.1 developer-service route.
///
/// ```
/// pair()     ─▶ PairingRequest ─▶ Settings ▸ Developer Mode ▸ 6-digit code ─▶ Keychain vault
/// connect()  ─▶ tunnel ─▶ availability ─▶ DeviceSession(frames, events) ─▶ state .ready
/// capture()  ─▶ newest RemoteDisplayFrame ─▶ PNG
/// send()     ─▶ DeviceCommand (tap / touch / key / release) in the frame's pixel space
/// ```
@MainActor
final class DeviceHubPhoneConnection: PhoneControlDriver, PhoneXCTestActions {
    struct Configuration: Sendable {
        var appName = "Kairos"
        var providerBundleIdentifier = "io.haipro.kairos.tunnel"
        /// Keep stable between releases: it names the Keychain vault holding the pairing record.
        var pairingService = "io.haipro.kairos.devicehub.pairing"
        var tunnel: TunnelConfiguration = .standard
        var runnerBundleIdentifier = "io.haipro.kairos.runner.xctrunner"
        var runnerTestBundleName = "KairosRunner"
        var runnerPort: UInt16 = XCTestRunnerClient.defaultPort
    }

    enum Failure: Error, LocalizedError {
        case noFrame, encodingFailed, noSession
        var errorDescription: String? {
            switch self {
            case .noFrame: "还没有收到这台 iPhone 的最新画面"
            case .encodingFailed: "截图编码失败"
            case .noSession: "设备会话未连接"
            }
        }
    }

    let backend: PhoneControlBackend = .developerServices
    private let configuration: Configuration
    private let driver: NativeConnectionDriver
    private let setup: PhoneConnectionSetup
    private let runnerClient: XCTestRunnerClient
    private var runnerBootstrapTask: Task<XCTestRunnerHealth, Error>?
    private var lastRunnerHealth: XCTestRunnerHealth?
    private var lastRunnerVerifiedAt: Date?
    private var externalStateHandler: ((PhoneConnectionState) -> Void)?
    private var lastHIDDispatchedAt: Date?

    private(set) var runnerState: XCTestRunnerState = .idle {
        didSet {
            if oldValue != runnerState {
                KairosLog.info(.device, source: "XCTestRunner", "State -> \(runnerState.summary)")
                onRunnerStateChange?(runnerState)
            }
        }
    }
    var onRunnerStateChange: ((XCTestRunnerState) -> Void)?

    var state: PhoneConnectionState { setup.state }
    var inputReady: Bool { driver.inputReady || runnerState.isReady }
    var currentScreenSize: PhoneScreenSize? {
        driver.latestFrame.map { PhoneScreenSize(width: $0.image.width, height: $0.image.height) }
    }
    /// Newest live frame and its arrival time (fed straight to the Skydive video track).
    var latestImage: (image: CGImage, receivedAt: Date)? {
        driver.latestFrame.map { ($0.image, $0.metadata.receivedAt) }
    }
    var onStateChange: ((PhoneConnectionState) -> Void)? {
        get { externalStateHandler }
        set { externalStateHandler = newValue }
    }
    var onStatusDetail: ((String) -> Void)? {
        get { driver.onStatusDetail }
        set { driver.onStatusDetail = newValue }
    }
    /// Fired after any synthetic HID command (touch, key, hardware button) is dispatched to DeviceHub.
    var onHIDCommandSent: (@MainActor () -> Void)?
    var lastErrorDetail: String? { driver.lastErrorDetail }
    var lastRunnerErrorDetail: String? { DeviceHubFFIDiagnosticsBridge.lastRunnerFailureDetail }

    /// - Parameters:
    ///   - tunnel: Shared embedded tunnel controller (optional; creates one if omitted).
    ///   - loopbackMode: Current dual-channel loopback mode queried at connect/pair time.
    ///     In `.externalProxyRoute`, or `.auto` when an external VPN (e.g. Shadowrocket) is running,
    ///     pairing and connecting completely skip the embedded `CellUseTunnel` so the external VPN
    ///     is never displaced.
    init(configuration: Configuration = Configuration(),
         tunnel: CellUseTunnelController? = nil,
         loopbackMode: @escaping @MainActor () -> LoopbackTransportMode = { .auto },
         vpnDetector: any ForeignVPNDetecting = SystemVPNDetector(),
         probe: any LoopbackProbing = TCPLoopbackProbe()) throws {
        DeviceHubFFIDiagnosticsBridge.installIfNeeded()
        let route = try ConnectionRoute(mode: .localVPN, peer: configuration.tunnel.deviceAddress)
        let recorder = try ConnectionDiagnostics.makeRecorder()
        let native = RoutedNativeClient.wrap(try NativeSessionClient.deviceHubLive(probeScreenshots: true),
                                             route: route, diagnostics: RouteDiagnostics(mode: route.mode))
        let transport = try DeviceHubTransportConfiguration(controllerDisplayName: configuration.appName,
            controllerModel: "Mac17,7", remoteTargetPolicy: .authenticatedDevices)
        let persistence = PairingPersistenceClient.live(descriptor: .pairingVault(service: configuration.pairingService))
        let client = DeviceHubClient.live(nativeSessions: native, configuration: transport,
                                          diagnostics: recorder, pairingPersistence: persistence)
        let sharedTunnel = tunnel ?? CellUseTunnelController(providerBundleIdentifier: configuration.providerBundleIdentifier)
        driver = NativeConnectionDriver(client: client,
            route: route,
            tunnel: sharedTunnel,
            configuration: configuration.tunnel,
            displayName: configuration.appName,
            loopbackMode: loopbackMode,
            vpnDetector: vpnDetector,
            probe: probe)
        self.configuration = configuration
        self.runnerClient = XCTestRunnerClient(
            baseURL: URL(string: "http://127.0.0.1:\(configuration.runnerPort)") ?? XCTestRunnerClient.defaultBaseURL
        )
        setup = PhoneConnectionSetup(driver: driver)
        setup.onChange = { [weak self] newState in
            guard let self else { return }
            self.externalStateHandler?(newState)
            switch newState {
            case .ready:
                // Keep KairosRunner idle until an active voice session or explicit test needs it,
                // avoiding iOS's "Automation Running" overlay merely from opening Kairos.
                break
            case .idle, .stopping, .needsAction:
                self.stopRunnerSession()
            default:
                break
            }
        }
    }

    // MARK: Setup flow

    /// Lightweight Keychain check: returns true if at least one paired device record exists,
    /// without starting any tunnel or mutating connection state.
    func hasSavedPairing() async -> Bool {
        (try? await driver.savedDevices().isEmpty == false) ?? false
    }

    /// Saved pairing -> connect. A missing pairing surfaces `.pairingRequired`.
    func connect(deviceID: String?) async throws { setup.connect(deviceID: deviceID) }

    /// User-initiated: shows the 6-digit code (state `.pairing(code:)`) to enter in Settings ▸
    /// Privacy & Security ▸ Developer Mode, then continues straight into a connection.
    func pair() { setup.pair() }

    func disconnect() async {
        stopRunnerSession()
        await setup.disconnect()
    }

    // MARK: XCTest Runner Lifecycle

    /// Pre-warms `KairosRunner` in the background right when a voice session begins so
    /// Automation Mode is only active during real control sessions (not merely while browsing Kairos).
    func prewarmRunnerForSession() {
        guard state.isReady, !runnerState.isReady, runnerBootstrapTask == nil else { return }
        Task { @MainActor [weak self] in
            guard let self else { return }
            _ = try? await self.ensureRunnerReady()
        }
    }

    /// Gracefully stops the active `KairosRunner` session so iOS immediately exits Automation Mode
    /// and dismisses the system "Automation Running" overlay when Kairos is paused or stopped.
    func stopRunnerSession() {
        let hadActiveRunner = runnerState.isReady || runnerState == .launching || runnerBootstrapTask != nil
        runnerBootstrapTask?.cancel()
        runnerBootstrapTask = nil
        lastRunnerHealth = nil
        lastRunnerVerifiedAt = nil
        if runnerState != .idle {
            runnerState = .idle
        }
        guard hadActiveRunner else {
            _ = dh_stop_xctest_runner()
            return
        }
        let client = runnerClient
        Task {
            try? await client.shutdown()
            _ = dh_stop_xctest_runner()
        }
    }

    @discardableResult
    func ensureRunnerReady() async throws -> XCTestRunnerHealth {
        if !XCTestRunnerHealthPolicy.shouldProbeHealth(
            runnerState: runnerState,
            lastVerifiedAt: lastRunnerVerifiedAt
        ), let cached = lastRunnerHealth {
            return cached
        }
        if case .ready = runnerState {
            for attempt in 0..<2 {
                if let liveHealth = try? await runnerClient.health(timeout: 1.5) {
                    lastRunnerHealth = liveHealth
                    lastRunnerVerifiedAt = Date()
                    return liveHealth
                }
                if attempt == 0 {
                    try? await Task.sleep(for: .milliseconds(150))
                }
            }
            KairosLog.warn(.device, source: "XCTestRunner", "Cached ready runner failed 2 live health probes; relaunching")
            lastRunnerHealth = nil
            lastRunnerVerifiedAt = nil
            runnerState = .idle
        }
        if let existing = runnerBootstrapTask {
            return try await existing.value
        }
        let client = runnerClient
        let bundleID = configuration.runnerBundleIdentifier
        let testBundleName = configuration.runnerTestBundleName
        let port = configuration.runnerPort
        DeviceHubFFIDiagnosticsBridge.resetRunnerDiagnostics()

        let task = Task<XCTestRunnerHealth, Error> { @MainActor [weak self] in
            defer { self?.runnerBootstrapTask = nil }
            let health = try await XCTestRunnerBootstrapper.ensureReady(
                client: client,
                launch: {
                    bundleID.withCString { bPtr in
                        testBundleName.withCString { tPtr in
                            dh_start_xctest_runner(bPtr, tPtr, port)
                        }
                    }
                },
                isNotInstalled: { DeviceHubFFIDiagnosticsBridge.sawRunnerNotInstalled },
                failureReason: { DeviceHubFFIDiagnosticsBridge.lastRunnerFailureSummary },
                currentStage: { DeviceHubFFIDiagnosticsBridge.lastRunnerStage },
                pollInterval: .milliseconds(300),
                maxAttempts: 100,
                onState: { [weak self] newState in
                    Task { @MainActor in
                        self?.runnerState = newState
                    }
                }
            )
            self?.lastRunnerHealth = health
            self?.lastRunnerVerifiedAt = Date()
            KairosLog.info(.device, source: "XCTestRunner", "Health verified", metadata: [
                "xctestActive": "\(health.xctestActive)",
                "pid": health.pid.map(String.init) ?? "-",
                "displayID": health.displayID.map(String.init) ?? "-",
                "size": String(format: "%.0fx%.0f", health.width, health.height),
                "ifaceOri": health.interfaceOrientation.map(String.init) ?? "-"
            ])
            return health
        }
        runnerBootstrapTask = task
        return try await task.value
    }

    private func markRunnerActionSucceeded() {
        lastRunnerVerifiedAt = Date()
        lastHIDDispatchedAt = Date()
        onHIDCommandSent?()
    }

    private func handleRunnerActionFailure(_ error: Error) {
        // If transport broke (e.g. user stopped Automation Mode via volume buttons), clear cached readiness
        // so the next action cleanly relaunches instead of reusing a dead socket.
        if error is URLError {
            lastRunnerHealth = nil
            lastRunnerVerifiedAt = nil
            if runnerState.isReady {
                runnerState = .idle
            }
        }
    }

    func retryRunnerLaunch() {
        guard state.isReady else { return }
        runnerBootstrapTask?.cancel()
        runnerBootstrapTask = nil
        lastRunnerHealth = nil
        lastRunnerVerifiedAt = nil
        let client = runnerClient
        runnerState = .idle
        Task { @MainActor [weak self] in
            guard let self else { return }
            try? await client.shutdown()
            _ = dh_stop_xctest_runner()
            _ = try? await self.ensureRunnerReady()
        }
    }

    // MARK: PhoneControlDriver

    func capture(runID: UUID) async throws -> PhoneScreenCapture {
        guard state.isReady, driver.session != nil else { throw PhoneControlError.notReady }
        let startedAt = Date()
        let freshAfter = lastHIDDispatchedAt.flatMap { Date().timeIntervalSince($0) < 1.5 ? $0 : nil }
        // A fresh frame normally arrives every ~65 ms; after any HID command, wait up to 1.5 s
        // for a frame strictly newer than `lastHIDDispatchedAt` so we never reuse a pre-action frame.
        let freshDeadline = ContinuousClock.now.advanced(by: .milliseconds(1500))
        let overallDeadline = ContinuousClock.now.advanced(by: .seconds(2))
        while true {
            if let frame = driver.latestFrame {
                let notStale = Date().timeIntervalSince(frame.metadata.receivedAt) <= 1.5
                let newerThanHID = freshAfter.map { frame.metadata.receivedAt > $0 } ?? true
                if notStale && (newerThanHID || ContinuousClock.now >= freshDeadline) {
                    break
                }
            }
            guard ContinuousClock.now < overallDeadline else {
                KairosLog.error(.device, source: "DeviceHub", "Screenshot timed out waiting for fresh frame")
                throw Failure.noFrame
            }
            try await Task.sleep(for: .milliseconds(35))
        }
        guard let frame = driver.latestFrame else { throw Failure.noFrame }
        guard let png = Self.encodePNG(frame.image) else { throw Failure.encodingFailed }
        let elapsedMs = Int(Date().timeIntervalSince(startedAt) * 1000)
        KairosLog.debug(.device, source: "DeviceHub", "Captured screenshot", metadata: [
            "resolution": "\(frame.image.width)x\(frame.image.height)",
            "pngBytes": "\(png.count)",
            "elapsedMs": "\(elapsedMs)"
        ])
        let age = Date().timeIntervalSince(frame.metadata.receivedAt)
        let metadata = PhoneFrame(runID: runID, width: frame.image.width, height: frame.image.height,
                                  capturedAt: ProcessInfo.processInfo.systemUptime - age,
                                  portrait: frame.image.height >= frame.image.width)
        return PhoneScreenCapture(frame: metadata, png: png)
    }

    func send(_ event: PhoneInputEvent) async throws {
        guard state.isReady else { throw Failure.noSession }
        _ = try await ensureRunnerReady()
        switch event {
        case let .tap(x, y):
            try await tap(nx: x, ny: y)
        case let .character(character):
            try await typeText(String(character))
        case .touch, .releaseAll:
            // High-level gestures are routed through `drag` / `longPress` on `PhoneXCTestActions`.
            break
        }
    }

    func tap(nx: Double, ny: Double) async throws {
        guard state.isReady else { throw Failure.noSession }
        _ = try await ensureRunnerReady()
        KairosLog.info(.device, source: "XCTestRunner", "tap", metadata: [
            "nx": String(format: "%.3f", nx),
            "ny": String(format: "%.3f", ny)
        ])
        do {
            let reply = try await runnerClient.tap(nx: nx, ny: ny)
            KairosLog.debug(.device, source: "XCTestRunner", "tap ok", metadata: [
                "method": reply.method ?? "-",
                "elapsedMs": reply.elapsedMs.map(String.init) ?? "-",
                "displayID": reply.displayID.map(String.init) ?? "-"
            ])
            markRunnerActionSucceeded()
        } catch {
            handleRunnerActionFailure(error)
            throw error
        }
    }

    func doubleTap(nx: Double, ny: Double) async throws {
        guard state.isReady else { throw Failure.noSession }
        _ = try await ensureRunnerReady()
        KairosLog.info(.device, source: "XCTestRunner", "doubleTap", metadata: [
            "nx": String(format: "%.3f", nx),
            "ny": String(format: "%.3f", ny)
        ])
        do {
            _ = try await runnerClient.doubleTap(nx: nx, ny: ny)
            markRunnerActionSucceeded()
        } catch {
            handleRunnerActionFailure(error)
            throw error
        }
    }

    func longPress(nx: Double, ny: Double, duration: Double) async throws {
        guard state.isReady else { throw Failure.noSession }
        _ = try await ensureRunnerReady()
        KairosLog.info(.device, source: "XCTestRunner", "longPress", metadata: [
            "nx": String(format: "%.3f", nx),
            "ny": String(format: "%.3f", ny),
            "duration": String(format: "%.2f", duration)
        ])
        do {
            _ = try await runnerClient.longPress(nx: nx, ny: ny, duration: duration)
            markRunnerActionSucceeded()
        } catch {
            handleRunnerActionFailure(error)
            throw error
        }
    }

    func drag(fromX: Double, fromY: Double, toX: Double, toY: Double, duration: Double) async throws {
        guard state.isReady else { throw Failure.noSession }
        _ = try await ensureRunnerReady()
        KairosLog.info(.device, source: "XCTestRunner", "drag", metadata: [
            "from": String(format: "%.3f,%.3f", fromX, fromY),
            "to": String(format: "%.3f,%.3f", toX, toY),
            "duration": String(format: "%.2f", duration)
        ])
        do {
            let reply = try await runnerClient.drag(fromX: fromX, fromY: fromY, toX: toX, toY: toY, duration: duration)
            KairosLog.debug(.device, source: "XCTestRunner", "drag ok", metadata: [
                "method": reply.method ?? "-",
                "elapsedMs": reply.elapsedMs.map(String.init) ?? "-",
                "displayID": reply.displayID.map(String.init) ?? "-"
            ])
            markRunnerActionSucceeded()
        } catch {
            handleRunnerActionFailure(error)
            throw error
        }
    }

    func typeText(_ text: String) async throws {
        guard state.isReady else { throw Failure.noSession }
        _ = try await ensureRunnerReady()
        let route = XCTestTextInputPlanner.route(for: text)
        KairosLog.info(.device, source: "XCTestRunner", "type", metadata: [
            "length": "\(text.count)",
            "route": route.rawValue
        ])
        do {
            let reply = try await runnerClient.type(text: text)
            KairosLog.debug(.device, source: "XCTestRunner", "type ok", metadata: [
                "method": reply.method ?? "-",
                "elapsedMs": reply.elapsedMs.map(String.init) ?? "-",
                "displayID": reply.displayID.map(String.init) ?? "-",
                "pasteAlertDismissed": reply.pasteAlertDismissed.map { "\($0)" } ?? "-"
            ])
            markRunnerActionSucceeded()
        } catch {
            handleRunnerActionFailure(error)
            throw error
        }
    }

    func pressHome() async throws {
        _ = try await pressHomeWithResult()
    }

    @discardableResult
    func pressHomeWithResult() async throws -> XCTestRunnerActionResult {
        guard state.isReady else { throw Failure.noSession }
        _ = try await ensureRunnerReady()
        KairosLog.info(.device, source: "XCTestRunner", "home")
        do {
            let reply = try await runnerClient.home()
            KairosLog.info(.device, source: "XCTestRunner", "home ok", metadata: [
                "method": reply.method ?? "-",
                "elapsedMs": reply.elapsedMs.map(String.init) ?? "-",
                "displayID": reply.displayID.map(String.init) ?? "-",
                "springboardState": reply.springboardState.map(String.init) ?? "-"
            ])
            markRunnerActionSucceeded()
            return reply
        } catch {
            handleRunnerActionFailure(error)
            KairosLog.error(.device, source: "XCTestRunner", "home failed: \(error.localizedDescription)")
            throw error
        }
    }

    func pressReturn() async throws {
        guard state.isReady else { throw Failure.noSession }
        _ = try await ensureRunnerReady()
        KairosLog.info(.device, source: "XCTestRunner", "key(return)")
        do {
            _ = try await runnerClient.key("return")
            markRunnerActionSucceeded()
        } catch {
            handleRunnerActionFailure(error)
            throw error
        }
    }

    func pressKey(_ key: SpecialKey) async throws {
        guard state.isReady else { throw Failure.noSession }
        _ = try await ensureRunnerReady()
        let keyName: String = switch key {
        case .backspace: "backspace"
        case .delete: "delete"
        case .escape: "escape"
        case .tab: "tab"
        case .space: "space"
        case .up: "up"
        case .down: "down"
        case .left: "left"
        case .right: "right"
        }
        KairosLog.info(.device, source: "XCTestRunner", "key(\(keyName))")
        do {
            _ = try await runnerClient.key(keyName)
            markRunnerActionSucceeded()
        } catch {
            handleRunnerActionFailure(error)
            throw error
        }
    }

    /// Moves the virtual HID pointer to a normalized coordinate in `[0, 1]` displayed screen space.
    /// Gracefully no-ops if no session is active or iOS rejects the virtual mouse descriptor.
    @discardableResult
    func movePointer(normalizedX: Double, normalizedY: Double) -> Bool {
        guard state.isReady, driver.session != nil else { return false }
        let (x16, y16) = normalizedToNativePointerU16(x: normalizedX, y: normalizedY)
        let rc = dh_pointer_move(x16, y16)
        if rc == 0 {
            KairosLog.debug(.device, source: "DeviceHub", "HID pointer move", metadata: [
                "nx": String(format: "%.3f", normalizedX),
                "ny": String(format: "%.3f", normalizedY),
                "u16": "\(x16),\(y16)"
            ])
            return true
        }
        return false
    }

    /// Traces a brief virtual HID pointer highlight around a normalized rect `[0, 1]` and settles on its center.
    @discardableResult
    func highlightPointer(normalizedX: Double, normalizedY: Double, normalizedWidth: Double, normalizedHeight: Double) -> Bool {
        guard state.isReady, driver.session != nil else { return false }
        let x0 = min(1, max(0, normalizedX))
        let y0 = min(1, max(0, normalizedY))
        let x1 = min(1, max(x0, normalizedX + max(0, normalizedWidth)))
        let y1 = min(1, max(y0, normalizedY + max(0, normalizedHeight)))
        let (p0x, p0y) = normalizedToNativePointerU16(x: x0, y: y0)
        let (p1x, p1y) = normalizedToNativePointerU16(x: x1, y: y1)
        let minX = min(p0x, p1x)
        let minY = min(p0y, p1y)
        let w16 = max(p0x, p1x) &- minX
        let h16 = max(p0y, p1y) &- minY
        let rc = dh_pointer_highlight(minX, minY, w16, h16)
        if rc == 0 {
            KairosLog.debug(.device, source: "DeviceHub", "HID pointer highlight", metadata: [
                "rect": String(format: "%.2f,%.2f %.2fx%.2f", x0, y0, x1 - x0, y1 - y0)
            ])
            return true
        }
        return false
    }

    private func normalizedToNativePointerU16(x: Double, y: Double) -> (UInt16, UInt16) {
        let clampedX = min(1, max(0, x))
        let clampedY = min(1, max(0, y))
        guard let frame = driver.latestFrame else {
            return (
                UInt16((clampedX * Double(UInt16.max)).rounded()),
                UInt16((clampedY * Double(UInt16.max)).rounded())
            )
        }
        let meta = frame.metadata
        let nativeTarget = Self.nativePortraitSize(for: meta.pixelSize, orientation: meta.orientation)
        let oriented = meta.orientation.orientedSize(for: nativeTarget)
        let viewport = Viewport(
            origin: Point2D(x: 0, y: 0),
            size: Size2D(width: Double(max(1, oriented.width)), height: Double(max(1, oriented.height)))
        )
        let nativePoint: TargetPixelPoint
        if let mapped = RemoteCoordinateMapper.map(
            Point2D(x: clampedX * viewport.size.width, y: clampedY * viewport.size.height),
            in: viewport,
            targetPixels: nativeTarget,
            orientation: meta.orientation
        ) {
            nativePoint = mapped.point
        } else {
            nativePoint = TargetPixelPoint(
                x: clampedX * Double(max(1, nativeTarget.width - 1)),
                y: clampedY * Double(max(1, nativeTarget.height - 1))
            )
        }
        let normX = min(1, max(0, nativePoint.x / Double(max(1, nativeTarget.width - 1))))
        let normY = min(1, max(0, nativePoint.y / Double(max(1, nativeTarget.height - 1))))
        return (
            UInt16((normX * Double(UInt16.max)).rounded()),
            UInt16((normY * Double(UInt16.max)).rounded())
        )
    }

    nonisolated static func describeInput(_ event: PhoneInputEvent, width: Int, height: Int) -> String {
        switch event {
        case let .tap(x, y):
            return "tap(\(Int((x * Double(width)).rounded())), \(Int((y * Double(height)).rounded())))"
        case let .touch(x, y, phase):
            return "touch.\(phase)(\(Int((x * Double(width)).rounded())), \(Int((y * Double(height)).rounded())))"
        case .character:
            return "char"
        case .releaseAll:
            return "releaseAll"
        }
    }

    // MARK: Mapping

    /// Ensures landscape orientations receive native portrait digitizer dimensions `(min, max)`.
    nonisolated static func nativePortraitSize(
        for pixelSize: PixelSize,
        orientation: ScreenOrientation
    ) -> PixelSize {
        switch orientation {
        case .landscapeLeft, .landscapeRight:
            if pixelSize.width > pixelSize.height {
                return PixelSize(width: pixelSize.height, height: pixelSize.width)
            }
            return pixelSize
        case .portrait, .portraitUpsideDown:
            return pixelSize
        }
    }

    /// Kairos' fractional input events (in displayed screenshot space) -> DeviceHub commands in
    /// native portrait digitizer pixel space, respecting `ScreenOrientation` (e.g. rotated / Duo unfolded).
    nonisolated static func nativeCommand(
        _ event: PhoneInputEvent,
        targetPixels: PixelSize,
        orientation: ScreenOrientation
    ) -> DeviceCommand {
        let nativeTarget = nativePortraitSize(for: targetPixels, orientation: orientation)
        let oriented = orientation.orientedSize(for: nativeTarget)
        let viewport = Viewport(
            origin: Point2D(x: 0, y: 0),
            size: Size2D(width: Double(max(1, oriented.width)), height: Double(max(1, oriented.height)))
        )
        func point(_ x: Double, _ y: Double) -> TargetPixelPoint {
            let clampedX = min(1, max(0, x))
            let clampedY = min(1, max(0, y))
            if let mapped = RemoteCoordinateMapper.map(
                Point2D(x: clampedX * viewport.size.width, y: clampedY * viewport.size.height),
                in: viewport,
                targetPixels: nativeTarget,
                orientation: orientation
            ) {
                return mapped.point
            }
            let maxX = Double(max(0, nativeTarget.width - 1))
            let maxY = Double(max(0, nativeTarget.height - 1))
            return TargetPixelPoint(
                x: min(maxX, max(0, clampedX * maxX)),
                y: min(maxY, max(0, clampedY * maxY))
            )
        }
        switch event {
        case let .tap(x, y): return .tap(point(x, y))
        case let .touch(x, y, phase):
            let nativePhase: TouchPhase = switch phase { case .began: .began; case .moved: .moved; case .ended: .ended }
            return .touch(TouchCommand(contactID: 0, point: point(x, y), phase: nativePhase))
        case let .character(character): return .keyTap(.character(character), modifiers: [])
        case .releaseAll: return .releaseAllInput
        }
    }

    /// Backwards-compatible portrait overload.
    nonisolated static func nativeCommand(_ event: PhoneInputEvent, width: Int, height: Int) -> DeviceCommand {
        nativeCommand(event, targetPixels: PixelSize(width: max(1, width), height: max(1, height)), orientation: .portrait)
    }

    nonisolated static func encodePNG(_ image: CGImage) -> Data? {
        let data = NSMutableData()
        guard let destination = CGImageDestinationCreateWithData(data as CFMutableData,
                UTType.png.identifier as CFString, 1, nil) else { return nil }
        CGImageDestinationAddImage(destination, image, nil)
        guard CGImageDestinationFinalize(destination) else { return nil }
        return data as Data
    }
}

// MARK: - DeviceHub connection backend

@MainActor private final class NativeConnectionDriver: PhoneConnectionDriver {
    private static let logger = Logger(subsystem: "io.haipro.kairos", category: "DeviceHub")

    var onEvent: ((PhoneConnectionEvent) -> Void)?
    var onStatusDetail: ((String) -> Void)?
    private(set) var lastErrorDetail: String?
    private(set) var session: DeviceSession?
    private(set) var latestFrame: RemoteDisplayFrame?
    private(set) var inputReady = false
    private let client: DeviceHubClient
    private let route: ConnectionRoute
    private let tunnel: CellUseTunnelController
    private let loopback: KairosLoopbackManager
    private let configuration: TunnelConfiguration
    private let displayName: String
    private let loopbackMode: @MainActor () -> LoopbackTransportMode
    private var startedTunnel = false
    private var startingEmbeddedTunnel = false
    private var usingExternalProxy = false
    private var discovery: Task<Void, Never>?
    private var events: Task<Void, Never>?
    private var frames: Task<Void, Never>?
    private var available: [DeviceSummary] = []
    private var token = UUID()

    init(client: DeviceHubClient, route: ConnectionRoute, tunnel: CellUseTunnelController,
         configuration: TunnelConfiguration, displayName: String,
         loopbackMode: @escaping @MainActor () -> LoopbackTransportMode,
         vpnDetector: any ForeignVPNDetecting, probe: any LoopbackProbing) {
        self.client = client
        self.route = route
        self.tunnel = tunnel
        self.loopback = KairosLoopbackManager(
            tunnel: tunnel,
            mode: loopbackMode(),
            foreignVPNPolicy: .yield,
            endpoint: LoopbackEndpoint(host: configuration.deviceAddress, port: 49152),
            probe: probe,
            vpnDetector: vpnDetector
        )
        self.configuration = configuration
        self.displayName = displayName
        self.loopbackMode = loopbackMode
    }

    private func emitStatus(_ detail: String) {
        Self.logger.notice("stage: \(detail, privacy: .public)")
        KairosLog.info(.device, source: "DeviceHub", detail)
        onStatusDetail?(detail)
    }

    func startTunnel() async throws {
        lastErrorDetail = nil
        let mode = loopbackMode()
        loopback.mode = mode
        switch mode {
        case .embeddedTunnel:
            emitStatus("准备启动内置本机回环隧道…")
        case .externalProxyRoute:
            emitStatus("正在检查外部代理 10.7.0.1 回环路由…")
        case .auto:
            emitStatus("正在自动检测 10.7.0.1 回环路由…")
        }

        tunnel.onStageChange = { [weak self] stage in
            self?.emitStatus(stage.localizedSummary)
        }
        startingEmbeddedTunnel = (mode == .embeddedTunnel || mode == .auto)
        defer { startingEmbeddedTunnel = false }

        let route = self.route
        let decision: LoopbackDecision
        do {
            decision = try await loopback.prepareForDeviceLink {
                let status = VPNRouteCheck.status(for: route)
                return status == .tunnel || status == .direct
            }
        } catch is CancellationError {
            throw CancellationError()
        } catch {
            lastErrorDetail = Self.describeError(error)
            Self.logger.error("startTunnel threw: \(self.lastErrorDetail ?? "", privacy: .public)")
            KairosLog.error(.device, source: "DeviceHub", "startTunnel threw: \(self.lastErrorDetail ?? "")")
            throw PhoneSetupIssue.tunnel
        }
        switch decision.outcome {
        case .ready(.externalProxy):
            usingExternalProxy = true
            startedTunnel = false
            emitStatus("外部代理 10.7.0.1 路由就绪 · 正在发现本机服务…")
        case .ready(.embeddedTunnel):
            usingExternalProxy = false
            startedTunnel = decision.startedEmbeddedTunnel
            emitStatus("本机回环隧道已就绪 · 正在发现本机服务…")
        case .unavailable(let reason):
            usingExternalProxy = false
            startedTunnel = false
            lastErrorDetail = decision.lastErrorDetail ?? reason.errorDescription ?? reason.rawValue
            Self.logger.error("startTunnel unavailable: \(reason.rawValue, privacy: .public) detail=\(self.lastErrorDetail ?? "", privacy: .public)")
            KairosLog.error(.device, source: "DeviceHub", "startTunnel unavailable: \(reason.rawValue)", metadata: [
                "detail": self.lastErrorDetail ?? ""
            ])
            switch reason {
            case .externalRouteUnreachable, .foreignVPNWouldBeDisplaced, .proxyLoopbackMissing:
                throw PhoneSetupIssue.externalProxyRouteMissing
            case .embeddedTunnelFailed:
                throw PhoneSetupIssue.tunnel
            }
        }
        let generation = token
        discovery = Task { [weak self, client] in
            for await devices in client.availability() {
                guard !Task.isCancelled, let self, self.token == generation else { return }
                self.available = devices
            }
        }
    }

    func savedDevices() async throws -> [PhonePairedDevice] {
        do { return try await client.pairedDevices().map { PhonePairedDevice(id: $0.id.rawValue, name: $0.name) } }
        catch {
            lastErrorDetail = Self.describeError(error)
            throw Self.issue(error)
        }
    }

    func pair(onCode: @escaping @MainActor (String) -> Void) async throws -> PhonePairedDevice {
        emitStatus("隧道已就绪 · 正在启动本机配对广播（首次需允许本地网络）…")
        // Pairing needs a visit to Settings; hold only the system-granted lease for it.
        let lifetime = PairingLifetime()
        let pairing = Task { @MainActor [weak self, client] () throws -> PhonePairedDevice in
            do {
                for try await event in client.pair(PairingRequest()) {
                    try Task.checkCancellation()
                    switch event {
                    case .advertising:
                        self?.emitStatus("本机配对服务已广播 · 正在等待生成 6 位配对码…")
                    case .waitingForCodeEntry(let code):
                        self?.emitStatus("6 位配对码已生成 · 请前往 设置 ▸ 隐私与安全性 ▸ 开发者模式 选择 Kairos 输入")
                        onCode(code.displayValue)
                    case .saving:
                        self?.emitStatus("配对码已验证 · 正在写入 Keychain 配对凭据…")
                    case .paired(let device):
                        self?.emitStatus("配对完成（\(device.name)）· 正在连接开发者服务…")
                        return PhonePairedDevice(id: device.id.rawValue, name: device.name)
                    default:
                        break
                    }
                }
                self?.lastErrorDetail = "DeviceHub pairing stream ended without paired device"
                throw PhoneSetupIssue.pairing
            } catch is CancellationError { throw CancellationError() }
            catch {
                self?.lastErrorDetail = Self.describeError(error)
                Self.logger.error("pair error: \(self?.lastErrorDetail ?? "", privacy: .public)")
                throw Self.issue(error)
            }
        }
        let lease = UIApplication.shared.beginBackgroundTask(withName: "Kairos pairing") {
            pairing.cancel()
            Task { @MainActor in lifetime.expired = true }
        }
        defer { if lease != .invalid { UIApplication.shared.endBackgroundTask(lease) } }
        let device = try await withTaskCancellationHandler(operation: { try await pairing.value },
                                                           onCancel: { pairing.cancel() })
        try Task.checkCancellation()
        guard !lifetime.expired, !pairing.isCancelled else {
            lastErrorDetail = "Background pairing lease expired"
            throw PhoneSetupIssue.pairing
        }
        return device
    }

    func open(deviceID: String) async throws {
        let generation = token
        emitStatus("正在通过本地网络发现这台 iPhone…")
        let deadline = ContinuousClock.now.advanced(by: .seconds(20))
        while !available.contains(where: { $0.id.rawValue == deviceID && $0.reachability == .reachable }) {
            try Task.checkCancellation()
            guard ContinuousClock.now < deadline else {
                lastErrorDetail = usingExternalProxy
                    ? "Timed out waiting for DeviceHub discovery over external proxy route (10.7.0.1)"
                    : "Timed out waiting for DeviceHub discovery (check Local Network permission & Wi-Fi)"
                throw usingExternalProxy ? PhoneSetupIssue.externalProxyRouteMissing : PhoneSetupIssue.unreachable
            }
            try await Task.sleep(for: .milliseconds(150))
        }
        emitStatus("已发现设备 · 正在建立开发者服务会话…")
        let opened: DeviceSession
        do { opened = try await client.connect(DeviceID(rawValue: deviceID)) }
        catch {
            lastErrorDetail = Self.describeError(error)
            Self.logger.error("connect error: \(self.lastErrorDetail ?? "", privacy: .public)")
            KairosLog.error(.device, source: "DeviceHub", "connect failed: \(self.lastErrorDetail ?? "")")
            throw Self.issue(error)
        }
        guard !Task.isCancelled, token == generation else { await opened.disconnect(); throw CancellationError() }
        session = opened
        let emit = onEvent
        events = Task { [weak self] in
            do {
                for try await update in opened.events {
                    guard !Task.isCancelled, let self, self.token == generation else { return }
                    switch update.event {
                    case .hidReadinessChanged(let readiness):
                        self.inputReady = readiness == .ready
                        emit?(.inputReady(self.inputReady))
                    case .ended(let error):
                        if let error {
                            let desc = Self.describeError(error, sessionID: opened.id.rawValue)
                            self.lastErrorDetail = desc
                            KairosLog.error(.device, source: "DeviceHub", "Session ended with error: \(desc)")
                        } else {
                            KairosLog.warn(.device, source: "DeviceHub", "Session ended without error")
                        }
                        emit?(.ended(error.map { Self.issue($0) } ?? .connectionLost)); return
                    default: break
                    }
                }
                if !Task.isCancelled { emit?(.ended(.connectionLost)) }
            } catch {
                if !Task.isCancelled {
                    let desc = Self.describeError(error, sessionID: opened.id.rawValue)
                    self?.lastErrorDetail = desc
                    KairosLog.error(.device, source: "DeviceHub", "Session event stream threw: \(desc)")
                    emit?(.ended(Self.issue(error)))
                }
            }
        }
        frames = Task { [weak self] in
            for await frame in opened.frames {
                guard !Task.isCancelled, let self, self.token == generation else { return }
                guard frame.metadata.generation.rawValue == opened.id.rawValue else { continue }
                let capturedAt = ProcessInfo.processInfo.systemUptime - Date().timeIntervalSince(frame.metadata.receivedAt)
                self.latestFrame = frame
                emit?(.frame(capturedAt: capturedAt, portrait: frame.image.height >= frame.image.width))
            }
            if !Task.isCancelled { emit?(.ended(.connectionLost)) }
        }
    }

    func close() async {
        token = UUID()
        events?.cancel(); frames?.cancel(); discovery?.cancel()
        events = nil; frames = nil; discovery = nil
        available = []; inputReady = false; latestFrame = nil; usingExternalProxy = false
        let old = session; session = nil
        if let old { await old.disconnect() }
        if startedTunnel {
            loopback.deactivate()
            startedTunnel = false
        } else if startingEmbeddedTunnel {
            tunnel.disconnect()
        }
    }

    static func describeError(_ error: Error, sessionID: UUID? = nil) -> String {
        if let tunnelError = error as? TunnelError {
            return "TunnelError: \(tunnelError.errorDescription ?? String(describing: tunnelError))"
        }
        if let hubError = error as? DeviceHubError {
            var base = "DeviceHubError.\(hubError): \(hubError.localizedDescription)"
            if let sessionID {
                let gen = SessionGeneration(rawValue: sessionID)
                let events = MediaFailureProbe.shared.snapshot(generation: gen)
                if let last = events.last {
                    let parts = [
                        "source=\(last.source.rawValue)",
                        last.detail.map { "detail=\($0)" },
                        last.status.map { "status=\($0)" },
                        last.nativeCode.map { "code=\($0)" },
                        last.nativeStage.map { "stage=\($0)" }
                    ].compactMap { $0 }
                    if !parts.isEmpty {
                        base += " [\(parts.joined(separator: ", "))]"
                    }
                }
                if let cfg = MediaFailureProbe.shared.decoderConfigurations(generation: gen).last {
                    let hw = cfg.hardwareAccelerated.map { "\($0)" } ?? "nil"
                    base += " [decoder=\(cfg.requestedMode.rawValue), hw=\(hw), qStatus=\(cfg.hardwareQueryStatus)]"
                }
            }
            let ns = error as NSError
            if let underlying = ns.userInfo[NSUnderlyingErrorKey] as? NSError {
                base += " <- \(underlying.domain) (\(underlying.code)): \(underlying.localizedDescription)"
            }
            return base
        }
        let ns = error as NSError
        var base = "\(ns.domain) (\(ns.code)): \(ns.localizedDescription)"
        if let underlying = ns.userInfo[NSUnderlyingErrorKey] as? NSError {
            base += " <- \(underlying.domain) (\(underlying.code)): \(underlying.localizedDescription)"
        }
        return base
    }

    static func issue(_ error: Error) -> PhoneSetupIssue {
        if let issue = error as? PhoneSetupIssue { return issue }
        guard let failure = error as? DeviceHubError else { return .failed }
        switch failure {
        case .localNetworkDenied: return .localNetwork
        case .needsPairing, .pairingTimedOut, .pairingRejected, .incorrectPairingCode,
             .corruptPairingRecord, .peerAuthenticationFailed: return .pairing
        case .developerModeDisabled: return .developerMode
        case .deviceLocked: return .unlockPhone
        case .deviceBusy: return .anotherSession
        case .developerImageUnavailable, .developerImageIncompatible: return .prepareServices
        case .unsupportedProtocolVersion: return .incompatibleRuntime
        case .deviceOffline: return .unreachable
        case .decoderFailed, .mediaStalled: return .screenUnavailable
        case .connectionLost, .secureConnectionFailed: return .connectionLost
        case .malformedDeviceAnnouncement: return .failed
        }
    }
}

@MainActor private final class PairingLifetime {
    var expired = false
}
