import SwiftUI

#if canImport(UIKit)
import UIKit
#endif

/// Flagship "Less is More, More is Hidden in Interaction" main screen for Kairos (UI v2).
/// - Light-first alabaster paper canvas (`#F1F1F3`) with adaptive dark support — never paints
///   over or swallows the system status bar.
/// - Default viewport stays radically quiet and breathable:
///   1) Top: single translucent white status micro-capsule (status dot + active brain name).
///   2) Center: sculptural porcelain-cradled 3D optical orb (`KairosGlassOrb`) + one live status line.
///   3) Bottom: warm rounded floating control bar (48pt mic mute / authoritative Ink start-pause
///      with restrained `#FF5A1F` active ring / drawer handle).
/// - All deep capabilities live inside `KairosDrawerSheet` (tap top capsule, tap handle, or swipe up).
public struct KairosHomeView<ViewModel: KairosViewModelProtocol>: View {
    @ObservedObject private var viewModel: ViewModel

    @State private var isDrawerPresented = false
    @State private var drawerDetent: PresentationDetent = .medium
    @ScaledMetric private var orbSize = 166.0

    private let expandDrawerSections: Bool

    public init(
        viewModel: ViewModel,
        initialDrawer: PresentationDetent? = nil,
        expandDrawerSections: Bool = false
    ) {
        self.viewModel = viewModel
        self.expandDrawerSections = expandDrawerSections
        _isDrawerPresented = State(initialValue: initialDrawer != nil)
        _drawerDetent = State(initialValue: initialDrawer ?? .medium)
    }

    private var accentIntensity: Double {
        switch viewModel.sessionPhase {
        case .thinking: return 0.45
        case .confirming: return 0.95
        case .acting: return 0.20
        default: return 0.0
        }
    }

    private var isListeningPhase: Bool {
        if case .listening = viewModel.sessionPhase { return !viewModel.isMuted }
        return false
    }

    private var statusDotColor: Color {
        switch viewModel.sessionPhase {
        case .confirming:
            return KairosTheme.accentOrange
        case .error:
            return KairosTheme.statusError
        case .paused, .idle:
            return viewModel.isConnected ? KairosTheme.statusGreen.opacity(0.65) : KairosTheme.textQuaternary
        case .listening, .thinking, .acting:
            return KairosTheme.statusGreen
        }
    }

    public var body: some View {
        GeometryReader { geo in
            ZStack {
                KairosCanvasBackdrop(
                    accentIntensity: accentIntensity,
                    isListening: isListeningPhase
                )
                .animation(KairosMotion.calmTransition, value: accentIntensity)
                .animation(KairosMotion.calmTransition, value: isListeningPhase)

                VStack(spacing: 0) {
                    // 1) Top: Minimalist floating status micro-capsule
                    topStatusCapsule
                        .padding(.top, 14)

                    Spacer(minLength: 24)

                    // 2) Center: Sculptural glass orb + single restrained status readout
                    let diameter = min(orbSize, geo.size.width * 0.46)
                    KairosGlassOrb(
                        phase: viewModel.sessionPhase,
                        audioLevel: viewModel.audioLevel,
                        isMuted: viewModel.isMuted,
                        size: diameter,
                        visible: !isDrawerPresented,
                        onToggleMute: { viewModel.toggleMute() },
                        onCycleAudioMode: { viewModel.cycleAudioInputMode() }
                    )

                    statusReadout
                        .padding(.top, 24)

                    // Contextual confirmation pill or transient feedback (zero standing clutter)
                    ZStack {
                        if case .confirming(let summary, let countdown) = viewModel.sessionPhase {
                            highRiskConfirmationPill(summary: summary, countdown: countdown)
                                .transition(.opacity.combined(with: .move(edge: .bottom)))
                        } else if let hint = viewModel.transientHint {
                            Text(hint)
                                .font(KairosTypography.cardSubtitle)
                                .foregroundStyle(KairosTheme.textSecondary)
                                .padding(.horizontal, 14)
                                .padding(.vertical, 7)
                                .kairosFloatingCapsule(fill: KairosTheme.floatingGlassSoft)
                                .transition(.opacity)
                        }
                    }
                    .frame(minHeight: 46)
                    .padding(.top, 14)

                    Spacer(minLength: 24)

                    // 3) Bottom: Warm rounded floating control dock
                    floatingControlDock
                        .padding(.bottom, 16)
                }
                .padding(.horizontal, KairosTheme.screenGutter)
                .frame(width: geo.size.width, height: geo.size.height)
            }
            .contentShape(Rectangle())
            .gesture(
                DragGesture(minimumDistance: 28, coordinateSpace: .local)
                    .onEnded { value in
                        if value.translation.height < -44 && abs(value.translation.width) < 70 {
                            openDrawer(detent: .medium)
                        }
                    }
            )
        }
        .sheet(isPresented: $isDrawerPresented) {
            KairosDrawerSheet(
                viewModel: viewModel,
                detent: $drawerDetent,
                expandAll: expandDrawerSections
            )
            .presentationDetents([.medium, .large], selection: $drawerDetent)
            .presentationDragIndicator(.visible)
            .presentationCornerRadius(28)
            .presentationBackground(KairosTheme.page)
        }
    }

