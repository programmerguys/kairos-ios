import AVFoundation
import Combine
import CoreGraphics
import CoreMedia
import Foundation
import KairosBrain
import KairosDriver
import KairosLoop
import KairosSpeech
import KairosTunnel
import SwiftUI
#if canImport(UIKit)
import UIKit
#endif

/// The composition root and the real `KairosViewModelProtocol` behind the UI.
///
/// ```
/// mic ─▶ KairosSpeechListener (voice-processing AEC) ─▶ partial / utterance / VAD ─▶ AgentLoop
/// AgentLoop ─▶ ActionModel ─┬─ LiveBrainActionModel(ChatGPT Skydive | Qwen-Omni | Gemini Live)
///                           └─ LocalQwenVLBrain (Mac mini, OpenAI-compatible)
/// ChatGPT Skydive ─▶ SkydiveWebRTCTransport (mic + screen tracks, DataChannel 0) ─▶ ChatGPTAccount SDP
/// AgentLoop ─▶ PhoneControl = DriverPhoneControl ─▶ DeviceHubPhoneConnection (pairing, frames, HID)
/// AgentLoop.statuses ─▶ sessionPhase ─▶ Home orb / drawer / Live Activity (3 s countdown)
/// brain usage ─▶ cost ledger + KairosDiagnosticsLogger (JSONL) + Gemini $100 quota bar
/// replies ─▶ native audio (same engine as the mic) | KairosTTSRouter (on-device / Fish Audio)
/// mic PCM + AI PCM (bypass mix) + phone frames ─▶ AutoScreenRecorder ─▶ Photos
/// ```
///
/// The loop has no keyword list and no step, time or cost cutoff; everything the user says goes to
/// the model, and the only brake is the cancellable countdown before a risky action.
@MainActor
final class KairosAppCoordinator: KairosViewModelProtocol {
    // MARK: Published UI state

    @Published private(set) var sessionPhase: KairosSessionPhase = .idle
    @Published private(set) var isConnected = false
    @Published private(set) var isMuted = false
    @Published private(set) var audioInputMode: KairosAudioInputMode = .continuous
    @Published private(set) var audioLevel: Float = 0
    @Published private(set) var transientHint: String?
    @Published private(set) var brains: [KairosBrainOption] = KairosBrainOption.defaultCatalog
    @Published private(set) var selectedBrainID: KairosBrainID = .chatgptSkydive
    @Published private(set) var tunnelMode: KairosTunnelMode = .autoCompatibleProxy
    @Published private(set) var voiceEngine: KairosVoiceEngine = .native
    @Published private(set) var localTTSSpeechRate: Double = 1.15
    @Published private(set) var fishAudioSentenceBuffering = true
    @Published private(set) var isAutoScreenRecordingEnabled = false
    @Published private(set) var isCurrentlyRecordingScreen = false
    @Published private(set) var isPiPAnnotationEnabled = true
    @Published private(set) var todayTotalCostUSD: Double = 0
    @Published private(set) var sessionTotalCostUSD: Double = 0
    @Published private(set) var recentCostEntries: [KairosCostLedgerEntry] = []
    @Published private(set) var apiKeySlots: [KairosAPIKeySlot] = []
    @Published private(set) var chatGPTAccount: KairosChatGPTAccountState = .signedOut
    @Published private(set) var chatGPTUsageQuota: ChatGPTUsageQuota?
    @Published private(set) var isRefreshingChatGPTQuota = false
    @Published private(set) var geminiKeyStatus: GeminiKeyProbeStatus = .unconfigured
    @Published private(set) var phoneLink: KairosPhoneLinkStatus = .idle
    @Published private(set) var isTestingRunnerHome = false
    @Published private(set) var runnerHomeTestResult: String?
    @Published private(set) var controlEngine: KairosControlEngine = .xctestRunner
    @Published private(set) var bleHIDState: BLEHIDConnectionState = .idle
    @Published private(set) var bleHIDOuterSensitivity: Double = 1.0
    @Published private(set) var bleHIDInnerSensitivity: Double = 1.0
    @Published private(set) var bleHIDActiveDisplayMode: BLEHIDDisplayMode = .foldedOuter
    @Published private(set) var isTestingBLEHIDHome = false
    @Published private(set) var bleHIDHomeTestResult: String?
    @Published private(set) var diagnosticLogs: [KairosLogEntry] = []

    var diagnosticErrorCount: Int {
        diagnosticLogs.filter { $0.level == .error || $0.category == .error }.count
    }

    let externalProxyRuleSnippet = """
    # Kairos loopback: let the on-device developer service bypass your proxy
    IP-CIDR,10.7.0.1/32,DIRECT,no-resolve
    # Realtime brains that need an overseas route
    DOMAIN-SUFFIX,openai.com,PROXY
    DOMAIN-SUFFIX,generativelanguage.googleapis.com,PROXY
    # Domestic brains go direct
    DOMAIN-SUFFIX,aliyuncs.com,DIRECT
    """

    // MARK: Collaborators

    /// The developer-services driver. Defaults to the DeviceHub connection once it exists; until the
    /// phone is paired and connected, every phone step reports why instead of pretending to act.
    var phoneDriver: (any PhoneControlDriver)?

    private let account = ChatGPTAccount()
    private var loginTask: Task<Void, Never>?
    private var deviceHub: DeviceHubPhoneConnection?
    private let bleHIDDriver = BLEHIDBridgeDriver()
    private var bleCalibrationSyncTask: Task<Void, Never>?
    private weak var skydiveTransport: SkydiveWebRTCTransport?
    private var screenPump: Task<Void, Never>?

    private let secrets = KeychainSecretStore()
    private let tunnel: CellUseTunnelController
    private let loopback: KairosLoopbackManager
    private lazy var phone = DriverPhoneControl { [weak self] in self?.phoneDriver }
    private let diagnostics = KairosDiagnosticsLogger()
    private var diagnosticRecords: [DiagnosticsTurnRecord] = []
    private let geminiLedger = GeminiQuotaLedger()
    private let tts: KairosTTSRouter
    private let audioSession = KairosAudioSessionManager()
    private let recorder = AutoScreenRecorder()
    private let renderer = SkydiveRenderer(width: 886, height: 1920)
    private let listener = KairosSpeechListener()
    private let island = KairosLiveActivityController()
    private let pip = KairosPiPController()
    private var lastHighlightRegion: PiPHighlightRegion?
    private var lastAnnotationText = ""
    private var lastAnnotationBadge = "Kairos"
    private var lastAnnotationUrgent = false
    private var mixer = PCMBypassMixer(targetRate: 48_000)

    #if os(iOS)
    var pipDisplayLayer: AVSampleBufferDisplayLayer { pip.displayLayer }
    #endif

    private var loop: AgentLoop?
    private var liveModel: LiveBrainActionModel?
    private var pumps: [Task<Void, Never>] = []
    private var observers: [NSObjectProtocol] = []
    private var hintTask: Task<Void, Never>?
    private var sessionActive = false
    private let sessionID = UUID().uuidString
    private var turn = 0
    private var turnCostCNY = 0.0
    private var turnTokens = ModalityTokens()
    private var lastHeard = ""
    private var lastSpoken = ""
    private var recordingStartedAt: Date?
    private var recordingStarting = false
    private let defaults: UserDefaults
    private var logSubscriptionID: UUID?
    private let autoConnect = PhoneAutoConnectController()
    private var didBootstrap = false
    private var lastChatGPTQuotaRefreshAt: Date?
    private var lastGeminiProbeAt: Date?
    private var geminiProbeInFlight = false
    private var connectingWebRTC = false
    private var postHIDAudioRecoveryTask: Task<Void, Never>?

    private static let usdPerCNY = 1 / 7.25

    // MARK: Init

    init(defaults: UserDefaults = .standard) {
        self.defaults = defaults
        let tunnel = CellUseTunnelController(providerBundleIdentifier: "io.haipro.kairos.tunnel")
        self.tunnel = tunnel
        loopback = KairosLoopbackManager(tunnel: tunnel)
        tts = KairosTTSRouter(mode: .nativeRealtimeAudio, secretProvider: secrets)
        restoreSettings()
        wireBLEHIDDriver()
        refreshKeySlots()
        account.onChange = { [weak self] in self?.refreshAccount() }
        refreshAccount()
        #if targetEnvironment(simulator)
        phoneLink = KairosPhoneLinkStatus(stage: .unavailable,
                                          detail: "模拟器没有开发者服务与 VPN：请在真机上配对并连接这台 iPhone")
        #endif
        wireListener()
        observeIslandButtons()
        subscribeLogs()
        KairosLog.info(.loop, source: "Coordinator", "Kairos initialized", metadata: [
            "brain": selectedBrainID.rawValue,
            "tunnelMode": tunnelMode.rawValue
        ])
        Task { await refreshQuotaDisplay() }
    }

    /// Called once when the root scene mounts: cleans up any stale Dynamic Island from a prior
    /// force-quit, silently auto-connects loopback if paired, and fetches real account quotas.
    func bootstrap() async {
        guard !didBootstrap else { return }
        didBootstrap = true
        island.endAllStaleActivities()
        await autoConnectIfEligible(trigger: .launch)
        await refreshQuotas(force: false)
    }

