import SwiftUI
#if canImport(SafariServices) && os(iOS)
import SafariServices
#endif

/// Progressive Disclosure Drawer (UI v2 — "More is Hidden in Interaction"):
/// - Light-first alabaster paper wall (`#F1F1F3`) carrying crisp `#FFFFFF` 24pt rounded cards
///   with 1pt hairline borders and diffused elevation shadows.
/// - Layer 1 (`.medium` half-sheet): 4 Brain Quick-Switch cards (ChatGPT default / Aliyun /
///   Gemini with monospaced numeric quota bar / Mac mini LAN free).
/// - Layer 2 (`.large` + collapsed `DisclosureGroup`s): Dual-channel loopback, Voice output
///   (Native / Local TTS speed / Fish Audio sentence buffering), Auto screen recording,
///   Real-time cost ledger + JSONL export, and Keychain-only API key entry.
public struct KairosDrawerSheet<ViewModel: KairosViewModelProtocol>: View {
    @ObservedObject private var viewModel: ViewModel
    @Binding private var detent: PresentationDetent
    @Environment(\.dismiss) private var dismiss

    // Progressive collapsible groups (collapsed by default for zero visual noise)
    @State private var expandTunnel = false
    @State private var expandVoice = false
    @State private var expandRecording = false
    @State private var expandPiP = false
    @State private var expandCostLedger = false
    @State private var expandAPIKeys = false
    @State private var expandChatGPT = false
    @State private var expandPhone = false
    @State private var expandBLECalibration = false
    @State private var expandLogs = false
    @State private var isFullLogConsolePresented = false
    @State private var copiedDeviceCode = false
    @Environment(\.openURL) private var openURL

    @State private var copiedRulesToast = false
    @State private var exportedJSONLToast = false
    @State private var editingSlotID: String?
    @State private var draftAPIKey = ""

    public init(viewModel: ViewModel, detent: Binding<PresentationDetent>, expandAll: Bool = false) {
        self.viewModel = viewModel
        self._detent = detent
        _expandTunnel = State(initialValue: expandAll)
        _expandVoice = State(initialValue: expandAll)
        _expandRecording = State(initialValue: expandAll)
        _expandPiP = State(initialValue: expandAll)
        _expandCostLedger = State(initialValue: expandAll)
        _expandAPIKeys = State(initialValue: expandAll)
        _expandChatGPT = State(initialValue: expandAll)
        _expandPhone = State(initialValue: expandAll)
    }

    public var body: some View {
        NavigationStack {
            ScrollViewReader { reader in
            ScrollView {
                VStack(alignment: .leading, spacing: 20) {
                    // Layer 1: 4 Brain Quick-Switch Cards
                    brainQuickSwitchSection

                    // Layer 2 Header
                    HStack(spacing: 6) {
                        Text("深度控制")
                            .font(KairosTypography.sectionTitle)
                            .tracking(0.6)
                            .foregroundStyle(KairosTheme.textTertiary)
                        Spacer()
                        if detent == .medium {
                            Button("展开全部") {
                                withAnimation(KairosMotion.sheetSpring) {
                                    detent = .large
                                }
                            }
                            .font(KairosTypography.cardSubtitle)
                            .foregroundStyle(KairosTheme.textSecondary)
                        }
                    }
                    .padding(.horizontal, 4)
                    .padding(.top, 2)

                    // Layer 2: Collapsible 24pt paper cards
                    VStack(spacing: KairosTheme.itemGap) {
                        chatGPTAccountCard
                        phoneLinkCard
                        tunnelDisclosureCard
                        voiceDisclosureCard.id("voice")
                        pipAnnotationDisclosureCard
                        recordingDisclosureCard
                        costLedgerDisclosureCard
                        apiKeysDisclosureCard
                        logsDisclosureCard
                    }
                }
                .padding(.horizontal, KairosTheme.screenGutter)
                .padding(.top, 10)
                .padding(.bottom, 32)
            }
            .onAppear {
                viewModel.refreshQuotas(force: false)
                // Screenshot/review aid: `-kairos-drawer-anchor voice` scrolls to that group.
                let args = ProcessInfo.processInfo.arguments
                if let i = args.firstIndex(of: "-kairos-drawer-anchor"), i + 1 < args.count {
                    let anchor = args[i + 1]
                    Task { try? await Task.sleep(for: .milliseconds(400)); reader.scrollTo(anchor, anchor: .top) }
                }
            }
            }
            .background(KairosTheme.page.ignoresSafeArea())
            .navigationTitle("Kairos")
            #if os(iOS)
            .navigationBarTitleDisplayMode(.inline)
            #endif
            .toolbar {
                ToolbarItem(placement: .confirmationAction) {
                    Button("完成") { dismiss() }
                        .font(.system(size: 15, weight: .medium))
                        .foregroundStyle(KairosTheme.ink)
                }
            }
        }
        .tint(KairosTheme.ink)
        #if os(iOS)
        .sheet(item: Binding(
            get: { browserURL.map(BrowserPage.init) },
            set: { if $0 == nil, browserURL != nil { viewModel.cancelChatGPTSignIn() } }
        )) { page in
            InAppBrowser(url: page.url).ignoresSafeArea()
        }
        #endif
        .sheet(isPresented: $isFullLogConsolePresented) {
            KairosLogConsoleSheet(viewModel: viewModel)
                .presentationDragIndicator(.visible)
        }
    }

    private var browserURL: URL? {
        if case .awaitingBrowser(let url) = viewModel.chatGPTAccount { return url }
        return nil
    }

    // MARK: - Accounts & Device

