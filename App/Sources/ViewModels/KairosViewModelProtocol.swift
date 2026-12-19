import Combine
import Foundation
import KairosBrain
import KairosDriver
import SwiftUI

// MARK: - Session & Orb State

/// Pure data-driven session phases shared across the Home orb, Drawer, and Live Activity.
public enum KairosSessionPhase: Equatable, Sendable {
    case idle
    case listening
    case thinking
    case acting(summary: String)
    case confirming(actionSummary: String, countdown: Int)
    case paused
    case error(message: String)

    /// Restrained single-line status copy shown beneath the floating glass orb.
    public var statusLine: String {
        switch self {
        case .idle:
            return "轻触橙环开始"
        case .listening:
            return "聆听中"
        case .thinking:
            return "思考中"
        case .acting(let summary):
            return summary.isEmpty ? "正在执行" : summary
        case .confirming(let actionSummary, let countdown):
            return "\(actionSummary) · \(countdown)s"
        case .paused:
            return "已暂停"
        case .error(let message):
            return message.isEmpty ? "连接异常" : message
        }
    }

    public var isRunning: Bool {
        switch self {
        case .listening, .thinking, .acting, .confirming:
            return true
        case .idle, .paused, .error:
            return false
        }
    }

    public var isConfirming: Bool {
        if case .confirming = self { return true }
        return false
    }
}

/// Microphone capture behavior toggled via orb gestures.
public enum KairosAudioInputMode: String, CaseIterable, Identifiable, Sendable {
    case continuous
    case pushToTalk

    public var id: String { rawValue }

    public var title: String {
        switch self {
        case .continuous: return "连续收音"
        case .pushToTalk: return "按住收音"
        }
    }
}

// MARK: - Brain Configuration (4 Brains)

public enum KairosBrainID: String, CaseIterable, Identifiable, Codable, Sendable {
    case chatgptSkydive
    case aliyunQwenOmni
    case geminiLiveDuplex
    case macMiniLocal

    public var id: String { rawValue }
}

public struct KairosBrainQuota: Equatable, Sendable {
    public let label: String
    public let formattedSummary: String
    /// Optional 0...1 fill ratio for a restrained 4pt progress bar (`nil` hides the bar).
    public let progress: Double?
    /// True when remaining quota is critically low (<20%), switching bar tint to accent orange.
    public let isLow: Bool

    public init(
        label: String,
        formattedSummary: String,
        progress: Double? = nil,
        isLow: Bool = false
    ) {
        self.label = label
        self.formattedSummary = formattedSummary
        self.progress = progress.map { min(max($0, 0), 1) }
        self.isLow = isLow
    }
}

public struct KairosBrainOption: Identifiable, Equatable, Sendable {
    public let id: KairosBrainID
    public let displayName: String
    public let shortSubtitle: String
    public let badge: String?
    public let isDefaultRecommended: Bool
    public let quota: KairosBrainQuota?
    public let isLocalFree: Bool

    public init(
        id: KairosBrainID,
        displayName: String,
        shortSubtitle: String,
        badge: String? = nil,
        isDefaultRecommended: Bool = false,
        quota: KairosBrainQuota? = nil,
        isLocalFree: Bool = false
    ) {
        self.id = id
        self.displayName = displayName
        self.shortSubtitle = shortSubtitle
        self.badge = badge
        self.isDefaultRecommended = isDefaultRecommended
        self.quota = quota
        self.isLocalFree = isLocalFree
    }

    public static let defaultCatalog: [KairosBrainOption] = [
        KairosBrainOption(
            id: .chatgptSkydive,
            displayName: "ChatGPT Skydive",
            shortSubtitle: "主力实时语音驱动",
            badge: "默认",
            isDefaultRecommended: true
        ),
        KairosBrainOption(
            id: .aliyunQwenOmni,
            displayName: "阿里云 Qwen3.8-Omni",
            shortSubtitle: "中文多模态低延迟",
            badge: "Omni"
        ),
        KairosBrainOption(
            id: .geminiLiveDuplex,
            displayName: "Gemini Live Duplex 1",
            shortSubtitle: "全双工原生视觉流",
            badge: "实时",
            quota: KairosBrainQuota(label: "Key", formattedSummary: "未配置 Key", progress: nil)
        ),
        KairosBrainOption(
            id: .macMiniLocal,
            displayName: "Mac mini Qwen3-VL-2B",
            shortSubtitle: "局域网私有推理",
            badge: "局域网免费",
            isLocalFree: true
        )
    ]
}