    /// Called when SwiftUI `scenePhase` changes. Reconnects loopback silently on foreground resume
    /// if paired, not manually disconnected, and currently dropped.
    func handleScenePhaseChange(_ phase: ScenePhase) {
        guard didBootstrap else { return }
        switch phase {
        case .active:
            Task { [weak self] in
                await self?.autoConnectIfEligible(trigger: .foreground)
            }
        case .background:
            if sessionActive && isPiPAnnotationEnabled {
                pip.startIfPossible()
            }
        default:
            break
        }
    }

    /// Synchronous teardown called from `UIApplicationDelegate.applicationWillTerminate`:
    /// releases `RTCAudioSession` + `AVAudioSession` immediately so other apps (e.g. WeChat IME)
    /// regain the microphone, dismisses all Live Activities within 0.8s, and stops any embedded tunnel.
    func handleAppWillTerminate() {
        KairosLog.info(.loop, source: "Coordinator", "App will terminate: releasing audio, PiP, Live Activity & tunnel")
        sessionActive = false
        deviceHub?.stopRunnerSession()
        Task { await bleHIDDriver.disconnect() }
        pip.stopSynchronouslyForTermination()
        listener.stop()
        skydiveTransport?.teardownSynchronously()
        SkydiveWebRTCTransport.releaseSystemAudioSessionOnExit()
        loopback.deactivate()
        island.endAllImmediatelyForTermination(maxWaitSeconds: 0.8)
    }

    deinit {
        if let id = logSubscriptionID {
            KairosLogStore.shared.unsubscribe(id)
        }
    }

    private func subscribeLogs() {
        diagnosticLogs = KairosLogStore.shared.snapshot()
        logSubscriptionID = KairosLogStore.shared.subscribe { [weak self] entry in
            Task { @MainActor [weak self] in
                guard let self else { return }
                self.diagnosticLogs.append(entry)
                if self.diagnosticLogs.count > 1000 {
                    self.diagnosticLogs.removeFirst(self.diagnosticLogs.count - 1000)
                }
            }
        }
    }

    func copyDiagnosticLogs(_ entries: [KairosLogEntry]? = nil) {
        let text = KairosLogStore.shared.exportPlainText(filtered: entries)
        #if canImport(UIKit)
        UIPasteboard.general.string = text
        #else
        _ = text
        #endif
        hint("已复制日志")
    }

    func exportDiagnosticLogsFile(_ entries: [KairosLogEntry]? = nil) -> URL? {
        do {
            return try KairosLogStore.shared.exportJSONLFile(filtered: entries)
        } catch {
            KairosLog.error(.error, source: "Coordinator", "Export JSONL failed: \(error.localizedDescription)")
            hint("导出日志失败")
            return nil
        }
    }

    func clearDiagnosticLogs() {
        KairosLogStore.shared.clear()
        diagnosticLogs.removeAll()
        hint("已清空日志")
    }

    // MARK: Primary actions

    func toggleSession() {
        if sessionPhase.isRunning { pauseSession() } else { Task { await startSession() } }
    }

    func stopSession() {
        let wasActive = sessionActive || sessionPhase != .idle
        sessionActive = false
        deviceHub?.stopRunnerSession()
        listener.stop()
        let loop = loop, live = liveModel
        self.loop = nil
        liveModel = nil
        pumps.forEach { $0.cancel() }
        pumps.removeAll()
        screenPump?.cancel()
        screenPump = nil
        pip.stop()
        skydiveTransport?.teardownSynchronously()
        skydiveTransport = nil
        Task {
            await loop?.stop()
            await live?.shutdown()
            await tts.stop()
        }
        // Keep loopback alive if DeviceHub is actively connected or connecting; full teardown happens on app exit.
        if !phoneLink.isReady && phoneLink.stage != .connecting {
            loopback.deactivate()
        }
        if wasActive {
            SkydiveWebRTCTransport.releaseSystemAudioSessionOnExit()
            try? audioSessionDeactivate()
        }
        finishRecording()
        pip.stop()
        lastHighlightRegion = nil
        lastAnnotationText = ""
        island.end(KairosLiveActivityController.contentState(for: .idle, brainName: selectedBrain.displayName, heard: ""))
        sessionPhase = .idle
        audioLevel = 0
        if wasActive { hint("会话已结束") }
    }

    func cancelPendingConfirmation() {
        guard sessionPhase.isConfirming else { return }
        Task { await loop?.cancelPendingConfirmation() }
        hint("已取消高危操作")
    }

    func toggleMute() {
        isMuted.toggle()
        skydiveTransport?.setMicrophoneEnabled(!isMuted)
        if isMuted { audioLevel = 0 }
        hint(isMuted ? "麦克风已静音" : "麦克风已恢复")
    }

    func cycleAudioInputMode() {
        audioInputMode = audioInputMode == .continuous ? .pushToTalk : .continuous
        hint("已切至\(audioInputMode.title)")
    }

    /// True when the active brain captures the microphone directly via WebRTC (`RTCAudioSession`),
    /// so Kairos must NOT run its standalone `AVAudioEngine` / `SFSpeechRecognizer` pipeline at the same time.
    private var usesExternalWebRTCMic: Bool { selectedBrainID == .chatgptSkydive }

    // MARK: Drawer actions

    func selectBrain(_ brainID: KairosBrainID) {
        guard brainID != selectedBrainID else { return }
        let wasWebRTC = usesExternalWebRTCMic
        selectedBrainID = brainID
        defaults.set(brainID.rawValue, forKey: Keys.brain)
        let nowWebRTC = usesExternalWebRTCMic
        // Switching to a WebRTC brain must release the standalone mic/ASR pipeline first.
        if nowWebRTC {
            listener.stop()
            audioLevel = 0
        }
        // The next turn talks to the new brain; the running conversation is not dropped.
        let live = liveModel
        liveModel = nil
        let old = loop
        loop = nil
        pumps.forEach { $0.cancel() }
        pumps.removeAll()
        if sessionActive {
            Task { [weak self] in
                await old?.stop()
                await live?.shutdown()
                guard let self, self.sessionActive, self.selectedBrainID == brainID else { return }
                self.buildLoop()
                if nowWebRTC {
                    self.setPhase(.acting(summary: "正在连接 Skydive…"))
                    let ok = await self.connectWebRTCBrainIfNeeded()
                    if ok, self.sessionActive, self.selectedBrainID == brainID {
                        self.setPhase(.listening)
                    }
                } else if wasWebRTC || !self.listener.isRunning {
                    do {
                        try await self.audioSession.activateDefaultPlayAndRecord()
                        try await self.listener.start()
                        self.mixer = PCMBypassMixer(targetRate: self.listener.sampleRate)
                        self.setPhase(.listening)
                    } catch {
                        KairosLog.error(.audio, source: "Coordinator", "Switch brain mic start failed: \(error.localizedDescription)")
                        self.sessionActive = false
                        self.setPhase(.error(message: error.localizedDescription))
                    }
                }
            }
        } else if old != nil || live != nil {
            Task { await old?.stop(); await live?.shutdown() }
        }
        hint("已切换 · \(selectedBrain.displayName)")
    }

    func setTunnelMode(_ mode: KairosTunnelMode) {
        tunnelMode = mode
        defaults.set(mode.rawValue, forKey: Keys.tunnel)
        if sessionActive { Task { await prepareLoopback() } }
    }

    func copyExternalProxyRules() {
        #if canImport(UIKit)
        UIPasteboard.general.string = externalProxyRuleSnippet
        #endif
        hint("已复制代理规则")
    }

    func setVoiceEngine(_ engine: KairosVoiceEngine) {
        voiceEngine = engine
        defaults.set(engine.rawValue, forKey: Keys.voice)
        Task { await applyTTSMode() }
    }

    func setLocalTTSSpeechRate(_ rate: Double) {
        localTTSSpeechRate = min(max(rate, 0.75), 1.5)
        defaults.set(localTTSSpeechRate, forKey: Keys.rate)
        Task { await applyTTSMode() }
    }

    func setFishAudioSentenceBuffering(_ enabled: Bool) {
        fishAudioSentenceBuffering = enabled
        defaults.set(enabled, forKey: Keys.buffering)
        Task { await applyTTSMode() }
    }

    func setAutoScreenRecording(_ enabled: Bool) {
        isAutoScreenRecordingEnabled = enabled
        defaults.set(enabled, forKey: Keys.record)
        if !enabled { finishRecording() }
        hint(enabled ? "开启后，下一次操作手机时自动录屏" : "已关闭自动录屏")
    }

    func setPiPAnnotationEnabled(_ enabled: Bool) {
        isPiPAnnotationEnabled = enabled
        defaults.set(enabled, forKey: Keys.pipAnnotation)
        pip.setEnabled(enabled)
        hint(enabled ? "已开启画中画标注浮窗" : "已关闭画中画标注浮窗")
    }

    func exportCostLedgerJSONL() -> String {
        let encoder = JSONEncoder()
        encoder.outputFormatting = [.sortedKeys]
        let lines = diagnosticRecords.compactMap { try? encoder.encode($0) }.compactMap { String(data: $0, encoding: .utf8) }
        if !lines.isEmpty { return lines.joined(separator: "\n") }
        encoder.dateEncodingStrategy = .iso8601
        return recentCostEntries.compactMap { try? encoder.encode($0) }.compactMap { String(data: $0, encoding: .utf8) }
            .joined(separator: "\n")
    }