    private var chatGPTAccountCard: some View {
        collapsiblePaperGroup(
            title: "ChatGPT 账号",
            summary: viewModel.chatGPTAccount.summary,
            systemImage: "person.crop.circle",
            glyph: .chatGPT,
            isExpanded: $expandChatGPT
        ) {
            VStack(alignment: .leading, spacing: 12) {
                Text("ChatGPT Skydive 通过 WebRTC 实时语音 + 屏幕直连，使用你的 ChatGPT 账号登录；令牌只存本机 Keychain。")
                    .font(KairosTypography.cardSubtitle)
                    .foregroundStyle(KairosTheme.textSecondary)

                switch viewModel.chatGPTAccount {
                case .signedIn:
                    HStack {
                        Label("已登录", systemImage: "checkmark.seal.fill")
                            .font(KairosTypography.cardSubtitle)
                            .foregroundStyle(KairosTheme.statusGreenStrong)
                        Spacer()
                        Button("退出登录") { viewModel.signOutChatGPT() }
                            .font(KairosTypography.microBadge)
                            .foregroundStyle(KairosTheme.statusError)
                    }
                    chatGPTWeeklyQuotaRow
                case .awaitingDeviceCode(let code):
                    VStack(alignment: .leading, spacing: 10) {
                        Text(code)
                            .font(.system(size: 26, weight: .semibold, design: .monospaced))
                            .foregroundStyle(KairosTheme.textPrimary)
                            .privacySensitive()
                        HStack(spacing: 10) {
                            Button {
                                #if canImport(UIKit)
                                UIPasteboard.general.string = code
                                #endif
                                copiedDeviceCode = true
                                openURL(KairosChatGPTAccountState.deviceApprovalURL)
                            } label: {
                                Label(copiedDeviceCode ? "已复制，去批准" : "复制并打开 OpenAI", systemImage: "doc.on.doc")
                                    .font(.system(size: 13, weight: .semibold))
                                    .foregroundStyle(KairosTheme.onInk)
                                    .padding(.horizontal, 14)
                                    .padding(.vertical, 9)
                                    .background(KairosTheme.ink, in: Capsule())
                            }
                            .buttonStyle(KairosTactileButtonStyle())
                            Button("取消") { viewModel.cancelChatGPTSignIn() }
                                .font(KairosTypography.microBadge)
                                .foregroundStyle(KairosTheme.textSecondary)
                        }
                    }
                case .awaitingBrowser:
                    HStack {
                        ProgressView()
                        Text("在弹出的页面完成登录…")
                            .font(KairosTypography.cardSubtitle)
                            .foregroundStyle(KairosTheme.textSecondary)
                        Spacer()
                        Button("取消") { viewModel.cancelChatGPTSignIn() }
                            .font(KairosTypography.microBadge)
                            .foregroundStyle(KairosTheme.textSecondary)
                    }
                case .signedOut:
                    HStack(spacing: 10) {
                        Button {
                            viewModel.signInChatGPT(usingDeviceCode: false)
                        } label: {
                            Text("登录 ChatGPT")
                                .font(.system(size: 13, weight: .semibold))
                                .foregroundStyle(KairosTheme.onInk)
                                .padding(.horizontal, 14)
                                .padding(.vertical, 9)
                                .background(KairosTheme.ink, in: Capsule())
                        }
                        .buttonStyle(KairosTactileButtonStyle())
                        Button("改用设备码") {
                            copiedDeviceCode = false
                            viewModel.signInChatGPT(usingDeviceCode: true)
                        }
                        .font(KairosTypography.microBadge)
                        .foregroundStyle(KairosTheme.ink)
                        .padding(.horizontal, 10)
                        .padding(.vertical, 7)
                        .background(KairosTheme.controlFill, in: Capsule())
                    }
                }
            }
        }
    }

    private var chatGPTWeeklyQuotaRow: some View {
        VStack(alignment: .leading, spacing: 7) {
            Divider().overlay(KairosTheme.hairlineStroke)

            HStack(alignment: .firstTextBaseline, spacing: 6) {
                Text("周剩余额度")
                    .font(KairosTypography.microBadge)
                    .foregroundStyle(KairosTheme.textTertiary)

                if let quota = viewModel.chatGPTUsageQuota {
                    Text("\(quota.weeklyRemainingPercent)%")
                        .font(KairosTypography.metricMono)
                        .foregroundStyle(quota.isLow ? KairosTheme.accentOrange : KairosTheme.textPrimary)

                    if let resetLabel = quota.formattedResetLabel() {
                        Text("· \(resetLabel)")
                            .font(KairosTypography.microBadge)
                            .foregroundStyle(KairosTheme.textTertiary)
                            .lineLimit(1)
                    }
                } else {
                    Text(viewModel.isRefreshingChatGPTQuota ? "刷新中…" : "暂不可用")
                        .font(KairosTypography.microBadge)
                        .foregroundStyle(KairosTheme.textTertiary)
                }

                Spacer(minLength: 4)

                Button {
                    viewModel.refreshQuotas(force: true)
                } label: {
                    Image(systemName: "arrow.clockwise")
                        .font(.system(size: 11, weight: .medium))
                        .foregroundStyle(KairosTheme.textTertiary)
                        .opacity(viewModel.isRefreshingChatGPTQuota ? 0.45 : 1.0)
                }
                .buttonStyle(.plain)
                .disabled(viewModel.isRefreshingChatGPTQuota)
                .accessibilityLabel("刷新 ChatGPT 周剩余额度")
            }

            if let quota = viewModel.chatGPTUsageQuota {
                GeometryReader { barGeo in
                    ZStack(alignment: .leading) {
                        Capsule()
                            .fill(KairosTheme.controlFill)
                        Capsule()
                            .fill(quota.isLow ? KairosTheme.accentOrange : KairosTheme.ink)
                            .frame(width: max(4, barGeo.size.width * quota.progress))
                    }
                }
                .frame(height: 4)
            }
        }
    }