// MARK: - Advanced Hidden Controls

/// Dual-channel loopback / networking mode.
public enum KairosTunnelMode: String, CaseIterable, Identifiable, Sendable {
    case autoCompatibleProxy
    case externalProxyRules
    case builtinTunnel

    public var id: String { rawValue }

    public var title: String {
        switch self {
        case .autoCompatibleProxy: return "Auto 兼容代理"
        case .externalProxyRules: return "外部代理规则"
        case .builtinTunnel: return "内置隧道"
        }
    }

    public var subtitle: String {
        switch self {
        case .autoCompatibleProxy: return "自动探测 Surge / Shadowrocket 路由并回环"
        case .externalProxyRules: return "复制分流规则到现有代理工具，零冲突接管"
        case .builtinTunnel: return "启用 Kairos 内置双通道加密隧道"
        }
    }
}

/// Speech output engine selection.
public enum KairosVoiceEngine: String, CaseIterable, Identifiable, Sendable {
    case native
    case localTTS
    case fishAudio

    public var id: String { rawValue }

    public var title: String {
        switch self {
        case .native: return "原生"
        case .localTTS: return "本机 TTS"
        case .fishAudio: return "Fish Audio"
        }
    }

    public var subtitle: String {
        switch self {
        case .native: return "直接播放大模型端到端语音流"
        case .localTTS: return "系统离线合成，零等待、可调语速"
        case .fishAudio: return "拟真音色，开启整句缓冲防止断续卡顿"
        }
    }
}

/// Single entry in the real-time cost ledger.
public struct KairosCostLedgerEntry: Identifiable, Equatable, Codable, Sendable {
    public let id: UUID
    public let timestamp: Date
    public let brainID: KairosBrainID
    public let brainName: String
    public let inputTokens: Int
    public let outputTokens: Int
    public let audioSeconds: Double
    public let costUSD: Double

    public init(
        id: UUID = UUID(),
        timestamp: Date = Date(),
        brainID: KairosBrainID,
        brainName: String,
        inputTokens: Int,
        outputTokens: Int,
        audioSeconds: Double,
        costUSD: Double
    ) {
        self.id = id
        self.timestamp = timestamp
        self.brainID = brainID
        self.brainName = brainName
        self.inputTokens = inputTokens
        self.outputTokens = outputTokens
        self.audioSeconds = audioSeconds
        self.costUSD = costUSD
    }
}

/// Keychain-backed API key slot metadata (raw secret is never retained in UI state).
public struct KairosAPIKeySlot: Identifiable, Equatable, Sendable {
    public let id: String
    public let providerName: String
    public let placeholder: String
    public let isConfigured: Bool
    public let maskedPreview: String?

    public init(
        id: String,
        providerName: String,
        placeholder: String,
        isConfigured: Bool,
        maskedPreview: String? = nil
    ) {
        self.id = id
        self.providerName = providerName
        self.placeholder = placeholder
        self.isConfigured = isConfigured
        self.maskedPreview = maskedPreview
    }
}

// MARK: - Accounts & Real Device Link

/// ChatGPT (Skydive) sign-in state shown in the drawer. Tokens never reach the UI.
public enum KairosChatGPTAccountState: Equatable, Sendable {
    case signedOut
    /// Browser PKCE flow: present this URL in-app; the loopback redirect finishes sign-in.
    case awaitingBrowser(URL)
    /// Device-code flow: approve this code at `deviceApprovalURL`.
    case awaitingDeviceCode(String)
    case signedIn

    public static let deviceApprovalURL = URL(string: "https://auth.openai.com/codex/device")!

    public var summary: String {
        switch self {
        case .signedOut: return "未登录"
        case .awaitingBrowser: return "等待浏览器授权"
        case .awaitingDeviceCode: return "等待设备码批准"
        case .signedIn: return "已登录"
        }
    }
}

/// Active phone touch/keyboard control engine.
public enum KairosControlEngine: String, CaseIterable, Identifiable, Codable, Sendable {
    case xctestRunner
    case esp32HardwareBridge

    public var id: String { rawValue }