    func saveAPIKey(_ rawKey: String, for slotID: String) {
        let trimmed = rawKey.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty else { return }
        do {
            try secrets.save(trimmed, forSlot: slotID)
            refreshKeySlots()
            hint("已写入 Keychain")
            if slotID == "fish_audio" { Task { await applyTTSMode() } }
            if slotID == "gemini" { Task { await refreshGeminiQuota(force: true) } }
        } catch {
            hint(error.localizedDescription)
        }
    }

    func deleteAPIKey(for slotID: String) {
        do {
            try secrets.delete(slot: slotID)
            refreshKeySlots()
            hint("已从 Keychain 移除")
            if slotID == "gemini" { Task { await refreshGeminiQuota(force: true) } }
        } catch {
            hint(error.localizedDescription)
        }
    }

    // MARK: ChatGPT account

    func signInChatGPT(usingDeviceCode: Bool) {
        guard loginTask == nil else { return }
        loginTask = Task { [weak self] in
            guard let self else { return }
            do {
                if usingDeviceCode { try await self.account.loginWithDeviceCode() }
                else { try await self.account.loginWithBrowser() }
                if self.account.signedIn {
                    self.hint("ChatGPT 已登录")
                    Task { await self.refreshChatGPTQuota(force: true) }
                }
            } catch is CancellationError {
            } catch {
                self.hint(error.localizedDescription)
            }
            self.loginTask = nil
            self.refreshAccount()
        }
    }

    func cancelChatGPTSignIn() {
        loginTask?.cancel()
        loginTask = nil
        refreshAccount()
    }

    func signOutChatGPT() {
        do {
            try account.logout()
            chatGPTUsageQuota = nil
            lastChatGPTQuotaRefreshAt = nil
            Task { await refreshQuotaDisplay() }
            hint("已退出 ChatGPT")
        } catch {
            hint(error.localizedDescription)
        }
        if selectedBrainID == .chatgptSkydive, sessionActive { selectBrainAgain() }
    }

    func refreshQuotas(force: Bool = false) {
        Task { [weak self] in
            await self?.refreshQuotas(force: force)
        }
    }

    private func refreshQuotas(force: Bool) async {
        await refreshChatGPTQuota(force: force)
        await refreshGeminiQuota(force: force)
    }

    private func refreshChatGPTQuota(force: Bool) async {
        guard account.signedIn else {
            chatGPTUsageQuota = nil
            await refreshQuotaDisplay()
            return
        }
        if !force, let last = lastChatGPTQuotaRefreshAt, Date().timeIntervalSince(last) < 60 {
            return
        }
        guard !isRefreshingChatGPTQuota else { return }
        isRefreshingChatGPTQuota = true
        defer { isRefreshingChatGPTQuota = false }
        if let quota = await account.fetchUsageQuota() {
            lastChatGPTQuotaRefreshAt = Date()
            chatGPTUsageQuota = quota
        }
        await refreshQuotaDisplay()
    }

    private func refreshGeminiQuota(force: Bool) async {
        guard let key = secrets.value(forSlot: "gemini"), !key.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty else {
            geminiKeyStatus = .unconfigured
            lastGeminiProbeAt = nil
            await refreshQuotaDisplay()
            return
        }
        if force || lastGeminiProbeAt == nil || Date().timeIntervalSince(lastGeminiProbeAt ?? .distantPast) >= 60 {
            if !geminiProbeInFlight {
                geminiProbeInFlight = true
                defer { geminiProbeInFlight = false }
                let status = await GeminiQuotaProbe.probe(apiKey: key)
                geminiKeyStatus = status
                if status != .unreachable {
                    lastGeminiProbeAt = Date()
                }
            }
        }
        await refreshQuotaDisplay()
    }

    private func refreshAccount() {
        chatGPTAccount = switch account.phase {
        case .signedOut: .signedOut
        case .signedIn: .signedIn
        case .awaitingBrowser(let url): .awaitingBrowser(url)
        case .awaitingDeviceCode(let code): .awaitingDeviceCode(code)
        }
    }

    /// Rebuilds the current brain (e.g. after sign-out) without ending the conversation.
    private func selectBrainAgain() {
        let live = liveModel
        liveModel = nil
        guard let old = loop else { return }
        loop = nil
        pumps.forEach { $0.cancel() }
        pumps.removeAll()
        Task { await old.stop(); await live?.shutdown() }
        buildLoop()
    }

    // MARK: Real-device link (DeviceHub)

    func pairPhone() {
        autoConnect.markUserManualConnectOrPair()
        guard let hub = makeDeviceHub() else { return }
        hub.pair()
    }

    func connectPhone() {
        autoConnect.markUserManualConnectOrPair()
        guard let hub = makeDeviceHub() else { return }
        Task { try? await hub.connect(deviceID: nil) }
    }

    func disconnectPhone() {
        autoConnect.markUserManualDisconnect()
        KairosLog.info(.device, source: "Coordinator", "User manually disconnected phone; autoConnect paused")
        guard let hub = deviceHub else { return }
        Task { await hub.disconnect() }
    }

    func retryRunnerLaunch() {
        guard let hub = deviceHub else { return }
        KairosLog.info(.device, source: "Coordinator", "User requested XCTest Runner relaunch")
        runnerHomeTestResult = nil
        hub.retryRunnerLaunch()
    }

    func testRunnerHome() {
        guard !isTestingRunnerHome else { return }
        guard let hub = deviceHub else {
            runnerHomeTestResult = "失败：设备驱动尚未连接"
            return
        }
        isTestingRunnerHome = true
        runnerHomeTestResult = "正在测试返回桌面…"
        KairosLog.info(.device, source: "Coordinator", "User tapped one-tap Return Home test")
        Task { @MainActor [weak self] in
            guard let self else { return }
            defer { self.isTestingRunnerHome = false }
            do {
                let reply = try await hub.pressHomeWithResult()
                let method = reply.method ?? "ok"
                let msText = reply.elapsedMs.map { "\($0)ms" } ?? ""
                let didText = reply.displayID.map { " · d\($0)" } ?? ""
                let detail = [method, msText].filter { !$0.isEmpty }.joined(separator: " ") + didText
                self.runnerHomeTestResult = "成功（\(detail)）"
            } catch {
                self.runnerHomeTestResult = "失败：\(error.localizedDescription)"
            }
        }
    }

    // MARK: Control Engine & ESP32-S3 BLE-HID Hardware Bridge

    private func wireBLEHIDDriver() {
        bleHIDDriver.captureProvider = { [weak self] runID in
            guard let hub = self?.deviceHub else {
                throw BLEHIDDriverError.screenCaptureUnavailable
            }
            return try await hub.capture(runID: runID)
        }
        bleHIDDriver.screenSizeProvider = { [weak self] in
            self?.deviceHub?.currentScreenSize
        }
        bleHIDDriver.onBridgeStateChange = { [weak self] state in
            guard let self else { return }
            self.bleHIDState = state
            KairosLog.info(.device, source: "BLEHID", "State -> \(state.summary)")
        }
        bleHIDDriver.onCommandCompleted = { [weak self] reply in
            guard let self else { return }
            self.bleHIDActiveDisplayMode = self.bleHIDDriver.activeDisplayMode
            KairosLog.debug(.device, source: "BLEHID", "cmd=\(reply.cmd ?? "-") ok=\(reply.ok)", metadata: [
                "elapsedMs": reply.elapsedMs.map(String.init) ?? "-",
                "board": reply.board ?? "-",
                "fw": reply.fw ?? "-"
            ])
        }
        syncBLEHIDCalibrationModel()
        if controlEngine == .esp32HardwareBridge {
            phoneDriver = bleHIDDriver
        }
    }

    private func syncBLEHIDCalibrationModel() {
        var outer = BLEHIDCalibrationProfile.defaultOuter
        outer.scaleX = bleHIDOuterSensitivity
        outer.scaleY = bleHIDOuterSensitivity
        var inner = BLEHIDCalibrationProfile.defaultInner
        inner.scaleX = bleHIDInnerSensitivity
        inner.scaleY = bleHIDInnerSensitivity
        bleHIDDriver.calibration = BLEHIDDualScreenCalibration(outer: outer, inner: inner)
    }

    private func scheduleBLEHIDCalibrationPush() {
        bleCalibrationSyncTask?.cancel()
        guard bleHIDState.isReady else { return }
        bleCalibrationSyncTask = Task { @MainActor [weak self] in
            try? await Task.sleep(for: .milliseconds(220))
            guard !Task.isCancelled, let self, self.bleHIDState.isReady else { return }
            _ = try? await self.bleHIDDriver.pushCalibration(forceRehome: false)
        }
    }