    private var phoneLinkCard: some View {
        let link = viewModel.phoneLink
        let headerSummary: String = switch viewModel.controlEngine {
        case .xctestRunner:
            link.summary
        case .esp32HardwareBridge:
            viewModel.bleHIDState.isReady ? "硬件桥已就绪" : "ESP32-S3 · \(link.summary)"
        }
        return collapsiblePaperGroup(
            title: "这台 iPhone",
            summary: headerSummary,
            systemImage: "iphone.gen3",
            glyph: .iPhone,
            isExpanded: $expandPhone
        ) {
            VStack(alignment: .leading, spacing: 12) {
                controlEngineSection

                Divider().overlay(KairosTheme.hairlineStroke)

                HStack(alignment: .top, spacing: 8) {
                    if link.stage == .connecting || (link.stage == .pairing && link.pairingCode == nil) {
                        ProgressView()
                            .controlSize(.small)
                            .padding(.top, 2)
                    }
                    Text(link.detail)
                        .font(KairosTypography.cardSubtitle)
                        .foregroundStyle(link.stage == .needsAction ? KairosTheme.statusError : KairosTheme.textSecondary)
                        .fixedSize(horizontal: false, vertical: true)
                }

                if viewModel.controlEngine == .xctestRunner,
                   let runnerSummary = link.runnerStatusSummary,
                   !runnerSummary.isEmpty {
                    let isRunnerReady = runnerSummary.contains("就绪")
                    let isRunnerError = runnerSummary.contains("未安装") || runnerSummary.contains("异常")
                    HStack(spacing: 6) {
                        Circle()
                            .fill(isRunnerReady ? KairosTheme.statusGreenStrong : (isRunnerError ? KairosTheme.statusError : KairosTheme.accentOrange))
                            .frame(width: 7, height: 7)
                        Text(runnerSummary)
                            .font(KairosTypography.microBadge)
                            .foregroundStyle(KairosTheme.textPrimary)
                            .lineLimit(2)
                        Spacer()
                        if isRunnerError {
                            Button("重试") { viewModel.retryRunnerLaunch() }
                                .font(KairosTypography.microBadge)
                                .foregroundStyle(KairosTheme.ink)
                                .padding(.horizontal, 8)
                                .padding(.vertical, 3)
                                .background(KairosTheme.controlFill, in: Capsule())
                        }
                    }
                    .padding(.horizontal, 10)
                    .padding(.vertical, 6)
                    .background(KairosTheme.subtleFill, in: Capsule())

                    if link.stage == .ready {
                        HStack(spacing: 8) {
                            Button {
                                viewModel.testRunnerHome()
                            } label: {
                                HStack(spacing: 5) {
                                    if viewModel.isTestingRunnerHome {
                                        ProgressView()
                                            .controlSize(.mini)
                                            .tint(KairosTheme.onInk)
                                    } else {
                                        Image(systemName: "house.fill")
                                            .font(.system(size: 11, weight: .semibold))
                                    }
                                    Text(viewModel.isTestingRunnerHome ? "测试中…" : "一键测回桌面")
                                        .font(.system(size: 12, weight: .semibold))
                                }
                                .foregroundStyle(KairosTheme.onInk)
                                .padding(.horizontal, 12)
                                .padding(.vertical, 7)
                                .background(KairosTheme.ink, in: Capsule())
                            }
                            .buttonStyle(KairosTactileButtonStyle())
                            .disabled(viewModel.isTestingRunnerHome)

                            if let result = viewModel.runnerHomeTestResult, !result.isEmpty {
                                let isFailure = result.hasPrefix("失败")
                                Text(result)
                                    .font(KairosTypography.microBadge)
                                    .foregroundStyle(isFailure ? KairosTheme.statusError : KairosTheme.statusGreenStrong)
                                    .fixedSize(horizontal: false, vertical: true)
                            }
                            Spacer(minLength: 0)
                        }
                    }
                }

                if let diag = link.diagnosticDetail, !diag.isEmpty {
                    Text(diag)
                        .font(KairosTypography.metricMono)
                        .foregroundStyle(link.stage == .needsAction ? KairosTheme.statusError : KairosTheme.textTertiary)
                        .fixedSize(horizontal: false, vertical: true)
                        .frame(maxWidth: .infinity, alignment: .leading)
                        .padding(.horizontal, 10)
                        .padding(.vertical, 8)
                        .background(
                            KairosTheme.subtleFill,
                            in: RoundedRectangle(cornerRadius: KairosTheme.metricCornerRadius, style: .continuous)
                        )
                }

                if let code = link.pairingCode {
                    VStack(alignment: .leading, spacing: 4) {
                        Text("开发者模式配对码")
                            .font(KairosTypography.microBadge)
                            .foregroundStyle(KairosTheme.textTertiary)
                        Text(code)
                            .font(.system(size: 30, weight: .semibold, design: .monospaced))
                            .tracking(2)
                            .foregroundStyle(KairosTheme.textPrimary)
                    }
                    .frame(maxWidth: .infinity, alignment: .leading)
                    .padding(.horizontal, 14)
                    .padding(.vertical, 12)
                    .background(
                        KairosTheme.subtleFill,
                        in: RoundedRectangle(cornerRadius: KairosTheme.metricCornerRadius, style: .continuous)
                    )
                }

                if link.stage != .unavailable {
                    HStack(spacing: 10) {
                        if link.canConnect {
                            Button {
                                viewModel.connectPhone()
                            } label: {
                                Text("连接")
                                    .font(.system(size: 13, weight: .semibold))
                                    .foregroundStyle(KairosTheme.onInk)
                                    .padding(.horizontal, 16)
                                    .padding(.vertical, 9)
                                    .background(KairosTheme.ink, in: Capsule())
                            }
                            .buttonStyle(KairosTactileButtonStyle())
                        }
                        if link.canPair {
                            Button("配对这台 iPhone") { viewModel.pairPhone() }
                                .font(KairosTypography.microBadge)
                                .foregroundStyle(KairosTheme.ink)
                                .padding(.horizontal, 10)
                                .padding(.vertical, 7)
                                .background(KairosTheme.controlFill, in: Capsule())
                        }
                        Spacer()
                        if link.canDisconnect {
                            Button("断开") { viewModel.disconnectPhone() }
                                .font(KairosTypography.microBadge)
                                .foregroundStyle(KairosTheme.statusError)
                        }
                    }

                    shadowrocketQuickGuide
                }
            }
        }
    }

    // MARK: - Control Engine Switcher & ESP32-S3 Hardware Bridge Panel

    private var controlEngineSection: some View {
        VStack(alignment: .leading, spacing: 10) {
            HStack {
                Text("控制引擎")
                    .font(KairosTypography.microBadge)
                    .foregroundStyle(KairosTheme.textTertiary)
                Spacer()
                Text(viewModel.controlEngine.badge)
                    .font(KairosTypography.microBadge)
                    .foregroundStyle(
                        viewModel.controlEngine == .esp32HardwareBridge
                            ? KairosTheme.statusGreenStrong
                            : KairosTheme.textSecondary
                    )
                    .padding(.horizontal, 8)
                    .padding(.vertical, 2)
                    .background(
                        viewModel.controlEngine == .esp32HardwareBridge
                            ? KairosTheme.statusGreenSurface
                            : KairosTheme.subtleFill,
                        in: Capsule()
                    )
            }

            HStack(spacing: 8) {
                ForEach(KairosControlEngine.allCases) { engine in
                    controlEngineChip(engine)
                }
            }

            Text(viewModel.controlEngine.subtitle)
                .font(KairosTypography.microBadge)
                .foregroundStyle(KairosTheme.textTertiary)
                .fixedSize(horizontal: false, vertical: true)

            if viewModel.controlEngine == .esp32HardwareBridge {
                bleHIDBridgePanel
            }
        }
    }