    public var title: String {
        switch self {
        case .xctestRunner: return "XCTest Runner"
        case .esp32HardwareBridge: return "ESP32-S3 硬件桥"
        }
    }

    public var badge: String {
        switch self {
        case .xctestRunner: return "纯软件"
        case .esp32HardwareBridge: return "零黑屏"
        }
    }

    public var subtitle: String {
        switch self {
        case .xctestRunner:
            return "机内 UI Testing Runner 直接触控与原生中文输入（默认，无需外接硬件）"
        case .esp32HardwareBridge:
            return "通过蓝牙驱动插在手机上的 ESP32-S3 原生 USB-HID 鼠键，彻底告别自动化黑屏"
        }
    }
}

/// Developer-service link to this iPhone (DeviceHub over the 10.7.0.1 route).
public struct KairosPhoneLinkStatus: Equatable, Sendable {
    public enum Stage: Equatable, Sendable {
        /// The native runtime is not part of this build or this platform (e.g. Simulator).
        case unavailable
        case idle, connecting, pairingRequired, pairing, ready, needsAction, stopping
    }

    public let stage: Stage
    public let detail: String
    /// The 6-digit code to type in Settings ▸ Privacy & Security ▸ Developer Mode.
    public let pairingCode: String?
    /// Exact stage trace or NSError domain/code detail surfaced directly to the user.
    public let diagnosticDetail: String?
    /// Live status of the on-device `KairosRunner` (`dvt/xctest` UI Testing Runner).
    public let runnerStatusSummary: String?

    public init(
        stage: Stage,
        detail: String,
        pairingCode: String? = nil,
        diagnosticDetail: String? = nil,
        runnerStatusSummary: String? = nil
    ) {
        self.stage = stage
        self.detail = detail
        self.pairingCode = pairingCode
        self.diagnosticDetail = diagnosticDetail
        self.runnerStatusSummary = runnerStatusSummary
    }

    public var isReady: Bool { stage == .ready }
    public var canPair: Bool { [.idle, .pairingRequired, .needsAction].contains(stage) }
    public var canConnect: Bool { [.idle, .needsAction].contains(stage) }
    public var canDisconnect: Bool { [.connecting, .pairing, .ready, .pairingRequired].contains(stage) }

    public var summary: String {
        switch stage {
        case .unavailable: return "未接入"
        case .idle: return "未连接"
        case .connecting: return "连接中"
        case .pairingRequired: return "需要配对"
        case .pairing: return pairingCode ?? "配对中"
        case .ready: return runnerStatusSummary ?? "已连接"
        case .needsAction: return "需要处理"
        case .stopping: return "断开中"
        }
    }

    public static let idle = KairosPhoneLinkStatus(stage: .idle, detail: "通过开发者模式配对后，Kairos 可直接截屏并操控这台 iPhone")
}

// MARK: - ViewModel Protocol (Wave 2 Binding Contract)

/// Pure data-driven contract for Wave 2 (`KairosBrain` / `KairosLoop` / `KairosDriver` / `KairosSpeech`).
@MainActor
public protocol KairosViewModelProtocol: ObservableObject {
    // Live session state
    var sessionPhase: KairosSessionPhase { get }
    var isConnected: Bool { get }
    var isMuted: Bool { get }
    var audioInputMode: KairosAudioInputMode { get }
    /// Normalized microphone / speech energy in [0, 1] driving subtle glass ripples.
    var audioLevel: Float { get }
    /// Brief transient toast inside the home canvas (e.g. "已静音", "切换至按住收音").
    var transientHint: String? { get }

    // Brains
    var brains: [KairosBrainOption] { get }
    var selectedBrainID: KairosBrainID { get }

    // Loopback / Tunnel
    var tunnelMode: KairosTunnelMode { get }
    var externalProxyRuleSnippet: String { get }

    // Voice output
    var voiceEngine: KairosVoiceEngine { get }
    /// Valid range 0.75...1.50
    var localTTSSpeechRate: Double { get }
    var fishAudioSentenceBuffering: Bool { get }

    // Auto screen recording (with mic + AI speech mix)
    var isAutoScreenRecordingEnabled: Bool { get }
    var isCurrentlyRecordingScreen: Bool { get }

    // Cross-app Picture-in-Picture annotation floating window
    var isPiPAnnotationEnabled: Bool { get }