    func setControlEngine(_ engine: KairosControlEngine) {
        guard engine != controlEngine else { return }
        controlEngine = engine
        defaults.set(engine.rawValue, forKey: Keys.controlEngine)
        KairosLog.info(.device, source: "Coordinator", "Control engine switched -> \(engine.rawValue)")

        switch engine {
        case .xctestRunner:
            Task { await bleHIDDriver.disconnect() }
            phoneDriver = deviceHub
            hint("控制引擎：XCTest Runner（纯软件）")
        case .esp32HardwareBridge:
            // Immediately exit Automation Mode when moving to zero-black-screen hardware bridge.
            deviceHub?.stopRunnerSession()
            phoneDriver = bleHIDDriver
            bleHIDHomeTestResult = nil
            bleHIDDriver.scanAndConnect()
            hint("控制引擎：ESP32-S3 硬件桥（零黑屏）")
        }
    }

    func scanAndConnectBLEHID() {
        bleHIDHomeTestResult = nil
        KairosLog.info(.device, source: "BLEHID", "User triggered manual scan & reconnect for Kairos-HID")
        bleHIDDriver.scanAndConnect()
    }

    func disconnectBLEHID() {
        KairosLog.info(.device, source: "BLEHID", "User manually disconnected Kairos-HID")
        Task { await bleHIDDriver.disconnect() }
    }

    func rehomeBLEHID() {
        Task { @MainActor [weak self] in
            guard let self else { return }
            do {
                let reply = try await self.bleHIDDriver.rehome()
                let ms = reply.elapsedMs.map { "\($0)ms" } ?? ""
                self.hint(ms.isEmpty ? "已归零至 (0, 0)" : "已归零至 (0, 0)（\(ms)）")
            } catch {
                self.hint("归零失败：\(error.localizedDescription)")
            }
        }
    }

    func testBLEHIDHome() {
        guard !isTestingBLEHIDHome else { return }
        isTestingBLEHIDHome = true
        bleHIDHomeTestResult = "正在发送 Cmd+H…"
        KairosLog.info(.device, source: "BLEHID", "User tapped one-tap Hardware Bridge Home test")
        Task { @MainActor [weak self] in
            guard let self else { return }
            defer { self.isTestingBLEHIDHome = false }
            do {
                let reply = try await self.bleHIDDriver.home()
                let msText = reply.elapsedMs.map { "\($0)ms" } ?? ""
                let boardText = reply.board.map { " · \($0)" } ?? ""
                let detail = ["Cmd+H", msText].filter { !$0.isEmpty }.joined(separator: " ") + boardText
                self.bleHIDHomeTestResult = "成功（\(detail)）"
            } catch {
                self.bleHIDHomeTestResult = "失败：\(error.localizedDescription)"
            }
        }
    }

    func setBLEHIDOuterSensitivity(_ scale: Double) {
        bleHIDOuterSensitivity = BLEHIDCalibrationProfile.clampScale(scale)
        defaults.set(bleHIDOuterSensitivity, forKey: Keys.bleHIDOuterScale)
        syncBLEHIDCalibrationModel()
        scheduleBLEHIDCalibrationPush()
    }

    func setBLEHIDInnerSensitivity(_ scale: Double) {
        bleHIDInnerSensitivity = BLEHIDCalibrationProfile.clampScale(scale)
        defaults.set(bleHIDInnerSensitivity, forKey: Keys.bleHIDInnerScale)
        syncBLEHIDCalibrationModel()
        scheduleBLEHIDCalibrationPush()
    }

    func resetBLEHIDCalibration() {
        bleHIDOuterSensitivity = BLEHIDCalibrationProfile.defaultOuter.scaleX
        bleHIDInnerSensitivity = BLEHIDCalibrationProfile.defaultInner.scaleX
        defaults.set(bleHIDOuterSensitivity, forKey: Keys.bleHIDOuterScale)
        defaults.set(bleHIDInnerSensitivity, forKey: Keys.bleHIDInnerScale)
        syncBLEHIDCalibrationModel()
        scheduleBLEHIDCalibrationPush()
        hint("已恢复外屏 / 内屏默认灵敏度 (1.00x)")
    }

    private var isPhoneLinkConnectedOrBusy: Bool {
        switch phoneLink.stage {
        case .ready, .connecting, .pairing, .pairingRequired, .stopping, .unavailable:
            return true
        case .idle, .needsAction:
            return false
        }
    }

    private func autoConnectIfEligible(trigger: AutoConnectTrigger) async {
        #if targetEnvironment(simulator)
        return
        #else
        guard let hub = makeDeviceHub() else { return }
        let hasPairing = await hub.hasSavedPairing()
        let decision = autoConnect.evaluate(
            trigger: trigger,
            hasSavedPairing: hasPairing,
            isConnectedOrBusy: isPhoneLinkConnectedOrBusy
        )
        switch decision {
        case .skip(let reason):
            KairosLog.debug(.device, source: "Coordinator", "autoConnect skipped", metadata: [
                "trigger": trigger.rawValue,
                "reason": reason,
                "tunnelMode": tunnelMode.rawValue
            ])
        case .connect:
            KairosLog.info(.device, source: "Coordinator", "autoConnect triggered", metadata: [
                "trigger": trigger.rawValue,
                "tunnelMode": tunnelMode.rawValue
            ])
            do {
                try await hub.connect(deviceID: nil)
                // If `connect` returned without entering an active state (e.g. skipped or failed synchronously),
                // release `inFlight` so future foreground triggers are never permanently wedged.
                if case .idle = hub.state {
                    autoConnect.markFailedOrEnded()
                } else if case .needsAction = hub.state {
                    autoConnect.markFailedOrEnded()
                } else if case .pairingRequired = hub.state {
                    autoConnect.markFailedOrEnded()
                }
            } catch {
                autoConnect.markFailedOrEnded()
            }
        }
        #endif
    }

    private func makeDeviceHub() -> DeviceHubPhoneConnection? {
        if let deviceHub { return deviceHub }
        #if targetEnvironment(simulator)
        hint("模拟器不支持连接开发者服务")
        return nil
        #else
        do {
            let hub = try DeviceHubPhoneConnection(
                tunnel: tunnel,
                loopbackMode: { [weak self] in
                    switch self?.tunnelMode ?? .autoCompatibleProxy {
                    case .autoCompatibleProxy: .auto
                    case .externalProxyRules: .externalProxyRoute
                    case .builtinTunnel: .embeddedTunnel
                    }
                }
            )
            hub.onStateChange = { [weak self] state in self?.apply(phoneState: state) }
            hub.onStatusDetail = { [weak self] step in self?.apply(phoneStepDetail: step) }
            hub.onRunnerStateChange = { [weak self] runnerState in self?.apply(runnerState: runnerState) }
            hub.onHIDCommandSent = { [weak self] in self?.schedulePostHIDAudioRecovery() }
            deviceHub = hub
            if controlEngine == .esp32HardwareBridge {
                phoneDriver = bleHIDDriver
            } else if phoneDriver == nil {
                phoneDriver = hub
            }
            return hub
        } catch {
            let ns = error as NSError
            phoneLink = KairosPhoneLinkStatus(
                stage: .needsAction,
                detail: "设备服务初始化失败：\(error.localizedDescription)",
                diagnosticDetail: "\(ns.domain) (\(ns.code)): \(ns.localizedDescription)"
            )
            return nil
        }
        #endif
    }

    private func schedulePostHIDAudioRecovery() {
        postHIDAudioRecoveryTask?.cancel()
        postHIDAudioRecoveryTask = Task { @MainActor [weak self] in
            // Slightly longer than DeviceHub's 4.5s on-demand HID-auth idle teardown.
            try? await Task.sleep(for: .milliseconds(5000))
            guard !Task.isCancelled, let self, self.sessionActive else { return }
            self.skydiveTransport?.notifyHIDBurstCompleted()
        }
    }

    private func apply(phoneStepDetail step: String) {
        switch phoneLink.stage {
        case .connecting, .pairing:
            phoneLink = KairosPhoneLinkStatus(
                stage: phoneLink.stage,
                detail: step,
                pairingCode: phoneLink.pairingCode,
                diagnosticDetail: nil
            )
        default:
            break
        }
    }

    private func apply(runnerState: XCTestRunnerState) {
        guard phoneLink.stage == .ready else { return }
        let detail: String
        let diag: String?
        switch runnerState {
        case .ready:
            detail = "开发者服务与 XCTest Runner 已就绪：支持双屏触控、拖拽与原生中文输入"
            diag = nil
        case .launching:
            detail = "开发者服务已连接 · 正在拉起机内 KairosRunner…"
            diag = nil
        case .notInstalled:
            detail = "开发者服务已连接，但未检测到 KairosRunner：请安装 KairosRunner 包以启用触控"
            diag = deviceHub?.lastRunnerErrorDetail
        case .failed(let reason):
            detail = "开发者服务已连接，XCTest Runner 异常：\(reason)"
            diag = deviceHub?.lastRunnerErrorDetail ?? reason
        case .idle:
            detail = "开发者服务已就绪 · XCTest Runner 待命（开始对话时自动启用）"
            diag = nil
        }
        phoneLink = KairosPhoneLinkStatus(
            stage: .ready,
            detail: detail,
            pairingCode: phoneLink.pairingCode,
            diagnosticDetail: diag,
            runnerStatusSummary: runnerState.summary
        )
    }