    private func controlEngineChip(_ engine: KairosControlEngine) -> some View {
        let selected = viewModel.controlEngine == engine
        return Button {
            withAnimation(KairosMotion.tactile) {
                viewModel.setControlEngine(engine)
            }
        } label: {
            VStack(alignment: .leading, spacing: 3) {
                HStack(spacing: 5) {
                    Image(systemName: engine == .xctestRunner ? "cpu" : "cable.connector.horizontal")
                        .font(.system(size: 12, weight: .semibold))
                        .foregroundStyle(selected ? KairosTheme.ink : KairosTheme.textSecondary)
                    Text(engine.badge)
                        .font(KairosTypography.microBadge)
                        .foregroundStyle(
                            engine == .esp32HardwareBridge && selected
                                ? KairosTheme.statusGreenStrong
                                : KairosTheme.textTertiary
                        )
                    Spacer(minLength: 0)
                }
                Text(engine.title)
                    .font(.system(size: 12, weight: .semibold))
                    .foregroundStyle(selected ? KairosTheme.textPrimary : KairosTheme.textSecondary)
                    .lineLimit(1)
                    .minimumScaleFactor(0.85)
            }
            .frame(maxWidth: .infinity, alignment: .leading)
            .padding(.horizontal, 10)
            .padding(.vertical, 9)
            .background(
                selected ? KairosTheme.surface : KairosTheme.subtleFill,
                in: RoundedRectangle(cornerRadius: KairosTheme.metricCornerRadius, style: .continuous)
            )
            .overlay(
                RoundedRectangle(cornerRadius: KairosTheme.metricCornerRadius, style: .continuous)
                    .strokeBorder(
                        selected ? KairosTheme.ink : KairosTheme.hairlineStroke,
                        lineWidth: selected ? 1.2 : KairosTheme.strokeWidth
                    )
            )
        }
        .buttonStyle(KairosTactileButtonStyle())
        .accessibilityLabel("控制引擎：\(engine.title)（\(engine.badge)）")
        .accessibilityAddTraits(selected ? .isSelected : [])
    }

    private var bleHIDBridgePanel: some View {
        let state = viewModel.bleHIDState
        let dotColor: Color = {
            if state.isReady { return KairosTheme.statusGreenStrong }
            if state.isBusy { return KairosTheme.accentOrange }
            switch state {
            case .bluetoothUnavailable, .failed: return KairosTheme.statusError
            default: return KairosTheme.textTertiary
            }
        }()

        return VStack(alignment: .leading, spacing: 10) {
            // Connection status pill + scan/reconnect
            HStack(spacing: 6) {
                if state.isBusy {
                    ProgressView()
                        .controlSize(.mini)
                } else {
                    Circle()
                        .fill(dotColor)
                        .frame(width: 7, height: 7)
                }
                Text(state.summary)
                    .font(KairosTypography.microBadge)
                    .foregroundStyle(KairosTheme.textPrimary)
                    .lineLimit(2)
                Spacer(minLength: 4)
                Button(state.isReady ? "重连" : "扫描重连") {
                    viewModel.scanAndConnectBLEHID()
                }
                .font(KairosTypography.microBadge)
                .foregroundStyle(KairosTheme.onInk)
                .padding(.horizontal, 9)
                .padding(.vertical, 4)
                .background(KairosTheme.ink, in: Capsule())
                .buttonStyle(KairosTactileButtonStyle())
            }
            .padding(.horizontal, 10)
            .padding(.vertical, 7)
            .background(KairosTheme.subtleFill, in: RoundedRectangle(cornerRadius: KairosTheme.metricCornerRadius, style: .continuous))

            // One-tap Return Home test + Rehome + Disconnect
            HStack(spacing: 8) {
                Button {
                    viewModel.testBLEHIDHome()
                } label: {
                    HStack(spacing: 5) {
                        if viewModel.isTestingBLEHIDHome {
                            ProgressView()
                                .controlSize(.mini)
                                .tint(KairosTheme.onInk)
                        } else {
                            Image(systemName: "house.fill")
                                .font(.system(size: 11, weight: .semibold))
                        }
                        Text(viewModel.isTestingBLEHIDHome ? "测试中…" : "一键测回桌面")
                            .font(.system(size: 12, weight: .semibold))
                    }
                    .foregroundStyle(KairosTheme.onInk)
                    .padding(.horizontal, 12)
                    .padding(.vertical, 7)
                    .background(KairosTheme.ink, in: Capsule())
                }
                .buttonStyle(KairosTactileButtonStyle())
                .disabled(viewModel.isTestingBLEHIDHome || !state.isReady)
                .opacity(state.isReady ? 1.0 : 0.45)

                Button("归零 (0,0)") {
                    viewModel.rehomeBLEHID()
                }
                .font(KairosTypography.microBadge)
                .foregroundStyle(KairosTheme.ink)
                .padding(.horizontal, 10)
                .padding(.vertical, 6)
                .background(KairosTheme.controlFill, in: Capsule())
                .disabled(!state.isReady)
                .opacity(state.isReady ? 1.0 : 0.45)

                Spacer(minLength: 0)

                if state.isReady || state.isBusy {
                    Button("断开") {
                        viewModel.disconnectBLEHID()
                    }
                    .font(KairosTypography.microBadge)
                    .foregroundStyle(KairosTheme.statusError)
                }
            }

            if let result = viewModel.bleHIDHomeTestResult, !result.isEmpty {
                let isFailure = result.hasPrefix("失败")
                Text(result)
                    .font(KairosTypography.microBadge)
                    .foregroundStyle(isFailure ? KairosTheme.statusError : KairosTheme.statusGreenStrong)
                    .fixedSize(horizontal: false, vertical: true)
            }

            // Dual-screen sensitivity calibration (folded outer vs unfolded inner)
            DisclosureGroup(isExpanded: $expandBLECalibration) {
                VStack(alignment: .leading, spacing: 10) {
                    VStack(alignment: .leading, spacing: 4) {
                        HStack {
                            Text("外屏灵敏度（折叠）")
                                .font(KairosTypography.microBadge)
                                .foregroundStyle(KairosTheme.textPrimary)
                            if viewModel.bleHIDActiveDisplayMode == .foldedOuter {
                                Text("当前")
                                    .font(KairosTypography.microBadge)
                                    .foregroundStyle(KairosTheme.statusGreenStrong)
                            }
                            Spacer()
                            Text(String(format: "%.2fx", viewModel.bleHIDOuterSensitivity))
                                .font(KairosTypography.metricMono)
                                .foregroundStyle(KairosTheme.accentOrange)
                        }
                        Slider(
                            value: Binding(
                                get: { viewModel.bleHIDOuterSensitivity },
                                set: { viewModel.setBLEHIDOuterSensitivity($0) }
                            ),
                            in: 0.50...2.00,
                            step: 0.05
                        )
                        .tint(KairosTheme.ink)
                    }

                    VStack(alignment: .leading, spacing: 4) {
                        HStack {
                            Text("展开内屏灵敏度（Duo）")
                                .font(KairosTypography.microBadge)
                                .foregroundStyle(KairosTheme.textPrimary)
                            if viewModel.bleHIDActiveDisplayMode == .unfoldedInner {
                                Text("当前")
                                    .font(KairosTypography.microBadge)
                                    .foregroundStyle(KairosTheme.statusGreenStrong)
                            }
                            Spacer()
                            Text(String(format: "%.2fx", viewModel.bleHIDInnerSensitivity))
                                .font(KairosTypography.metricMono)
                                .foregroundStyle(KairosTheme.accentOrange)
                        }
                        Slider(
                            value: Binding(
                                get: { viewModel.bleHIDInnerSensitivity },
                                set: { viewModel.setBLEHIDInnerSensitivity($0) }
                            ),
                            in: 0.50...2.00,
                            step: 0.05
                        )
                        .tint(KairosTheme.ink)
                    }

                    HStack {
                        Text("线性步进 maxStep=12 · 15ms，切换内外屏自动归零")
                            .font(KairosTypography.microBadge)
                            .foregroundStyle(KairosTheme.textTertiary)
                        Spacer()
                        Button("恢复默认") {
                            viewModel.resetBLEHIDCalibration()
                        }
                        .font(KairosTypography.microBadge)
                        .foregroundStyle(KairosTheme.ink)
                        .padding(.horizontal, 8)
                        .padding(.vertical, 4)
                        .background(KairosTheme.controlFill, in: Capsule())
                    }
                }
                .padding(.top, 8)
            } label: {
                HStack(spacing: 6) {
                    Image(systemName: "slider.horizontal.3")
                        .font(.system(size: 11, weight: .medium))
                        .foregroundStyle(KairosTheme.textSecondary)
                    Text("外屏 / 内屏灵敏度微调")
                        .font(KairosTypography.microBadge)
                        .foregroundStyle(KairosTheme.textPrimary)
                    Spacer()
                    Text(String(format: "外 %.2fx · 内 %.2fx", viewModel.bleHIDOuterSensitivity, viewModel.bleHIDInnerSensitivity))
                        .font(KairosTypography.metricMono)
                        .foregroundStyle(KairosTheme.textTertiary)
                }
            }
            .padding(.horizontal, 10)
            .padding(.vertical, 8)
            .background(KairosTheme.subtleFill, in: RoundedRectangle(cornerRadius: KairosTheme.metricCornerRadius, style: .continuous))
        }
    }