    // Cost ledger
    var todayTotalCostUSD: Double { get }
    var sessionTotalCostUSD: Double { get }
    var recentCostEntries: [KairosCostLedgerEntry] { get }

    // Keychain API Keys
    var apiKeySlots: [KairosAPIKeySlot] { get }

    // ChatGPT account (Skydive realtime) and the real-device link
    var chatGPTAccount: KairosChatGPTAccountState { get }
    var chatGPTUsageQuota: ChatGPTUsageQuota? { get }
    var isRefreshingChatGPTQuota: Bool { get }
    var geminiKeyStatus: GeminiKeyProbeStatus { get }
    var phoneLink: KairosPhoneLinkStatus { get }
    var isTestingRunnerHome: Bool { get }
    var runnerHomeTestResult: String? { get }

    // Control engine & ESP32-S3 BLE-HID hardware bridge
    var controlEngine: KairosControlEngine { get }
    var bleHIDState: BLEHIDConnectionState { get }
    var bleHIDOuterSensitivity: Double { get }
    var bleHIDInnerSensitivity: Double { get }
    var bleHIDActiveDisplayMode: BLEHIDDisplayMode { get }
    var isTestingBLEHIDHome: Bool { get }
    var bleHIDHomeTestResult: String? { get }

    // Real-time diagnostic logs (HaiPro OS style console)
    var diagnosticLogs: [KairosLogEntry] { get }
    var diagnosticErrorCount: Int { get }

    // Primary Actions
    func toggleSession()
    func stopSession()
    func cancelPendingConfirmation()
    func toggleMute()
    func cycleAudioInputMode()

    // Drawer Actions
    func selectBrain(_ brainID: KairosBrainID)
    func setTunnelMode(_ mode: KairosTunnelMode)
    func copyExternalProxyRules()
    func setVoiceEngine(_ engine: KairosVoiceEngine)
    func setLocalTTSSpeechRate(_ rate: Double)
    func setFishAudioSentenceBuffering(_ enabled: Bool)
    func setAutoScreenRecording(_ enabled: Bool)
    func setPiPAnnotationEnabled(_ enabled: Bool)
    func exportCostLedgerJSONL() -> String
    func saveAPIKey(_ rawKey: String, for slotID: String)
    func deleteAPIKey(for slotID: String)
    func signInChatGPT(usingDeviceCode: Bool)
    func cancelChatGPTSignIn()
    func signOutChatGPT()
    func refreshQuotas(force: Bool)
    func pairPhone()
    func connectPhone()
    func disconnectPhone()
    func retryRunnerLaunch()
    func testRunnerHome()
    func setControlEngine(_ engine: KairosControlEngine)
    func scanAndConnectBLEHID()
    func disconnectBLEHID()
    func rehomeBLEHID()
    func testBLEHIDHome()
    func setBLEHIDOuterSensitivity(_ scale: Double)
    func setBLEHIDInnerSensitivity(_ scale: Double)
    func resetBLEHIDCalibration()
    func copyDiagnosticLogs(_ entries: [KairosLogEntry]?)
    func exportDiagnosticLogsFile(_ entries: [KairosLogEntry]?) -> URL?
    func clearDiagnosticLogs()
}

public extension KairosViewModelProtocol {
    var selectedBrain: KairosBrainOption {
        brains.first(where: { $0.id == selectedBrainID }) ?? KairosBrainOption.defaultCatalog[0]
    }
}

// MARK: - Preview & Development Mock

@MainActor
public final class MockKairosViewModel: KairosViewModelProtocol {
    @Published public var sessionPhase: KairosSessionPhase
    @Published public var isConnected: Bool
    @Published public var isMuted: Bool
    @Published public var audioInputMode: KairosAudioInputMode
    @Published public var audioLevel: Float
    @Published public var transientHint: String?

    @Published public var brains: [KairosBrainOption]
    @Published public var selectedBrainID: KairosBrainID

    @Published public var tunnelMode: KairosTunnelMode
    public let externalProxyRuleSnippet: String

    @Published public var voiceEngine: KairosVoiceEngine
    @Published public var localTTSSpeechRate: Double
    @Published public var fishAudioSentenceBuffering: Bool

    @Published public var isAutoScreenRecordingEnabled: Bool
    @Published public var isCurrentlyRecordingScreen: Bool
    @Published public var isPiPAnnotationEnabled: Bool