    private func apply(phoneState state: PhoneConnectionState) {
        switch state {
        case .idle:
            phoneLink = .idle
            isConnected = false
            autoConnect.markFailedOrEnded()
        case .startingTunnel:
            let externalRoute = tunnelMode == .externalProxyRules
                || (tunnelMode == .autoCompatibleProxy && SystemVPNDetector().isOtherVPNActive())
            phoneLink = KairosPhoneLinkStatus(
                stage: .connecting,
                detail: externalRoute
                    ? "正在通过外部代理检查 10.7.0.1 回环路由（不启动内置 VPN）…"
                    : "1/5 正在启动本机回环隧道（首次需允许添加 VPN 配置）…"
            )
        case .connecting, .checkingReadiness:
            phoneLink = KairosPhoneLinkStatus(stage: .connecting, detail: "正在连接这台 iPhone 的开发者服务…")
        case .pairingRequired:
            autoConnect.markFailedOrEnded()
            phoneLink = KairosPhoneLinkStatus(stage: .pairingRequired,
                                              detail: "首次使用需要配对：点「配对这台 iPhone」，再到 设置 ▸ 隐私与安全性 ▸ 开发者模式 中选择 Kairos 并输入 6 位配对码")
        case .pairing(let code):
            phoneLink = KairosPhoneLinkStatus(
                stage: .pairing,
                detail: code == nil
                    ? "隧道已就绪 · 正在启动本机配对广播，等待生成 6 位配对码…"
                    : "打开 设置 ▸ 隐私与安全性 ▸ 开发者模式，选择 Kairos，输入下面的配对码后尽快返回",
                pairingCode: code.map(Self.groupedCode)
            )
        case .chooseDevice(let devices):
            // Kairos drives the phone it runs on; with several saved pairings take the first.
            phoneLink = KairosPhoneLinkStatus(stage: .connecting, detail: "正在选择已配对的设备…")
            if let first = devices.first, let hub = deviceHub { Task { try? await hub.connect(deviceID: first.id) } }
        case .ready:
            let wasAuto = autoConnect.inFlight
            autoConnect.markConnected()
            let runnerSummary = deviceHub?.runnerState.summary
            phoneLink = KairosPhoneLinkStatus(
                stage: .ready,
                detail: deviceHub?.runnerState.isReady == true
                    ? "开发者服务与 XCTest Runner 已就绪：支持双屏触控、拖拽与原生中文输入"
                    : "开发者服务已就绪 · XCTest Runner 待命（开始对话时自动启用）",
                runnerStatusSummary: runnerSummary
            )
            isConnected = true
            if wasAuto {
                KairosLog.info(.device, source: "Coordinator", "autoConnect succeeded", metadata: [
                    "tunnelMode": tunnelMode.rawValue
                ])
            }
        case .needsAction(let issue):
            let wasAuto = autoConnect.inFlight
            autoConnect.markFailedOrEnded()
            phoneLink = KairosPhoneLinkStatus(
                stage: .needsAction,
                detail: Self.message(for: issue),
                diagnosticDetail: deviceHub?.lastErrorDetail
            )
            isConnected = false
            if wasAuto {
                KairosLog.warn(.device, source: "Coordinator", "autoConnect needsAction: \(issue)", metadata: [
                    "tunnelMode": tunnelMode.rawValue,
                    "detail": deviceHub?.lastErrorDetail ?? ""
                ])
            }
        case .stopping:
            phoneLink = KairosPhoneLinkStatus(stage: .stopping, detail: "正在断开…")
            isConnected = false
        }
    }

    /// "123456" -> "123 456" for reading aloud / typing in Settings.
    static func groupedCode(_ code: String) -> String {
        let digits = code.filter(\.isNumber)
        guard digits.count == 6 else { return code }
        return "\(digits.prefix(3)) \(digits.suffix(3))"
    }

    static func message(for issue: PhoneSetupIssue) -> String {
        switch issue {
        case .tunnel: "请允许 Kairos 的 VPN 配置后重试"
        case .externalProxyRouteMissing: "未检测到 10.7.0.1 回环路由（已跳过内置 VPN，不会断开小火箭）。请打开 Shadowrocket → 设置 → 其他 → 开启 Include Route 10.7.0.1/32，重连小火箭后再试。"
        case .pairing: "请重新配对：设置 ▸ 隐私与安全性 ▸ 开发者模式"
        case .developerMode: "请在 设置 ▸ 隐私与安全性 中开启开发者模式并按提示重启"
        case .unlockPhone: "请解锁 iPhone 后重试"
        case .prepareServices: "这台 iPhone 的开发者服务尚未准备好，请先用电脑上的 Xcode 准备一次"
        case .localNetwork: "请在 设置 ▸ Kairos 中允许本地网络"
        case .unreachable: "设备不可达：请保持屏幕常亮、Wi-Fi 开启；如正使用小火箭，请确认「设置 → 其他」已开启 Include Route 10.7.0.1/32 并重连。"
        case .anotherSession: "另一个设备控制会话正在占用，请关闭后重试"
        case .incompatibleRuntime: "当前运行时与这台 iPhone 的 iOS 版本不兼容"
        case .screenUnavailable: "暂时拿不到最新截图，请唤醒屏幕后重连"
        case .inputUnavailable: "已连上屏幕，但触控尚未就绪，请重新连接"
        case .portraitRequired: "请保持竖屏"
        case .connectionLost: "会话已断开，请重新连接"
        case .invalidSelection: "请从已配对的设备中选择"
        case .failed: "连接失败，请重试"
        }
    }

    /// Live DeviceHub frames go straight to the Skydive screen track (~7 fps, unchanged frames skipped).
    private func startScreenPump(into transport: SkydiveWebRTCTransport) {
        screenPump?.cancel()
        screenPump = Task { [weak self, weak transport] in
            var last = Date.distantPast
            var lastSize: (Int, Int) = (0, 0)
            while !Task.isCancelled {
                try? await Task.sleep(for: .milliseconds(150))
                guard let self, self.sessionActive, let transport, transport.isChannelOpen,
                      let frame = self.deviceHub?.latestImage, frame.receivedAt > last else { continue }
                last = frame.receivedAt
                let w = frame.image.width, h = frame.image.height
                if w > 1, h > 1, (w, h) != lastSize {
                    lastSize = (w, h)
                    await self.liveModel?.syncViewport(observationWidth: w, observationHeight: h)
                }
                await transport.pushScreen(frame.image, at: frame.receivedAt)
                self.pip.updateScreenshot(frame.image)
            }
        }
    }

    // MARK: Session lifecycle

    private func startSession() async {
        guard !sessionActive else { return }
        sessionActive = true
        sessionTotalCostUSD = 0
        KairosLog.info(.loop, source: "Coordinator", "Starting session", metadata: [
            "brain": selectedBrainID.rawValue,
            "phoneReady": "\(phoneLink.isReady)",
            "chatGPTSignedIn": "\(account.signedIn)"
        ])
        await applyTTSMode()
        await prepareLoopback()
        switch controlEngine {
        case .xctestRunner:
            deviceHub?.prewarmRunnerForSession()
        case .esp32HardwareBridge:
            phoneDriver = bleHIDDriver
            if !bleHIDState.isReady && !bleHIDState.isBusy {
                bleHIDDriver.scanAndConnect()
            }
        }
        if loop == nil { buildLoop() }
        if usesExternalWebRTCMic {
            // Mutually exclusive with SFSpeechRecognizer: WebRTC owns the mic in ChatGPT Skydive mode.
            listener.stop()
            audioLevel = 0
            guard account.signedIn else {
                sessionActive = false
                let msg = "请先在抽屉里登录 ChatGPT"
                KairosLog.error(.brain, source: "Coordinator", "Cannot start Skydive: not signed in")
                setPhase(.error(message: msg))
                return
            }
            guard await AVAudioApplication.requestRecordPermission() else {
                sessionActive = false
                let msg = KairosSpeechListener.Failure.microphoneDenied.localizedDescription
                KairosLog.error(.audio, source: "Coordinator", "Microphone permission denied")
                setPhase(.error(message: msg))
                return
            }
            setPhase(.acting(summary: "正在连接 Skydive…"))
            island.start(KairosLiveActivityController.contentState(for: .acting(summary: "正在连接 Skydive…"), brainName: selectedBrain.displayName, heard: ""))
            connectingWebRTC = true
            defer { connectingWebRTC = false }
            if skydiveTransport?.isChannelOpen == true {
                skydiveTransport?.resumeAudioSession()
            }
            skydiveTransport?.setMicrophoneEnabled(!isMuted)
            let ok = await connectWebRTCBrainIfNeeded()
            guard ok, sessionActive else { return }
            if let frame = deviceHub?.latestImage, let transport = skydiveTransport {
                await transport.pushScreen(frame.image, at: frame.receivedAt)
                self.pip.updateScreenshot(frame.image)
            }
            setPhase(.listening)
            activatePiPForSession()
            hint("Skydive 已连通，请说话")
        } else {
            do {
                try await audioSession.activateDefaultPlayAndRecord()
                KairosLog.info(.audio, source: "Coordinator", "AVAudioSession playAndRecord (Mode.default) activated")
            } catch {
                KairosLog.warn(.audio, source: "Coordinator", "AVAudioSession activation warning: \(error.localizedDescription)")
            }
            do {
                try await listener.start()
                mixer = PCMBypassMixer(targetRate: listener.sampleRate)
                setPhase(.listening)
                activatePiPForSession()
                island.start(KairosLiveActivityController.contentState(for: .listening, brainName: selectedBrain.displayName, heard: ""))
                hint("会话已启动")
            } catch {
                sessionActive = false
                KairosLog.error(.audio, source: "Coordinator", "SpeechListener start failed: \(error.localizedDescription)")
                setPhase(.error(message: error.localizedDescription))
            }
        }
    }