    // MARK: - Layer 1: 4 Brain Quick-Switch Cards

    private var brainQuickSwitchSection: some View {
        VStack(alignment: .leading, spacing: 10) {
            Text("大脑切换")
                .font(KairosTypography.sectionTitle)
                .tracking(0.6)
                .foregroundStyle(KairosTheme.textTertiary)
                .padding(.horizontal, 4)

            LazyVGrid(
                columns: [
                    GridItem(.flexible(), spacing: 10),
                    GridItem(.flexible(), spacing: 10)
                ],
                spacing: 10
            ) {
                ForEach(viewModel.brains) { brain in
                    brainCard(brain)
                }
            }
        }
    }

    private func brainCard(_ brain: KairosBrainOption) -> some View {
        let isSelected = viewModel.selectedBrainID == brain.id
        let borderColor: Color = isSelected ? KairosTheme.ink : KairosTheme.hairlineStroke

        return Button {
            withAnimation(KairosMotion.tactile) {
                viewModel.selectBrain(brain.id)
            }
        } label: {
            VStack(alignment: .leading, spacing: 8) {
                HStack(alignment: .center, spacing: 6) {
                    KairosGlyphTile(glyph: .brain(brain.id), size: 30)

                    Spacer(minLength: 2)

                    if let badge = brain.badge {
                        Text(badge)
                            .font(KairosTypography.microBadge)
                            .foregroundStyle(badgeForeground(for: brain, isSelected: isSelected))
                            .padding(.horizontal, 7)
                            .padding(.vertical, 3)
                            .background(
                                Capsule().fill(badgeBackground(for: brain, isSelected: isSelected))
                            )
                    }
                }

                Text(brain.displayName)
                    .font(KairosTypography.cardTitle)
                    .foregroundStyle(KairosTheme.textPrimary)
                    .multilineTextAlignment(.leading)
                    .lineLimit(2)
                    .minimumScaleFactor(0.85)
                    .fixedSize(horizontal: false, vertical: true)

                Text(brain.shortSubtitle)
                    .font(KairosTypography.cardSubtitle)
                    .foregroundStyle(KairosTheme.textSecondary)
                    .lineLimit(1)

                Spacer(minLength: 0)

                // Real quota / usage readout (unified 4pt ink bar; orange only when <20% or limited)
                if let quota = brain.quota {
                    VStack(alignment: .leading, spacing: 5) {
                        HStack(alignment: .firstTextBaseline, spacing: 4) {
                            Text(quota.label)
                                .font(KairosTypography.microBadge)
                                .foregroundStyle(KairosTheme.textTertiary)
                            Spacer(minLength: 2)
                            Text(quota.formattedSummary)
                                .font(KairosTypography.metricMono)
                                .foregroundStyle(quota.isLow ? KairosTheme.accentOrange : KairosTheme.textPrimary)
                                .lineLimit(1)
                                .minimumScaleFactor(0.8)
                        }
                        if let progress = quota.progress {
                            GeometryReader { barGeo in
                                ZStack(alignment: .leading) {
                                    Capsule()
                                        .fill(KairosTheme.controlFill)
                                    Capsule()
                                        .fill(quota.isLow ? KairosTheme.accentOrange : KairosTheme.ink)
                                        .frame(width: max(4, barGeo.size.width * progress))
                                }
                            }
                            .frame(height: 4)
                        }
                    }
                } else {
                    HStack(spacing: 6) {
                        Circle()
                            .fill(isSelected ? KairosTheme.accentOrange : KairosTheme.controlFill)
                            .frame(width: 6, height: 6)
                        Text(isSelected ? "当前激活" : "轻点切换")
                            .font(KairosTypography.microBadge)
                            .foregroundStyle(isSelected ? KairosTheme.textPrimary : KairosTheme.textTertiary)
                    }
                }
            }
            .padding(16)
            .frame(maxWidth: .infinity, minHeight: 124, alignment: .topLeading)
            .kairosPaperCard(
                cornerRadius: KairosTheme.cardCornerRadius,
                fill: isSelected ? KairosTheme.surfaceElevated : KairosTheme.surface,
                borderColor: borderColor,
                borderWidth: isSelected ? 1.5 : KairosTheme.strokeWidth
            )
        }
        .buttonStyle(KairosTactileButtonStyle())
    }

    private func badgeForeground(for brain: KairosBrainOption, isSelected: Bool) -> Color {
        if brain.isLocalFree {
            return KairosTheme.statusGreenStrong
        }
        if isSelected {
            return KairosTheme.onInk
        }
        return KairosTheme.textSecondary
    }

    private func badgeBackground(for brain: KairosBrainOption, isSelected: Bool) -> Color {
        if brain.isLocalFree {
            return KairosTheme.statusGreenSurface
        }
        if isSelected {
            return KairosTheme.ink
        }
        return KairosTheme.subtleFill
    }

    // MARK: - Layer 2: Collapsible Deep Controls