    @Published public var todayTotalCostUSD: Double
    @Published public var sessionTotalCostUSD: Double
    @Published public var recentCostEntries: [KairosCostLedgerEntry]

    @Published public var apiKeySlots: [KairosAPIKeySlot]
    @Published public var chatGPTAccount: KairosChatGPTAccountState = .signedIn
    @Published public var chatGPTUsageQuota: ChatGPTUsageQuota? = ChatGPTUsageQuota(
        weeklyRemainingPercent: 82,
        weeklyResetAt: Date().addingTimeInterval(3 * 86_400),
        planType: "plus"
    )
    @Published public var isRefreshingChatGPTQuota = false
    @Published public var geminiKeyStatus: GeminiKeyProbeStatus = .verified(rateLimitRemaining: nil, rateLimitLimit: nil)
    @Published public var phoneLink = KairosPhoneLinkStatus(stage: .ready, detail: "iPhone · 开发者服务已就绪")
    @Published public var isTestingRunnerHome = false
    @Published public var runnerHomeTestResult: String? = nil
    @Published public var controlEngine: KairosControlEngine = .xctestRunner
    @Published public var bleHIDState: BLEHIDConnectionState = .idle
    @Published public var bleHIDOuterSensitivity: Double = 1.0
    @Published public var bleHIDInnerSensitivity: Double = 1.0
    @Published public var bleHIDActiveDisplayMode: BLEHIDDisplayMode = .foldedOuter
    @Published public var isTestingBLEHIDHome = false
    @Published public var bleHIDHomeTestResult: String? = nil
    @Published public var diagnosticLogs: [KairosLogEntry] = [
        KairosLogEntry(category: .device, level: .info, source: "DeviceHub", message: "开发者服务已就绪", metadata: ["resolution": "1206x2622"]),
        KairosLogEntry(category: .webrtc, level: .info, source: "SkydiveWebRTC", message: "DataChannel 0 state -> open", metadata: ["iceState": "connected"]),
        KairosLogEntry(category: .audio, level: .info, source: "SkydiveWebRTC", message: "Audio uplink confirmed (mic RTP flowing)", metadata: ["txBytes": "4820"])
    ]

    public var diagnosticErrorCount: Int {
        diagnosticLogs.filter { $0.level == .error || $0.category == .error }.count
    }

    private var hintDismissTask: Task<Void, Never>?

    public init(
        phase: KairosSessionPhase = .listening,
        selectedBrainID: KairosBrainID = .chatgptSkydive,
        isMuted: Bool = false
    ) {
        self.sessionPhase = phase
        self.isConnected = true
        self.isMuted = isMuted
        self.audioInputMode = .continuous
        self.audioLevel = phase == .listening ? 0.38 : 0.15
        self.transientHint = nil
        self.brains = KairosBrainOption.defaultCatalog
        self.selectedBrainID = selectedBrainID
        self.tunnelMode = .autoCompatibleProxy
        self.externalProxyRuleSnippet = """
        # Kairos Dual-Channel Loopback Rules
        DOMAIN-SUFFIX,openai.com,PROXY
        DOMAIN-SUFFIX,generativelanguage.googleapis.com,PROXY
        IP-CIDR,10.7.0.1/32,DIRECT,no-resolve
        """
        self.voiceEngine = .native
        self.localTTSSpeechRate = 1.05
        self.fishAudioSentenceBuffering = true
        self.isAutoScreenRecordingEnabled = false
        self.isCurrentlyRecordingScreen = false
        self.isPiPAnnotationEnabled = true
        self.todayTotalCostUSD = 0.42
        self.sessionTotalCostUSD = 0.08
        self.recentCostEntries = [
            KairosCostLedgerEntry(
                timestamp: Date().addingTimeInterval(-180),
                brainID: .chatgptSkydive,
                brainName: "ChatGPT Skydive",
                inputTokens: 1_420,
                outputTokens: 380,
                audioSeconds: 24.5,
                costUSD: 0.052
            ),
            KairosCostLedgerEntry(
                timestamp: Date().addingTimeInterval(-640),
                brainID: .geminiLiveDuplex,
                brainName: "Gemini Live Duplex 1",
                inputTokens: 980,
                outputTokens: 210,
                audioSeconds: 16.0,
                costUSD: 0.028
            ),
            KairosCostLedgerEntry(
                timestamp: Date().addingTimeInterval(-1_420),
                brainID: .macMiniLocal,
                brainName: "Mac mini Qwen3-VL-2B",
                inputTokens: 2_100,
                outputTokens: 460,
                audioSeconds: 18.2,
                costUSD: 0.0
            )
        ]
        self.apiKeySlots = [
            KairosAPIKeySlot(
                id: "openai",
                providerName: "OpenAI / Skydive",
                placeholder: "sk-...",
                isConfigured: true,
                maskedPreview: "sk-••••••9a4F"
            ),
            KairosAPIKeySlot(
                id: "dashscope",
                providerName: "阿里云 DashScope (Qwen3.8-Omni)",
                placeholder: "sk-...",
                isConfigured: false
            ),
            KairosAPIKeySlot(
                id: "gemini",
                providerName: "Google Gemini Live",
                placeholder: "AIza...",
                isConfigured: true,
                maskedPreview: "AIza••••••k8Q"
            ),
            KairosAPIKeySlot(
                id: "fish_audio",
                providerName: "Fish Audio TTS",
                placeholder: "fa-...",
                isConfigured: false
            )
        ]
    }