    @discardableResult
    private func connectWebRTCBrainIfNeeded() async -> Bool {
        guard usesExternalWebRTCMic, let liveModel else { return false }
        let size = deviceHub?.currentScreenSize ?? PhoneScreenSize(width: 720, height: 1560)
        do {
            try await liveModel.connectIfNeeded(viewportWidth: size.width, viewportHeight: size.height)
            skydiveTransport?.setMicrophoneEnabled(!isMuted)
            return true
        } catch {
            KairosLog.error(.webrtc, source: "Coordinator", "WebRTC connect failed: \(error.localizedDescription)")
            if sessionActive {
                sessionActive = false
                audioLevel = 0
                setPhase(.error(message: error.localizedDescription))
            }
            return false
        }
    }

    private func pauseSession() {
        sessionActive = false
        deviceHub?.stopRunnerSession()
        listener.stop()
        skydiveTransport?.suspendAudioSession()
        if !usesExternalWebRTCMic {
            try? audioSessionDeactivate()
        }
        Task { await loop?.stop(); await tts.stop() }
        listener.stopPlayback()
        finishRecording()
        pip.stop()
        audioLevel = 0
        setPhase(.paused)
        hint("已暂停")
    }

    private func buildLoop() {
        let model = makeModel(for: selectedBrainID)
        let loop = AgentLoop(phone: phone, model: model, config: AgentLoopConfig(settling: PixelDiffScreenSettling()))
        self.loop = loop
        pumps.append(Task { [weak self] in
            for await status in loop.statuses { self?.apply(status) }
        })
        pumps.append(Task { [weak self] in
            for await metrics in loop.metrics { await self?.record(metrics) }
        })
    }

    private func makeModel(for id: KairosBrainID) -> any ActionModel {
        screenPump?.cancel()
        screenPump = nil
        pip.stop()
        skydiveTransport = nil
        let side: @Sendable (LiveBrainSideEvent) -> Void = { [weak self] event in
            Task { @MainActor in self?.handle(event) }
        }
        let brain: any LiveBrainProtocol
        switch id {
        case .macMiniLocal:
            liveModel = nil
            return LocalQwenVLBrain(config: LocalQwenVLConfig(endpointURL: localEndpoint), secretProvider: secrets)
        case .chatgptSkydive:
            let transport = SkydiveWebRTCTransport(account: account)
            transport.setMicrophoneEnabled(!isMuted)
            transport.onAudioLevel = { [weak self] level in
                guard let self, self.sessionActive, self.usesExternalWebRTCMic else { return }
                self.audioLevel = self.isMuted ? 0 : level
            }
            transport.onStateError = { [weak self] reason in
                guard let self, self.sessionActive, self.usesExternalWebRTCMic else { return }
                KairosLog.error(.webrtc, source: "Coordinator", "Skydive transport error: \(reason)")
                self.tearDownAfterDisconnect(message: reason)
            }
            skydiveTransport = transport
            startScreenPump(into: transport)
            brain = ChatGPTSkydiveBrain(transport: transport,
                                        secretProvider: ChatGPTSecretProvider(vault: ChatGPTSessionVault(), fallback: secrets))
        case .aliyunQwenOmni:
            brain = QwenOmniRealtimeBrain(secretProvider: secrets)
        case .geminiLiveDuplex:
            brain = GeminiLiveDuplexBrain(quotaLedger: geminiLedger, secretProvider: secrets)
        }
        let model = LiveBrainActionModel(brain: brain, sideEvents: side)
        liveModel = model
        return model
    }

    /// Mac mini endpoint, configured per device (never a private address in source).
    private var localEndpoint: URL {
        defaults.string(forKey: Keys.localEndpoint).flatMap(URL.init(string:)) ?? LocalQwenVLConfig().endpointURL
    }

    private func prepareLoopback() async {
        loopback.mode = switch tunnelMode {
        case .autoCompatibleProxy: .auto
        case .externalProxyRules: .externalProxyRoute
        case .builtinTunnel: .embeddedTunnel
        }
        let egress: ModelEgress = switch selectedBrainID {
        case .chatgptSkydive, .geminiLiveDuplex: .needsProxy
        case .aliyunQwenOmni, .macMiniLocal: .domesticDirect
        }
        do {
            let decision = try await loopback.activate(for: egress)
            switch decision.outcome {
            case .ready:
                isConnected = decision.serviceReachable
                if !decision.serviceReachable { hint("回环已就绪，等待设备服务") }
            case .unavailable(let reason):
                isConnected = false
                hint(reason.errorDescription ?? reason.rawValue)
            }
        } catch {
            isConnected = false
            hint(error.localizedDescription)
        }
    }

    // MARK: Listener wiring

    private func wireListener() {
        listener.isSuppressed = { [weak self] in
            guard let self else { return true }
            return self.isMuted || self.tapSuppressedUntil > Date()
        }
        listener.onLevel = { [weak self] level in self?.audioLevel = level }
        listener.onVoiceActivity = { [weak self] in
            guard let self, let loop = self.loop else { return }
            Task { await loop.notifyVoiceActivityStarted() }
            // Barge-in: the user talking over Kairos stops Kairos talking.
            self.listener.stopPlayback()
            Task { await self.tts.stop() }
        }
        listener.onPartial = { [weak self] text in
            guard let self, let loop = self.loop else { return }
            self.lastHeard = text
            Task { await loop.handle(partial: text) }
        }
        listener.onUtterance = { [weak self] text in
            guard let self, let loop = self.loop else { return }
            self.lastHeard = text
            Task { await loop.handle(utterance: text) }
            if self.audioInputMode == .pushToTalk { self.pauseSession() }
        }
        listener.onPCM = { [weak self] buffer in
            Task { @MainActor in self?.recordAudio(buffer) }
        }
        phone.onTouch = { [weak self] in
            // 300 ms after a simulated tap the mic ignores the taptic click.
            self?.tapSuppressedUntil = Date().addingTimeInterval(0.3)
            Task { await self?.audioSession.notifyScreenTap() }
        }
        phone.onFrame = { [weak self] image, time in
            self?.pip.updateScreenshot(image)
            self?.recordFrame(image, at: time)
        }
    }

    private var tapSuppressedUntil = Date.distantPast

    // MARK: Loop status -> UI + island + voice

    private func apply(_ status: AgentStatus) {
        guard sessionActive else { return }
        let detail = status.detail
        switch status.phase {
        case .listening:
            if connectingWebRTC { return }
            setPhase(.listening)
        case .thinking:
            setPhase(.thinking)
        case .acting:
            setPhase(.acting(summary: Self.localized(status.label)))
            if status.label == "Answering" { speakReply(detail) }
        case .confirming:
            setPhase(.confirming(actionSummary: detail.isEmpty ? "高危操作" : detail,
                                 countdown: Int((status.countdown ?? 0).rounded(.up))))
        case .done:
            if detail.isEmpty, usesExternalWebRTCMic {
                setPhase(.listening)
            } else {
                let label = Self.localized(status.label)
                setPhase(.acting(summary: detail.isEmpty ? label : "\(label) · \(detail)"))
                if status.label == "Done" { speakReply(detail) }
            }
        case .error:
            setPhase(.error(message: detail.isEmpty ? Self.localized(status.label) : detail))
        }
    }

    private func setPhase(_ phase: KairosSessionPhase) {
        if phase != sessionPhase {
            let level: KairosLogLevel = if case .error = phase { .error } else { .info }
            KairosLogStore.shared.append(
                category: level == .error ? .error : .loop,
                level: level,
                source: "Coordinator",
                message: "Phase -> \(phase.statusLine)"
            )
        }
        withAnimation(KairosMotion.calmTransition) { sessionPhase = phase }
        let heard: String = if case .confirming = phase { "" } else { lastHeard }
        island.update(KairosLiveActivityController.contentState(for: phase, brainName: selectedBrain.displayName, heard: heard))
        if sessionActive && isPiPAnnotationEnabled {
            let body = lastAnnotationText.isEmpty ? phase.statusLine : lastAnnotationText
            pip.update(
                state: PiPAnnotationState(
                    statusBadge: "Kairos · \(phase.statusLine)",
                    text: body,
                    highlightRegion: lastHighlightRegion,
                    isUrgent: phase.isConfirming || lastAnnotationUrgent,
                    footerText: selectedBrain.displayName
                ),
                screenshot: deviceHub?.latestImage?.image
            )
        }
    }

    private func activatePiPForSession() {
        guard isPiPAnnotationEnabled else { return }
        lastHighlightRegion = nil
        lastAnnotationText = ""
        lastAnnotationBadge = "Kairos · 聆听中"
        lastAnnotationUrgent = false
        pip.setEnabled(true)
        pip.activate(
            state: PiPAnnotationState(
                statusBadge: "Kairos · 聆听中",
                text: "已连通，退到后台可悬浮显示实时标注与红框",
                highlightRegion: nil,
                isUrgent: false,
                footerText: selectedBrain.displayName
            ),
            screenshot: deviceHub?.latestImage?.image
        )
    }