    private var tunnelDisclosureCard: some View {
        collapsiblePaperGroup(
            title: "双通道回环模式",
            summary: viewModel.tunnelMode.title,
            systemImage: "arrow.triangle.branch",
            glyph: .loopback,
            isExpanded: $expandTunnel
        ) {
            VStack(alignment: .leading, spacing: 12) {
                Picker(
                    "回环模式",
                    selection: Binding(
                        get: { viewModel.tunnelMode },
                        set: { viewModel.setTunnelMode($0) }
                    )
                ) {
                    ForEach(KairosTunnelMode.allCases) { mode in
                        Text(mode.title).tag(mode)
                    }
                }
                .pickerStyle(.segmented)

                Text(viewModel.tunnelMode.subtitle)
                    .font(KairosTypography.cardSubtitle)
                    .foregroundStyle(KairosTheme.textSecondary)

                Text("当前状态：\(viewModel.phoneLink.summary) · 启动后将自动按此模式连接已配对设备")
                    .font(KairosTypography.microBadge)
                    .foregroundStyle(KairosTheme.textTertiary)

                if viewModel.tunnelMode == .externalProxyRules || viewModel.tunnelMode == .autoCompatibleProxy {
                    HStack {
                        Text("外部代理分流规则")
                            .font(KairosTypography.cardSubtitle)
                            .foregroundStyle(KairosTheme.textPrimary)
                        Spacer()
                        Button {
                            viewModel.copyExternalProxyRules()
                            copiedRulesToast = true
                            Task {
                                try? await Task.sleep(for: .seconds(1.5))
                                copiedRulesToast = false
                            }
                        } label: {
                            Label(
                                copiedRulesToast ? "已复制" : "一键复制",
                                systemImage: copiedRulesToast ? "checkmark" : "doc.on.doc"
                            )
                            .font(.system(size: 12, weight: .medium))
                            .foregroundStyle(copiedRulesToast ? KairosTheme.statusGreenStrong : KairosTheme.textPrimary)
                            .padding(.horizontal, 12)
                            .padding(.vertical, 7)
                            .background(
                                copiedRulesToast ? KairosTheme.statusGreenSurface : KairosTheme.controlFill,
                                in: Capsule()
                            )
                        }
                        .buttonStyle(KairosTactileButtonStyle())
                    }

                    shadowrocketQuickGuide
                }
            }
        }
    }

    private var shadowrocketQuickGuide: some View {
        VStack(alignment: .leading, spacing: 8) {
            Divider().overlay(KairosTheme.hairlineStroke)
            HStack(alignment: .center, spacing: 8) {
                Text("小火箭 → 设置 → 其他 → 开启 Include Route 10.7.0.1/32（仅需一次）")
                    .font(KairosTypography.microBadge)
                    .foregroundStyle(KairosTheme.textTertiary)
                    .fixedSize(horizontal: false, vertical: true)
                Spacer(minLength: 4)
                Button {
                    if let url = URL(string: "shadowrocket://") {
                        openURL(url)
                    }
                } label: {
                    Label("打开 Shadowrocket", systemImage: "arrow.up.forward.app")
                        .font(.system(size: 12, weight: .medium))
                        .foregroundStyle(KairosTheme.ink)
                        .padding(.horizontal, 10)
                        .padding(.vertical, 6)
                        .background(KairosTheme.controlFill, in: Capsule())
                }
                .buttonStyle(KairosTactileButtonStyle())
            }
        }
    }

    private var voiceDisclosureCard: some View {
        collapsiblePaperGroup(
            title: "语音播报",
            summary: viewModel.voiceEngine.title,
            systemImage: "waveform",
            glyph: .voice(viewModel.voiceEngine),
            isExpanded: $expandVoice
        ) {
            VStack(alignment: .leading, spacing: 12) {
                HStack(spacing: 8) {
                    ForEach(KairosVoiceEngine.allCases) { engine in
                        voiceEngineChip(engine)
                    }
                }

                Text(viewModel.voiceEngine.subtitle)
                    .font(KairosTypography.cardSubtitle)
                    .foregroundStyle(KairosTheme.textSecondary)

                if viewModel.voiceEngine == .localTTS {
                    VStack(alignment: .leading, spacing: 6) {
                        HStack {
                            Text("本机 TTS 语速")
                                .font(KairosTypography.cardSubtitle)
                                .foregroundStyle(KairosTheme.textPrimary)
                            Spacer()
                            Text(String(format: "%.2fx", viewModel.localTTSSpeechRate))
                                .font(KairosTypography.metricMono)
                                .foregroundStyle(KairosTheme.accentOrange)
                        }
                        Slider(
                            value: Binding(
                                get: { viewModel.localTTSSpeechRate },
                                set: { viewModel.setLocalTTSSpeechRate($0) }
                            ),
                            in: 0.75...1.50,
                            step: 0.05
                        )
                        .tint(KairosTheme.ink)
                    }
                }

                if viewModel.voiceEngine == .fishAudio {
                    Toggle(
                        isOn: Binding(
                            get: { viewModel.fishAudioSentenceBuffering },
                            set: { viewModel.setFishAudioSentenceBuffering($0) }
                        )
                    ) {
                        VStack(alignment: .leading, spacing: 2) {
                            Text("整句缓冲防卡顿")
                                .font(KairosTypography.cardSubtitle)
                                .foregroundStyle(KairosTheme.textPrimary)
                            Text("按标点聚合后再合成，消除流式碎片杂音")
                                .font(KairosTypography.microBadge)
                                .foregroundStyle(KairosTheme.textTertiary)
                        }
                    }
                    .tint(KairosTheme.ink)
                }
            }
        }
    }

    private func voiceEngineChip(_ engine: KairosVoiceEngine) -> some View {
        let selected = viewModel.voiceEngine == engine
        return Button {
            withAnimation(KairosMotion.tactile) { viewModel.setVoiceEngine(engine) }
        } label: {
            VStack(spacing: 6) {
                KairosGlyphMark(glyph: .voice(engine), size: 20)
                Text(engine.title)
                    .font(KairosTypography.microBadge)
                    .foregroundStyle(selected ? KairosTheme.textPrimary : KairosTheme.textSecondary)
                    .lineLimit(1)
            }
            .frame(maxWidth: .infinity)
            .padding(.vertical, 10)
            .background(
                selected ? KairosTheme.surface : KairosTheme.subtleFill,
                in: RoundedRectangle(cornerRadius: KairosTheme.metricCornerRadius, style: .continuous)
            )
            .overlay(
                RoundedRectangle(cornerRadius: KairosTheme.metricCornerRadius, style: .continuous)
                    .strokeBorder(selected ? KairosTheme.ink : KairosTheme.hairlineStroke,
                                  lineWidth: selected ? 1.2 : KairosTheme.strokeWidth)
            )
        }
        .buttonStyle(KairosTactileButtonStyle())
        .accessibilityLabel("播报引擎：\(engine.title)")
        .accessibilityAddTraits(selected ? .isSelected : [])
    }