    public func toggleSession() {
        switch sessionPhase {
        case .idle, .paused, .error:
            sessionPhase = .listening
            isCurrentlyRecordingScreen = isAutoScreenRecordingEnabled
            showTransientHint("会话已启动")
        case .listening, .thinking, .acting, .confirming:
            sessionPhase = .paused
            isCurrentlyRecordingScreen = false
            showTransientHint("已暂停")
        }
    }

    public func stopSession() {
        sessionPhase = .idle
        isCurrentlyRecordingScreen = false
        showTransientHint("会话已结束")
    }

    public func cancelPendingConfirmation() {
        sessionPhase = .listening
        showTransientHint("已取消高危操作")
    }

    public func toggleMute() {
        isMuted.toggle()
        showTransientHint(isMuted ? "麦克风已静音" : "麦克风已恢复")
    }

    public func cycleAudioInputMode() {
        audioInputMode = (audioInputMode == .continuous) ? .pushToTalk : .continuous
        showTransientHint("已切至\(audioInputMode.title)")
    }

    public func selectBrain(_ brainID: KairosBrainID) {
        selectedBrainID = brainID
        showTransientHint("已切换 · \(selectedBrain.displayName)")
    }

    public func setTunnelMode(_ mode: KairosTunnelMode) {
        tunnelMode = mode
    }

    public func copyExternalProxyRules() {
        #if canImport(UIKit)
        UIPasteboard.general.string = externalProxyRuleSnippet
        #endif
        showTransientHint("已复制代理规则")
    }

    public func setVoiceEngine(_ engine: KairosVoiceEngine) {
        voiceEngine = engine
    }

    public func setLocalTTSSpeechRate(_ rate: Double) {
        localTTSSpeechRate = min(max(rate, 0.75), 1.50)
    }

    public func setFishAudioSentenceBuffering(_ enabled: Bool) {
        fishAudioSentenceBuffering = enabled
    }

    public func setAutoScreenRecording(_ enabled: Bool) {
        isAutoScreenRecordingEnabled = enabled
        isCurrentlyRecordingScreen = enabled && sessionPhase.isRunning
    }

    public func setPiPAnnotationEnabled(_ enabled: Bool) {
        isPiPAnnotationEnabled = enabled
    }

    public func exportCostLedgerJSONL() -> String {
        let encoder = JSONEncoder()
        encoder.dateEncodingStrategy = .iso8601
        let lines = recentCostEntries.compactMap { entry -> String? in
            guard let data = try? encoder.encode(entry) else { return nil }
            return String(data: data, encoding: .utf8)
        }
        return lines.joined(separator: "\n")
    }

    public func saveAPIKey(_ rawKey: String, for slotID: String) {
        let trimmed = rawKey.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty, let idx = apiKeySlots.firstIndex(where: { $0.id == slotID }) else { return }
        let prefix = String(trimmed.prefix(4))
        let suffix = String(trimmed.suffix(3))
        let masked = "\(prefix)••••••\(suffix)"
        let current = apiKeySlots[idx]
        apiKeySlots[idx] = KairosAPIKeySlot(
            id: current.id,
            providerName: current.providerName,
            placeholder: current.placeholder,
            isConfigured: true,
            maskedPreview: masked
        )
        showTransientHint("已写入 Keychain")
    }