    /// Native voice is spoken by the realtime brain itself; on-device / Fish Audio speak the text.
    /// The local VLM has no voice, so "native" falls back to on-device speech for it.
    private func speakReply(_ text: String) {
        let trimmed = text.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty, trimmed != lastSpoken else { return }
        lastSpoken = trimmed
        let needsTTS = voiceEngine != .native || liveModel == nil
        guard needsTTS else { return }
        Task {
            if voiceEngine == .native { await tts.setMode(.onDeviceTTS(rate: .fast)) }
            await tts.speak(trimmed)
            if voiceEngine == .native { await applyTTSMode() }
        }
    }

    private func applyTTSMode() async {
        let rate = Self.speechRate(localTTSSpeechRate)
        let mode: KairosTTSMode = switch voiceEngine {
        case .native: .nativeRealtimeAudio
        case .localTTS: .onDeviceTTS(rate: rate)
        case .fishAudio: .fishAudio(config: FishAudioConfig(fullSentenceBuffering: fishAudioSentenceBuffering), fallbackRate: rate)
        }
        await tts.setMode(mode)
    }

    /// The slider is continuous; the on-device engine has three tuned speeds.
    static func speechRate(_ value: Double) -> OnDeviceSpeechRate {
        OnDeviceSpeechRate.allCases.min { abs($0.rawValue - value) < abs($1.rawValue - value) } ?? .fast
    }

    // MARK: Brain side events -> ledger / audio

    private func handle(_ event: LiveBrainSideEvent) {
        switch event {
        case .usage(let tokens, let costCNY):
            turnCostCNY += costCNY
            turnTokens.textInput += tokens.textInput
            turnTokens.textOutput += tokens.textOutput
            turnTokens.imageInput += tokens.imageInput
            turnTokens.audioInput += tokens.audioInput
            turnTokens.audioOutput += tokens.audioOutput
            addCost(costCNY * Self.usdPerCNY, tokens: tokens, audioSeconds: 0)
            if selectedBrainID == .geminiLiveDuplex { Task { await refreshQuotaDisplay() } }
        case .audio(let pcm, let rate):
            guard voiceEngine == .native, sessionActive, !isMuted else { return }
            listener.play(pcm16: pcm, sampleRate: rate)
            if isCurrentlyRecordingScreen { mixer.pushAI(pcm16: pcm, sampleRate: Double(rate)) }
        case .text:
            break
        case .annotation(let text, let kind):
            KairosLog.info(.brain, source: "Coordinator", "Annotation (\(kind.rawValue)): \(text)")
            lastHeard = text
            lastAnnotationText = text
            lastAnnotationUrgent = kind.needsAlertBanner
            let badge: String = switch kind {
            case .label: "Kairos · 标注"
            case .reply: "Kairos · 回复"
            case .help: "Kairos · 需要协助"
            case .done: "Kairos · 已完成"
            }
            lastAnnotationBadge = badge
            guard sessionActive else { return }
            let duration: Double = kind.needsAlertBanner ? 6.0 : 3.0
            hint(text, duration: duration)
            if isPiPAnnotationEnabled {
                pip.update(
                    state: PiPAnnotationState(
                        statusBadge: badge,
                        text: text,
                        highlightRegion: lastHighlightRegion,
                        isUrgent: kind.needsAlertBanner,
                        footerText: selectedBrain.displayName
                    ),
                    screenshot: deviceHub?.latestImage?.image
                )
            }
            if !sessionPhase.isConfirming {
                island.pushAnnotation(
                    text: text,
                    kind: kind,
                    phase: sessionPhase,
                    brainName: selectedBrain.displayName
                )
            }
        case .screenHighlight(let region, let label):
            guard sessionActive else { return }
            let pipRegion = PiPHighlightRegion(
                x: region.x,
                y: region.y,
                width: region.width,
                height: region.height
            )
            lastHighlightRegion = pipRegion
            if let label, !label.isEmpty {
                lastAnnotationText = label
                lastHeard = label
            }
            // 1) Virtual HID pointer highlight (gracefully no-ops if unavailable)
            if region.isPoint {
                deviceHub?.movePointer(normalizedX: region.centerX, normalizedY: region.centerY)
            } else {
                deviceHub?.highlightPointer(
                    normalizedX: region.x,
                    normalizedY: region.y,
                    normalizedWidth: region.width,
                    normalizedHeight: region.height
                )
            }
            // 2) PiP local red-box crop + Chinese text overlay
            if isPiPAnnotationEnabled {
                let text = (label?.isEmpty == false ? label! : nil)
                    ?? (lastAnnotationText.isEmpty ? sessionPhase.statusLine : lastAnnotationText)
                pip.update(
                    state: PiPAnnotationState(
                        statusBadge: label != nil ? "Kairos · 指示区域" : lastAnnotationBadge,
                        text: text,
                        highlightRegion: pipRegion,
                        isUrgent: true,
                        footerText: selectedBrain.displayName
                    ),
                    screenshot: deviceHub?.latestImage?.image
                )
            }
            // 3) Live Activity update if a label accompanied the highlight
            if let label, !label.isEmpty, !sessionPhase.isConfirming {
                island.pushAnnotation(
                    text: label,
                    kind: .label,
                    phase: sessionPhase,
                    brainName: selectedBrain.displayName
                )
            }
        case .unsolicitedAction:
            if sessionActive, usesExternalWebRTCMic, let loop {
                Task { await loop.handle(utterance: "语音指令") }
            }
        case .disconnected(let reason):
            KairosLog.error(.brain, source: "Coordinator", "Brain disconnected: \(reason)")
            if sessionActive {
                tearDownAfterDisconnect(message: "连接断开：\(reason)")
            }
        case .error(let message):
            if usesExternalWebRTCMic {
                // Non-fatal Skydive DataChannel / command error: keep the WebRTC session alive.
                KairosLog.warn(.brain, source: "Coordinator", "Non-fatal Skydive error: \(message)")
            } else {
                KairosLog.error(.brain, source: "Coordinator", "Brain error: \(message)")
                if sessionActive {
                    setPhase(.error(message: message))
                }
            }
        }
    }

    /// Fully tears down the active brain/loop/transport on fatal disconnect so no zombie WebRTC
    /// session remains in the background and the next Start builds a fresh session cleanly.
    private func tearDownAfterDisconnect(message: String) {
        sessionActive = false
        deviceHub?.stopRunnerSession()
        audioLevel = 0
        let activeLoop = loop
        let live = liveModel
        loop = nil
        liveModel = nil
        skydiveTransport = nil
        pumps.forEach { $0.cancel() }
        pumps.removeAll()
        screenPump?.cancel()
        screenPump = nil
        pip.stop()
        Task {
            await activeLoop?.stop()
            await live?.shutdown()
        }
        setPhase(.error(message: message))
    }

    private func addCost(_ usd: Double, tokens: ModalityTokens, audioSeconds: Double) {
        guard usd > 0 || tokens.totalTokens > 0 else { return }
        sessionTotalCostUSD += usd
        todayTotalCostUSD += usd
        defaults.set(todayTotalCostUSD, forKey: Keys.todayCost(Self.dayStamp()))
        let entry = KairosCostLedgerEntry(brainID: selectedBrainID, brainName: selectedBrain.displayName,
                                          inputTokens: tokens.textInput + tokens.imageInput + tokens.audioInput,
                                          outputTokens: tokens.textOutput + tokens.audioOutput,
                                          audioSeconds: audioSeconds, costUSD: usd)
        recentCostEntries.insert(entry, at: 0)
        if recentCostEntries.count > 50 { recentCostEntries.removeLast() }
    }

    private func record(_ metrics: TaskMetrics) async {
        turn += 1
        let timing = metrics.modelTimings.first
        let record = DiagnosticsTurnRecord(
            sessionID: sessionID, brain: Self.providerID(selectedBrainID), turn: turn,
            latencyMs: LatencyMetrics(capture: 0, ttft: timing?.firstTokenMs ?? 0,
                                      exec: (metrics.firstActionPerformedAfter ?? 0) * 1000),
            tokens: turnTokens, contextFramesKept: metrics.modelCalls,
            costCNYEst: turnCostCNY, actions: ["\(metrics.actions) actions", "\(metrics.modelCalls) model calls"])
        diagnosticRecords.append(record)
        await diagnostics.record(record)
        turnCostCNY = 0
        turnTokens = ModalityTokens()
    }