    // MARK: - Subviews

    private var topStatusCapsule: some View {
        Button {
            openDrawer(detent: .medium)
        } label: {
            HStack(spacing: 8) {
                KairosGlyphMark(glyph: .brain(viewModel.selectedBrainID), size: 17)
                    .overlay(alignment: .bottomTrailing) {
                        Circle()
                            .fill(statusDotColor)
                            .frame(width: 7, height: 7)
                            .overlay(Circle().strokeBorder(KairosTheme.surface, lineWidth: 1.5))
                            .offset(x: 3, y: 3)
                    }

                Text(viewModel.selectedBrain.displayName)
                    .font(KairosTypography.statusCapsule)
                    .foregroundStyle(KairosTheme.textPrimary)
                    .lineLimit(1)

                if viewModel.isCurrentlyRecordingScreen {
                    Circle()
                        .fill(KairosTheme.accentOrange)
                        .frame(width: 6, height: 6)
                        .accessibilityLabel("正在录屏")
                }

                Image(systemName: "chevron.down")
                    .font(.system(size: 10, weight: .semibold))
                    .foregroundStyle(KairosTheme.textTertiary)
            }
            .padding(.horizontal, 16)
            .padding(.vertical, 10)
            .kairosFloatingCapsule()
        }
        .buttonStyle(KairosTactileButtonStyle())
        .accessibilityLabel("当前大脑：\(viewModel.selectedBrain.displayName)")
        .accessibilityHint("轻点展开大脑切换与高级控制")
    }

    private var statusReadout: some View {
        HStack(spacing: 8) {
            if isListeningPhase {
                KairosMicLevelBars(level: viewModel.audioLevel)
                    .transition(.opacity)
            }
            Text(viewModel.sessionPhase.statusLine)
                .font(KairosTypography.liveStatus)
                .foregroundStyle(statusReadoutColor)
                .multilineTextAlignment(.center)
                .lineLimit(2)
                .contentTransition(.numericText())
        }
        .padding(.horizontal, 12)
        .animation(KairosMotion.calmTransition, value: viewModel.sessionPhase.statusLine)
    }

    private var statusReadoutColor: Color {
        switch viewModel.sessionPhase {
        case .confirming:
            return KairosTheme.accentOrange
        case .error:
            return KairosTheme.statusError
        default:
            return KairosTheme.textSecondary
        }
    }

    private func highRiskConfirmationPill(summary: String, countdown: Int) -> some View {
        HStack(spacing: 12) {
            Text(summary)
                .font(KairosTypography.cardSubtitle)
                .foregroundStyle(KairosTheme.textPrimary)
                .lineLimit(1)

            Button {
                triggerHaptic(.medium)
                viewModel.cancelPendingConfirmation()
            } label: {
                Text("取消 (\(countdown))")
                    .font(.system(size: 13, weight: .semibold).monospacedDigit())
                    .foregroundStyle(.white)
                    .padding(.horizontal, 14)
                    .padding(.vertical, 7)
                    .background(KairosTheme.accentOrange, in: Capsule())
            }
            .buttonStyle(KairosTactileButtonStyle())
        }
        .padding(.leading, 16)
        .padding(.trailing, 6)
        .padding(.vertical, 6)
        .kairosFloatingCapsule(
            fill: KairosTheme.surface,
            borderColor: KairosTheme.accentOrange.opacity(0.45),
            borderWidth: 1.25,
            elevated: true
        )
    }