    private var pipAnnotationDisclosureCard: some View {
        collapsiblePaperGroup(
            title: "画中画标注浮窗",
            summary: viewModel.isPiPAnnotationEnabled ? "已开启" : "关闭",
            systemImage: "pip.enter",
            isExpanded: $expandPiP
        ) {
            Toggle(
                isOn: Binding(
                    get: { viewModel.isPiPAnnotationEnabled },
                    set: { viewModel.setPiPAnnotationEnabled($0) }
                )
            ) {
                VStack(alignment: .leading, spacing: 3) {
                    Text("跨 App 置顶显示中文反馈与红框")
                        .font(KairosTypography.cardSubtitle)
                        .foregroundStyle(KairosTheme.textPrimary)
                    Text("会话退到后台时自动拉起画中画，实时展示标注文案与目标区域")
                        .font(KairosTypography.microBadge)
                        .foregroundStyle(KairosTheme.textTertiary)
                }
            }
            .tint(KairosTheme.ink)
        }
    }

    private var recordingDisclosureCard: some View {
        collapsiblePaperGroup(
            title: "一键自动录屏",
            summary: viewModel.isAutoScreenRecordingEnabled ? "已开启" : "关闭",
            systemImage: "record.circle",
            glyph: .recording,
            isExpanded: $expandRecording
        ) {
            Toggle(
                isOn: Binding(
                    get: { viewModel.isAutoScreenRecordingEnabled },
                    set: { viewModel.setAutoScreenRecording($0) }
                )
            ) {
                VStack(alignment: .leading, spacing: 3) {
                    Text("会话启动时自动录制屏幕")
                        .font(KairosTypography.cardSubtitle)
                        .foregroundStyle(KairosTheme.textPrimary)
                    Text("自动混录用户人声与 AI 播报音轨，停止后存入相册")
                        .font(KairosTypography.microBadge)
                        .foregroundStyle(KairosTheme.textTertiary)
                }
            }
            .tint(KairosTheme.ink)
        }
    }

    private var costLedgerDisclosureCard: some View {
        collapsiblePaperGroup(
            title: "实时成本账本",
            summary: String(format: "今日 $%.2f", viewModel.todayTotalCostUSD),
            systemImage: "chart.line.uptrend.xyaxis",
            isExpanded: $expandCostLedger
        ) {
            VStack(alignment: .leading, spacing: 12) {
                HStack(spacing: 10) {
                    metricTile(label: "本次会话", value: String(format: "$%.3f", viewModel.sessionTotalCostUSD))
                    metricTile(label: "今日累计", value: String(format: "$%.3f", viewModel.todayTotalCostUSD))
                }

                if !viewModel.recentCostEntries.isEmpty {
                    VStack(spacing: 10) {
                        ForEach(viewModel.recentCostEntries.prefix(4)) { entry in
                            HStack(alignment: .center) {
                                VStack(alignment: .leading, spacing: 2) {
                                    Text(entry.brainName)
                                        .font(KairosTypography.cardSubtitle)
                                        .foregroundStyle(KairosTheme.textPrimary)
                                    Text("\(entry.inputTokens) in · \(entry.outputTokens) out · \(Int(entry.audioSeconds))s")
                                        .font(KairosTypography.metricMono)
                                        .foregroundStyle(KairosTheme.textTertiary)
                                }
                                Spacer()
                                Text(entry.costUSD == 0 ? "免费" : String(format: "$%.3f", entry.costUSD))
                                    .font(KairosTypography.metricMono)
                                    .foregroundStyle(
                                        entry.costUSD == 0 ? KairosTheme.statusGreenStrong : KairosTheme.textPrimary
                                    )
                            }
                        }
                    }
                    .padding(.top, 2)
                }

                HStack {
                    Spacer()
                    Button {
                        let jsonl = viewModel.exportCostLedgerJSONL()
                        #if canImport(UIKit)
                        UIPasteboard.general.string = jsonl
                        #else
                        _ = jsonl
                        #endif
                        exportedJSONLToast = true
                        Task {
                            try? await Task.sleep(for: .seconds(1.5))
                            exportedJSONLToast = false
                        }
                    } label: {
                        Label(
                            exportedJSONLToast ? "已复制 JSONL" : "导出 JSONL",
                            systemImage: exportedJSONLToast ? "checkmark" : "square.and.arrow.up"
                        )
                        .font(.system(size: 12, weight: .medium))
                        .foregroundStyle(exportedJSONLToast ? KairosTheme.statusGreenStrong : KairosTheme.onInk)
                        .padding(.horizontal, 14)
                        .padding(.vertical, 8)
                        .background(
                            exportedJSONLToast ? KairosTheme.statusGreenSurface : KairosTheme.ink,
                            in: Capsule()
                        )
                    }
                    .buttonStyle(KairosTactileButtonStyle())
                }
            }
        }
    }