    public func deleteAPIKey(for slotID: String) {
        guard let idx = apiKeySlots.firstIndex(where: { $0.id == slotID }) else { return }
        let current = apiKeySlots[idx]
        apiKeySlots[idx] = KairosAPIKeySlot(
            id: current.id,
            providerName: current.providerName,
            placeholder: current.placeholder,
            isConfigured: false,
            maskedPreview: nil
        )
        showTransientHint("已从 Keychain 移除")
    }

    public func signInChatGPT(usingDeviceCode: Bool) {
        chatGPTAccount = usingDeviceCode ? .awaitingDeviceCode("KAIR-0S42") : .signedIn
    }

    public func cancelChatGPTSignIn() { chatGPTAccount = .signedOut }

    public func signOutChatGPT() {
        chatGPTAccount = .signedOut
        chatGPTUsageQuota = nil
        showTransientHint("已退出 ChatGPT")
    }

    public func refreshQuotas(force: Bool) {}

    public func pairPhone() {
        phoneLink = KairosPhoneLinkStatus(stage: .pairing, detail: "在 设置 ▸ 隐私与安全性 ▸ 开发者模式 中输入配对码",
                                          pairingCode: "428 615")
    }

    public func connectPhone() {
        phoneLink = KairosPhoneLinkStatus(stage: .ready, detail: "iPhone · 开发者服务已就绪")
    }

    public func disconnectPhone() { phoneLink = .idle }
    public func retryRunnerLaunch() {}
    public func testRunnerHome() {
        runnerHomeTestResult = "已回桌面（springboard_activate · 120ms）"
    }
    public func setControlEngine(_ engine: KairosControlEngine) {
        controlEngine = engine
        showTransientHint("控制引擎：\(engine.title)")
    }
    public func scanAndConnectBLEHID() {
        bleHIDState = .ready(peripheralName: BLEHIDConstants.deviceName, board: "seeed_xiao_esp32s3", firmwareVersion: "0.2.5")
        showTransientHint("Kairos-HID 已连接")
    }
    public func disconnectBLEHID() {
        bleHIDState = .idle
    }
    public func rehomeBLEHID() {
        showTransientHint("已归零至 (0, 0)")
    }
    public func testBLEHIDHome() {
        bleHIDHomeTestResult = "成功（Cmd+H · 48ms）"
    }
    public func setBLEHIDOuterSensitivity(_ scale: Double) {
        bleHIDOuterSensitivity = BLEHIDCalibrationProfile.clampScale(scale)
    }
    public func setBLEHIDInnerSensitivity(_ scale: Double) {
        bleHIDInnerSensitivity = BLEHIDCalibrationProfile.clampScale(scale)
    }
    public func resetBLEHIDCalibration() {
        bleHIDOuterSensitivity = 1.0
        bleHIDInnerSensitivity = 1.0
        showTransientHint("已恢复默认灵敏度")
    }

    public func copyDiagnosticLogs(_ entries: [KairosLogEntry]? = nil) {
        let text = (entries ?? diagnosticLogs).map(\.formattedLine).joined(separator: "\n")
        #if canImport(UIKit)
        UIPasteboard.general.string = text
        #else
        _ = text
        #endif
        showTransientHint("已复制日志")
    }

    public func exportDiagnosticLogsFile(_ entries: [KairosLogEntry]? = nil) -> URL? {
        try? KairosLogStore.shared.exportJSONLFile(filtered: entries ?? diagnosticLogs)
    }

    public func clearDiagnosticLogs() {
        diagnosticLogs.removeAll()
        showTransientHint("已清空日志")
    }

    private func showTransientHint(_ text: String) {
        hintDismissTask?.cancel()
        withAnimation(KairosMotion.calmTransition) {
            transientHint = text
        }
        hintDismissTask = Task { [weak self] in
            try? await Task.sleep(for: .seconds(1.8))
            guard !Task.isCancelled else { return }
            withAnimation(KairosMotion.calmTransition) {
                self?.transientHint = nil
            }
        }
    }
}