    private var floatingControlDock: some View {
        HStack(spacing: 22) {
            // Left: Mic Mute toggle (48x48 touch target)
            Button {
                triggerHaptic(.light)
                viewModel.toggleMute()
            } label: {
                Image(systemName: viewModel.isMuted ? "mic.slash.fill" : "mic.fill")
                    .font(.system(size: 18, weight: .medium))
                    .foregroundStyle(viewModel.isMuted ? KairosTheme.accentOrange : KairosTheme.textPrimary)
                    .frame(width: KairosTheme.minTouchTarget, height: KairosTheme.minTouchTarget)
                    .background(
                        Circle()
                            .fill(viewModel.isMuted ? KairosTheme.accentOrangeSurface : KairosTheme.subtleFill)
                    )
                    .overlay(
                        Circle()
                            .strokeBorder(
                                viewModel.isMuted
                                    ? KairosTheme.accentOrange.opacity(0.35)
                                    : KairosTheme.hairlineStroke,
                                lineWidth: KairosTheme.strokeWidth
                            )
                    )
            }
            .buttonStyle(KairosTactileButtonStyle())
            .accessibilityLabel(viewModel.isMuted ? "取消静音" : "麦克风静音")

            // Center: Authoritative Ink Start / Pause control with restrained #FF5A1F active ring
            Button {
                triggerHaptic(.medium)
                viewModel.toggleSession()
            } label: {
                ZStack {
                    Circle()
                        .fill(viewModel.sessionPhase.isRunning ? KairosTheme.surface : KairosTheme.ink)
                        .frame(width: 60, height: 60)

                    Circle()
                        .strokeBorder(
                            viewModel.sessionPhase.isRunning
                                ? KairosTheme.accentOrange
                                : KairosTheme.hairlineStroke,
                            lineWidth: viewModel.sessionPhase.isRunning ? 2.2 : 1.0
                        )
                        .frame(width: 60, height: 60)

                    Image(systemName: viewModel.sessionPhase.isRunning ? "pause.fill" : "play.fill")
                        .font(.system(size: 19, weight: .semibold))
                        .foregroundStyle(
                            viewModel.sessionPhase.isRunning ? KairosTheme.ink : KairosTheme.onInk
                        )
                        .offset(x: viewModel.sessionPhase.isRunning ? 0 : 1.5)
                        .contentTransition(.symbolEffect(.replace))
                }
                .shadow(
                    color: viewModel.sessionPhase.isRunning
                        ? KairosTheme.accentOrange.opacity(0.18)
                        : Color.black.opacity(0.10),
                    radius: 10,
                    x: 0,
                    y: 4
                )
            }
            .buttonStyle(KairosTactileButtonStyle())
            .accessibilityLabel(viewModel.sessionPhase.isRunning ? "暂停会话" : "开始会话")

            // Right: Restrained drawer handle (48x48 touch target)
            Button {
                openDrawer(detent: .medium)
            } label: {
                Image(systemName: "slider.horizontal.3")
                    .font(.system(size: 17, weight: .medium))
                    .foregroundStyle(KairosTheme.textSecondary)
                    .frame(width: KairosTheme.minTouchTarget, height: KairosTheme.minTouchTarget)
                    .background(Circle().fill(KairosTheme.subtleFill))
                    .overlay(Circle().strokeBorder(KairosTheme.hairlineStroke, lineWidth: KairosTheme.strokeWidth))
            }
            .buttonStyle(KairosTactileButtonStyle())
            .accessibilityLabel("展开控制抽屉")
        }
        .padding(.horizontal, 14)
        .padding(.vertical, 10)
        .kairosFloatingCapsule(elevated: true)
    }

    private func openDrawer(detent: PresentationDetent) {
        triggerHaptic(.light)
        drawerDetent = detent
        isDrawerPresented = true
    }

    private enum HapticStyle { case light, medium }

    private func triggerHaptic(_ style: HapticStyle) {
        #if canImport(UIKit)
        let generator = UIImpactFeedbackGenerator(style: style == .light ? .light : .medium)
        generator.impactOccurred()
        #endif
    }
}

/// Restrained 5-bar real-time microphone energy indicator beside "聆听中".
private struct KairosMicLevelBars: View {
    let level: Float
    private let weights: [CGFloat] = [0.45, 0.78, 1.0, 0.72, 0.42]

    var body: some View {
        let clamped = CGFloat(min(max(level, 0), 1))
        HStack(spacing: 2.5) {
            ForEach(0..<weights.count, id: \.self) { index in
                let barHeight = 4 + (11 * clamped * weights[index])
                Capsule(style: .continuous)
                    .fill(clamped > 0.08 ? KairosTheme.statusGreenStrong : KairosTheme.textQuaternary)
                    .frame(width: 2.5, height: barHeight)
            }
        }
        .frame(height: 15, alignment: .center)
        .animation(.easeOut(duration: 0.11), value: level)
        .accessibilityHidden(true)
    }
}

// MARK: - Previews

#Preview("Home · Light Listening (Default)") {
    KairosHomeView(viewModel: MockKairosViewModel(phase: .listening))
}

#Preview("Home · Light Confirming") {
    KairosHomeView(
        viewModel: MockKairosViewModel(
            phase: .confirming(actionSummary: "确认提交订单 ¥128", countdown: 3)
        )
    )
}

#Preview("Home · Adaptive Dark") {
    KairosHomeView(viewModel: MockKairosViewModel(phase: .thinking))
        .preferredColorScheme(.dark)
}