    private var apiKeysDisclosureCard: some View {
        let configuredCount = viewModel.apiKeySlots.filter(\.isConfigured).count
        return collapsiblePaperGroup(
            title: "API Key 安全录入",
            summary: "\(configuredCount)/\(viewModel.apiKeySlots.count) 已存 Keychain",
            systemImage: "key.fill",
            glyph: .key,
            isExpanded: $expandAPIKeys
        ) {
            VStack(alignment: .leading, spacing: 10) {
                Text("密钥仅加密写入本机 iOS Keychain，绝不落盘明文或上传日志。")
                    .font(KairosTypography.microBadge)
                    .foregroundStyle(KairosTheme.textTertiary)

                ForEach(viewModel.apiKeySlots) { slot in
                    VStack(alignment: .leading, spacing: 8) {
                        HStack(spacing: 10) {
                            KairosGlyphTile(glyph: Self.glyph(forSlot: slot.id), size: 26)
                            VStack(alignment: .leading, spacing: 2) {
                                Text(slot.providerName)
                                    .font(KairosTypography.cardSubtitle)
                                    .foregroundStyle(KairosTheme.textPrimary)
                                if let masked = slot.maskedPreview {
                                    Text(masked)
                                        .font(KairosTypography.metricMono)
                                        .foregroundStyle(KairosTheme.textTertiary)
                                        .privacySensitive()
                                }
                            }
                            Spacer()
                            if editingSlotID == slot.id {
                                Button("取消") {
                                    editingSlotID = nil
                                    draftAPIKey = ""
                                }
                                .font(KairosTypography.microBadge)
                                .foregroundStyle(KairosTheme.textSecondary)
                            } else {
                                HStack(spacing: 10) {
                                    if slot.isConfigured {
                                        Button("清除") {
                                            viewModel.deleteAPIKey(for: slot.id)
                                        }
                                        .font(KairosTypography.microBadge)
                                        .foregroundStyle(KairosTheme.statusError)
                                    }
                                    Button(slot.isConfigured ? "更新" : "录入") {
                                        draftAPIKey = ""
                                        editingSlotID = slot.id
                                    }
                                    .font(KairosTypography.microBadge)
                                    .foregroundStyle(KairosTheme.ink)
                                    .padding(.horizontal, 10)
                                    .padding(.vertical, 5)
                                    .background(KairosTheme.controlFill, in: Capsule())
                                }
                            }
                        }

                        if editingSlotID == slot.id {
                            HStack(spacing: 8) {
                                SecureField(slot.placeholder, text: $draftAPIKey)
                                    .textFieldStyle(.plain)
                                    .font(KairosTypography.metricMono)
                                    .foregroundStyle(KairosTheme.textPrimary)
                                    .autocorrectionDisabled()
                                    #if os(iOS)
                                    .textInputAutocapitalization(.never)
                                    #endif
                                    .privacySensitive()
                                    .padding(.horizontal, 12)
                                    .padding(.vertical, 9)
                                    .background(
                                        KairosTheme.subtleFill,
                                        in: RoundedRectangle(cornerRadius: KairosTheme.metricCornerRadius, style: .continuous)
                                    )
                                    .overlay(
                                        RoundedRectangle(cornerRadius: KairosTheme.metricCornerRadius, style: .continuous)
                                            .strokeBorder(KairosTheme.hairlineStroke, lineWidth: KairosTheme.strokeWidth)
                                    )

                                Button("保存") {
                                    viewModel.saveAPIKey(draftAPIKey, for: slot.id)
                                    draftAPIKey = ""
                                    editingSlotID = nil
                                }
                                .font(.system(size: 13, weight: .semibold))
                                .foregroundStyle(KairosTheme.onInk)
                                .padding(.horizontal, 14)
                                .padding(.vertical, 9)
                                .background(
                                    KairosTheme.ink,
                                    in: RoundedRectangle(cornerRadius: KairosTheme.metricCornerRadius, style: .continuous)
                                )
                                .disabled(draftAPIKey.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty)
                            }
                        }
                    }
                    .padding(.vertical, 4)

                    if slot.id != viewModel.apiKeySlots.last?.id {
                        Divider().overlay(KairosTheme.hairlineStroke)
                    }
                }
            }
        }
    }

    private var logsDisclosureCard: some View {
        let count = viewModel.diagnosticLogs.count
        let errCount = viewModel.diagnosticErrorCount
        let summary = errCount > 0 ? "\(count) 条 · \(errCount) 错误" : "\(count) 条"
        return collapsiblePaperGroup(
            title: "实时诊断日志",
            summary: summary,
            systemImage: "waveform.path.ecg.rectangle",
            isExpanded: $expandLogs
        ) {
            KairosLogDrawerPreview(viewModel: viewModel) {
                isFullLogConsolePresented = true
            }
        }
    }

    static func glyph(forSlot id: String) -> KairosBrandGlyph {
        switch id {
        case "dashscope": .qwen
        case "gemini": .gemini
        case "local_qwen": .macMini
        case "fish_audio": .fishAudio
        default: .key
        }
    }

    // MARK: - Reusable 24pt Paper Disclosure Container

    private func collapsiblePaperGroup<Content: View>(
        title: String,
        summary: String,
        systemImage: String,
        glyph: KairosBrandGlyph? = nil,
        isExpanded: Binding<Bool>,
        @ViewBuilder content: @escaping () -> Content
    ) -> some View {
        DisclosureGroup(
            isExpanded: Binding(
                get: { isExpanded.wrappedValue },
                set: { newValue in
                    withAnimation(KairosMotion.sheetSpring) {
                        isExpanded.wrappedValue = newValue
                        if newValue && detent == .medium {
                            detent = .large
                        }
                    }
                }
            )
        ) {
            content()
                .padding(.top, 14)
        } label: {
            HStack(spacing: 10) {
                if let glyph {
                    KairosGlyphTile(glyph: glyph, size: 26)
                } else {
                    Image(systemName: systemImage)
                        .font(.system(size: 14, weight: .medium))
                        .foregroundStyle(KairosTheme.textSecondary)
                        .frame(width: 26, height: 26)
                        .background(KairosTheme.subtleFill, in: RoundedRectangle(cornerRadius: 8, style: .continuous))
                }

                Text(title)
                    .font(KairosTypography.cardTitle)
                    .foregroundStyle(KairosTheme.textPrimary)

                Spacer()

                Text(summary)
                    .font(KairosTypography.cardSubtitle.monospacedDigit())
                    .foregroundStyle(KairosTheme.textTertiary)
                    .lineLimit(1)
            }
        }
        .padding(16)
        .kairosPaperCard(cornerRadius: KairosTheme.cardCornerRadius)
    }

    private func metricTile(label: String, value: String) -> some View {
        VStack(alignment: .leading, spacing: 4) {
            Text(label)
                .font(KairosTypography.microBadge)
                .foregroundStyle(KairosTheme.textTertiary)
            Text(value)
                .font(KairosTypography.metricHero)
                .foregroundStyle(KairosTheme.textPrimary)
        }
        .frame(maxWidth: .infinity, alignment: .leading)
        .padding(.horizontal, 14)
        .padding(.vertical, 12)
        .background(
            KairosTheme.subtleFill,
            in: RoundedRectangle(cornerRadius: KairosTheme.metricCornerRadius, style: .continuous)
        )
        .overlay(
            RoundedRectangle(cornerRadius: KairosTheme.metricCornerRadius, style: .continuous)
                .strokeBorder(KairosTheme.hairlineStroke, lineWidth: KairosTheme.strokeWidth)
        )
    }
}

// MARK: - In-app browser (keeps the 127.0.0.1:1455 sign-in listener alive)

private struct BrowserPage: Identifiable {
    let url: URL
    var id: String { url.absoluteString }
}

#if os(iOS)
private struct InAppBrowser: UIViewControllerRepresentable {
    let url: URL
    func makeUIViewController(context: Context) -> SFSafariViewController { SFSafariViewController(url: url) }
    func updateUIViewController(_ controller: SFSafariViewController, context: Context) {}
}
#endif

// MARK: - Previews

#Preview("Drawer · Light Half-Sheet") {
    KairosDrawerSheet(
        viewModel: MockKairosViewModel(phase: .listening),
        detent: .constant(.medium)
    )
}

#Preview("Drawer · Light Expanded") {
    KairosDrawerSheet(
        viewModel: MockKairosViewModel(phase: .listening),
        detent: .constant(.large),
        expandAll: true
    )
}