    private func refreshQuotaDisplay() async {
        let snapshot = await geminiLedger.snapshot()
        let hasGeminiKey = secrets.value(forSlot: "gemini").map { !$0.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty } ?? false
        if !hasGeminiKey {
            geminiKeyStatus = .unconfigured
        }
        brains = KairosBrainOption.defaultCatalog.map { option in
            switch option.id {
            case .chatgptSkydive:
                if account.signedIn, let quota = chatGPTUsageQuota {
                    return KairosBrainOption(
                        id: option.id,
                        displayName: option.displayName,
                        shortSubtitle: option.shortSubtitle,
                        badge: option.badge,
                        isDefaultRecommended: option.isDefaultRecommended,
                        quota: KairosBrainQuota(
                            label: "周剩余",
                            formattedSummary: "\(quota.weeklyRemainingPercent)%",
                            progress: quota.progress,
                            isLow: quota.isLow
                        ),
                        isLocalFree: option.isLocalFree
                    )
                }
                return option
            case .geminiLiveDuplex:
                guard hasGeminiKey else {
                    return KairosBrainOption(
                        id: option.id,
                        displayName: option.displayName,
                        shortSubtitle: option.shortSubtitle,
                        badge: "实时",
                        isDefaultRecommended: option.isDefaultRecommended,
                        quota: KairosBrainQuota(
                            label: "状态",
                            formattedSummary: "未配置 Key",
                            progress: nil,
                            isLow: false
                        ),
                        isLocalFree: option.isLocalFree
                    )
                }
                let spendText: String
                if snapshot.totalTokens > 0 {
                    let tokLabel = snapshot.totalTokens >= 1000
                        ? String(format: "%.1fk tok", Double(snapshot.totalTokens) / 1000.0)
                        : "\(snapshot.totalTokens) tok"
                    spendText = String(format: "$%.3f · %@", snapshot.usedUSD, tokLabel)
                } else if snapshot.usedUSD > 0 {
                    spendText = String(format: "$%.3f", snapshot.usedUSD)
                } else {
                    spendText = geminiKeyStatus.badgeLabel
                }
                let isLow: Bool = {
                    if case .rateLimited = geminiKeyStatus { return true }
                    if case .invalidKey = geminiKeyStatus { return true }
                    return false
                }()
                return KairosBrainOption(
                    id: option.id,
                    displayName: option.displayName,
                    shortSubtitle: option.shortSubtitle,
                    badge: geminiKeyStatus.badgeLabel,
                    isDefaultRecommended: option.isDefaultRecommended,
                    quota: KairosBrainQuota(
                        label: snapshot.usedUSD > 0 || snapshot.totalTokens > 0 ? "累计消耗" : "状态",
                        formattedSummary: spendText,
                        progress: nil,
                        isLow: isLow
                    ),
                    isLocalFree: option.isLocalFree
                )
            default:
                return option
            }
        }
    }

    static func providerID(_ id: KairosBrainID) -> BrainProviderID {
        switch id {
        case .chatgptSkydive: .chatgptSkydive
        case .aliyunQwenOmni: .qwenOmniRealtime
        case .geminiLiveDuplex: .geminiLiveDuplex
        case .macMiniLocal: .localQwenVL
        }
    }

    // MARK: Screen recording (bypass mix)

    private func recordFrame(_ image: CGImage, at time: Date) {
        guard isAutoScreenRecordingEnabled, sessionActive else { return }
        let renderer = renderer, recorder = recorder
        let sampleRate = listener.sampleRate
        let starting = recordingStartedAt == nil && !recordingStarting
        if starting { recordingStarting = true }
        Task {
            guard let prepared = await renderer.prepare(image, time: time, compareWith: nil) else { return }
            if starting {
                do {
                    try await recorder.startRecording(videoWidth: prepared.width, videoHeight: prepared.height,
                                                      audioSampleRate: sampleRate)
                    recordingStartedAt = time
                    isCurrentlyRecordingScreen = true
                } catch {
                    hint(error.localizedDescription)
                }
                recordingStarting = false
            }
            guard let start = recordingStartedAt else { return }
            let pts = CMTime(seconds: time.timeIntervalSince(start), preferredTimescale: 600)
            _ = await recorder.appendVideoFrame(prepared.buffer, presentationTime: pts)
        }
    }

    private func recordAudio(_ buffer: RecordedPCMBuffer) {
        guard let start = recordingStartedAt else { return }
        let mixed = mixer.mix(mic: buffer.pcm16Data)
        let pts = CMTime(seconds: Date().timeIntervalSince(start), preferredTimescale: 48_000)
        let out = RecordedPCMBuffer(pcm16Data: mixed, sampleRate: buffer.sampleRate, presentationTime: pts)
        Task { _ = await recorder.appendAudioPCM(out) }
    }

    private func finishRecording() {
        guard recordingStartedAt != nil else { return }
        recordingStartedAt = nil
        isCurrentlyRecordingScreen = false
        mixer.reset()
        Task {
            do {
                _ = try await recorder.stopRecording(saveToPhotos: true)
                hint("录屏已存入相册")
            } catch {
                hint(error.localizedDescription)
            }
        }
    }

    // MARK: Live Activity buttons

    private func observeIslandButtons() {
        let center = NotificationCenter.default
        observers.append(center.addObserver(forName: .kairosStopRequested, object: nil, queue: .main) { [weak self] _ in
            MainActor.assumeIsolated { self?.stopSession() }
        })
        observers.append(center.addObserver(forName: .kairosCancelRequested, object: nil, queue: .main) { [weak self] _ in
            MainActor.assumeIsolated { self?.cancelPendingConfirmation() }
        })
    }

    // MARK: Settings, keys, hints

    private enum Keys {
        static let brain = "kairos.brain"
        static let tunnel = "kairos.tunnelMode"
        static let voice = "kairos.voiceEngine"
        static let rate = "kairos.ttsRate"
        static let buffering = "kairos.fishBuffering"
        static let record = "kairos.autoRecord"
        static let pipAnnotation = "kairos.pipAnnotation"
        static let controlEngine = "kairos.controlEngine"
        static let bleHIDOuterScale = "kairos.bleHID.outerScale"
        static let bleHIDInnerScale = "kairos.bleHID.innerScale"
        static let localEndpoint = "kairos.localQwen.endpoint"
        static func todayCost(_ day: String) -> String { "kairos.cost.\(day)" }
    }

    private static func dayStamp(_ date: Date = Date()) -> String {
        let f = DateFormatter()
        f.calendar = Calendar(identifier: .gregorian)
        f.dateFormat = "yyyy-MM-dd"
        return f.string(from: date)
    }

    private func restoreSettings() {
        if let raw = defaults.string(forKey: Keys.brain), let id = KairosBrainID(rawValue: raw) { selectedBrainID = id }
        if let raw = defaults.string(forKey: Keys.tunnel), let mode = KairosTunnelMode(rawValue: raw) { tunnelMode = mode }
        if let raw = defaults.string(forKey: Keys.voice), let engine = KairosVoiceEngine(rawValue: raw) { voiceEngine = engine }
        if defaults.object(forKey: Keys.rate) != nil { localTTSSpeechRate = defaults.double(forKey: Keys.rate) }
        if defaults.object(forKey: Keys.buffering) != nil { fishAudioSentenceBuffering = defaults.bool(forKey: Keys.buffering) }
        isAutoScreenRecordingEnabled = defaults.bool(forKey: Keys.record)
        isPiPAnnotationEnabled = defaults.object(forKey: Keys.pipAnnotation) == nil ? true : defaults.bool(forKey: Keys.pipAnnotation)
        pip.setEnabled(isPiPAnnotationEnabled)
        if let raw = defaults.string(forKey: Keys.controlEngine), let engine = KairosControlEngine(rawValue: raw) {
            controlEngine = engine
        }
        if defaults.object(forKey: Keys.bleHIDOuterScale) != nil {
            bleHIDOuterSensitivity = BLEHIDCalibrationProfile.clampScale(defaults.double(forKey: Keys.bleHIDOuterScale))
        }
        if defaults.object(forKey: Keys.bleHIDInnerScale) != nil {
            bleHIDInnerSensitivity = BLEHIDCalibrationProfile.clampScale(defaults.double(forKey: Keys.bleHIDInnerScale))
        }
        todayTotalCostUSD = defaults.double(forKey: Keys.todayCost(Self.dayStamp()))
    }

    private func refreshKeySlots() {
        apiKeySlots = KeychainSecretStore.slots.map { slot in
            let value = secrets.value(forSlot: slot.id)
            return KairosAPIKeySlot(id: slot.id, providerName: slot.providerName, placeholder: slot.placeholder,
                                    isConfigured: value != nil, maskedPreview: value.map(KeychainSecretStore.mask))
        }
    }

    private func audioSessionDeactivate() throws {
        Task { try? await audioSession.deactivate() }
    }

    private func hint(_ text: String, duration: Double = 1.8) {
        hintTask?.cancel()
        withAnimation(KairosMotion.calmTransition) { transientHint = text }
        hintTask = Task { [weak self] in
            try? await Task.sleep(for: .seconds(duration))
            guard !Task.isCancelled else { return }
            withAnimation(KairosMotion.calmTransition) { self?.transientHint = nil }
        }
    }

    static func localized(_ label: String) -> String {
        let table = [
            "Listening": "聆听中", "Thinking": "思考中", "Tapping": "点击中", "Typing": "输入中",
            "Entering": "确认输入", "Scrolling": "滑动中", "Going Home": "回到主屏幕", "Waiting": "等待中",
            "Confirming": "确认中", "Answering": "回答中", "Done": "已完成", "Stopped": "已停止",
            "Cancelled": "已取消", "Model Error": "模型出错", "Phone Error": "设备出错",
        ]
        if let hit = table[label] { return hit }
        if label.hasPrefix("Opening ") { return "正在打开 \(label.dropFirst("Opening ".count))" }
        return label
    }
}
