import ActivityKit
import AppIntents
import SwiftUI
import WidgetKit

#if canImport(UIKit)
import UIKit
#endif

// MARK: - Live Activity Widget Bundle

@main
struct KairosLiveActivityBundle: WidgetBundle {
    var body: some Widget {
        KairosLiveActivity()
    }
}

// MARK: - Restrained Island & Lock Screen Tokens

private enum KairosIslandPalette {
    // Dynamic Island (hardware cutout is dark; crisp 92%/64% white hierarchy + 1pt hairline)
    static let islandCard = Color(red: 0x12 / 255.0, green: 0x12 / 255.0, blue: 0x12 / 255.0)
    static let islandTextPrimary = Color.white.opacity(0.92)
    static let islandTextSecondary = Color.white.opacity(0.64)
    static let islandChipFill = Color.white.opacity(0.08)
    static let islandRim = Color.white.opacity(0.10)

    // Semantic accents (aligned with Kairos UI v2)
    static let accentOrange = Color(red: 0xFF / 255.0, green: 0x5A / 255.0, blue: 0x1F / 255.0)
    static let statusGreen = Color(red: 0x64 / 255.0, green: 0xCE / 255.0, blue: 0x74 / 255.0)
    static let statusError = Color(red: 0xCC / 255.0, green: 0x2A / 255.0, blue: 0x4A / 255.0)

    // Lock Screen adaptive paper-glass palette (light-first, graceful dark adaptation)
    static let lockSurface = adaptive(light: (1, 1, 1, 0.92), dark: (0x18 / 255.0, 0x18 / 255.0, 0x1B / 255.0, 0.94))
    static let lockInk = adaptive(light: (0x1B / 255.0, 0x1B / 255.0, 0x1B / 255.0, 1), dark: (0xF2 / 255.0, 0xF2 / 255.0, 0xF2 / 255.0, 1))
    static let lockTextPrimary = adaptive(light: (0, 0, 0, 0.92), dark: (1, 1, 1, 0.92))
    static let lockTextSecondary = adaptive(light: (0, 0, 0, 0.64), dark: (1, 1, 1, 0.64))
    static let lockControlFill = adaptive(light: (0, 0, 0, 0.06), dark: (1, 1, 1, 0.10))
    static let lockHairline = adaptive(light: (0, 0, 0, 0.08), dark: (1, 1, 1, 0.10))

    private static func adaptive(
        light: (CGFloat, CGFloat, CGFloat, CGFloat),
        dark: (CGFloat, CGFloat, CGFloat, CGFloat)
    ) -> Color {
        #if canImport(UIKit)
        Color(
            UIColor { traits in
                let c = traits.userInterfaceStyle == .dark ? dark : light
                return UIColor(red: c.0, green: c.1, blue: c.2, alpha: c.3)
            }
        )
        #else
        Color(red: Double(light.0), green: Double(light.1), blue: Double(light.2), opacity: Double(light.3))
        #endif
    }
}

// MARK: - Live Activity Widget

/// Dynamic Island & Lock Screen Live Activity (UI v2):
/// - Preserves 100% of `CancelConfirmationIntent` (`取消 (3)`) and `StopSessionIntent` (`停止`)
///   AppIntent interactions without opening the foreground app.
/// - Dynamic Island uses disciplined 92%/64% white typography, 1pt hairline rims, and a 2pt
///   restrained `#FF5A1F` attention hairline.
/// - Lock Screen banner adopts the light-first 92% translucent paper-glass canvas.
struct KairosLiveActivity: Widget {
    var body: some WidgetConfiguration {
        ActivityConfiguration(for: KairosActivityAttributes.self) { context in
            KairosLockScreenCard(state: context.state)
                .padding(16)
                .activityBackgroundTint(KairosIslandPalette.lockSurface)
                .activitySystemActionForegroundColor(KairosIslandPalette.lockInk)
        } dynamicIsland: { context in
            DynamicIsland {
                DynamicIslandExpandedRegion(.leading) {
                    KairosMiniOrbBadge(phase: context.state.phase, size: 36, onLightSurface: false)
                        .padding(.leading, 4)
                }
                DynamicIslandExpandedRegion(.center) {
                    VStack(alignment: .leading, spacing: 2) {
                        Text(context.state.label)
                            .font(.subheadline.weight(.semibold))
                            .foregroundStyle(KairosIslandPalette.islandTextPrimary)
                            .lineLimit(1)
                        Text(context.state.brainName)
                            .font(.caption2)
                            .foregroundStyle(KairosIslandPalette.islandTextSecondary)
                            .lineLimit(1)
                    }
                    .frame(maxWidth: .infinity, alignment: .leading)
                }
                DynamicIslandExpandedRegion(.trailing) {
                    KairosIslandActions(state: context.state, onLightSurface: false)
                }
                DynamicIslandExpandedRegion(.bottom) {
                    VStack(alignment: .leading, spacing: 8) {
                        // Signature 2pt hairline attention indicator
                        Capsule(style: .continuous)
                            .fill(accentLineColor(for: context.state))
                            .frame(width: 48, height: 2)
                            .padding(.leading, 6)

                        if !context.state.heard.isEmpty || context.state.countdown != nil {
                            HStack(spacing: 10) {
                                Text(context.state.heard.isEmpty ? "等待确认执行…" : context.state.heard)
                                    .font(.caption)
                                    .foregroundStyle(KairosIslandPalette.islandTextSecondary)
                                    .lineLimit(2)
                                    .frame(maxWidth: .infinity, alignment: .leading)

                                if context.state.countdown != nil {
                                    Button(intent: StopSessionIntent()) {
                                        Text("停止")
                                            .font(.caption2.weight(.medium))
                                            .foregroundStyle(KairosIslandPalette.islandTextPrimary)
                                            .padding(.horizontal, 11)
                                            .padding(.vertical, 6)
                                            .background(KairosIslandPalette.islandChipFill, in: Capsule())
                                            .overlay(Capsule().strokeBorder(KairosIslandPalette.islandRim, lineWidth: 1))
                                    }
                                    .buttonStyle(.plain)
                                }
                            }
                            .padding(.horizontal, 6)
                        }
                    }
                    .padding(.top, 4)
                }
            } compactLeading: {
                KairosMiniOrbBadge(phase: context.state.phase, size: 22, onLightSurface: false)
            } compactTrailing: {
                if let seconds = context.state.countdown {
                    Text("\(seconds)")
                        .font(.caption2.weight(.bold).monospacedDigit())
                        .foregroundStyle(KairosIslandPalette.accentOrange)
                        .padding(.horizontal, 5)
                } else if context.state.phase == .paused || context.state.phase == .done {
                    Image(systemName: "pause.fill")
                        .font(.caption2)
                        .foregroundStyle(KairosIslandPalette.islandTextSecondary)
                } else {
                    Circle()
                        .fill(compactStatusDotColor(for: context.state.phase))
                        .frame(width: 7, height: 7)
                        .accessibilityLabel("运行中")
                }
            } minimal: {
                KairosMiniOrbBadge(phase: context.state.phase, size: 22, onLightSurface: false)
            }
            .keylineTint(keylineColor(for: context.state))
        }
    }

    private func compactStatusDotColor(for phase: KairosActivityAttributes.Phase) -> Color {
        switch phase {
        case .thinking, .confirming:
            return KairosIslandPalette.accentOrange
        case .error:
            return KairosIslandPalette.statusError
        default:
            return KairosIslandPalette.statusGreen
        }
    }

    private func accentLineColor(for state: KairosActivityAttributes.ContentState) -> Color {
        if state.countdown != nil || state.phase == .confirming || state.phase == .thinking {
            return KairosIslandPalette.accentOrange
        }
        switch state.phase {
        case .listening, .acting:
            return KairosIslandPalette.statusGreen
        case .error:
            return KairosIslandPalette.statusError
        case .paused, .done:
            return Color.white.opacity(0.24)
        case .confirming, .thinking:
            return KairosIslandPalette.accentOrange
        }
    }

    private func keylineColor(for state: KairosActivityAttributes.ContentState) -> Color {
        if state.countdown != nil || state.phase == .confirming {
            return KairosIslandPalette.accentOrange
        }
        switch state.phase {
        case .listening, .acting:
            return KairosIslandPalette.statusGreen.opacity(0.75)
        case .thinking:
            return KairosIslandPalette.accentOrange.opacity(0.75)
        case .error:
            return KairosIslandPalette.statusError
        case .paused, .done:
            return Color.white.opacity(0.18)
        case .confirming:
            return KairosIslandPalette.accentOrange
        }
    }
}

// MARK: - Subviews

/// Minimalist optical orb badge for Compact, Minimal, Expanded Island, and Lock Screen slots.
private struct KairosMiniOrbBadge: View {
    let phase: KairosActivityAttributes.Phase
    let size: CGFloat
    let onLightSurface: Bool

    private var rimTint: Color {
        switch phase {
        case .confirming, .thinking:
            return KairosIslandPalette.accentOrange
        case .error:
            return KairosIslandPalette.statusError
        case .listening, .acting:
            return KairosIslandPalette.statusGreen
        case .paused, .done:
            return onLightSurface ? KairosIslandPalette.lockHairline : KairosIslandPalette.islandRim
        }
    }

    var body: some View {
        ZStack {
            Circle()
                .fill(onLightSurface ? KairosIslandPalette.lockControlFill : KairosIslandPalette.islandCard)

            Circle()
                .fill(
                    RadialGradient(
                        colors: [rimTint.opacity(onLightSurface ? 0.16 : 0.28), .clear],
                        center: .center,
                        startRadius: 0,
                        endRadius: size * 0.50
                    )
                )

            Image(systemName: phase.symbol)
                .font(.system(size: size * 0.42, weight: .semibold))
                .foregroundStyle(onLightSurface ? KairosIslandPalette.lockInk : KairosIslandPalette.islandTextPrimary)
                .contentTransition(.symbolEffect(.replace))
        }
        .frame(width: size, height: size)
        .overlay {
            Circle()
                .strokeBorder(rimTint.opacity(0.60), lineWidth: 1)
        }
    }
}

/// Primary AppIntent action pill:
/// - High-risk countdown: prominent `#FF5A1F` `取消 (3)` bound to `CancelConfirmationIntent`.
/// - Normal state: restrained `停止` button bound to `StopSessionIntent`.
private struct KairosIslandActions: View {
    let state: KairosActivityAttributes.ContentState
    let onLightSurface: Bool

    var body: some View {
        if let seconds = state.countdown {
            Button(intent: CancelConfirmationIntent()) {
                Text("取消 (\(seconds))")
                    .font(.caption.weight(.semibold).monospacedDigit())
                    .foregroundStyle(.white)
                    .padding(.horizontal, 12)
                    .padding(.vertical, 7)
                    .background(KairosIslandPalette.accentOrange, in: Capsule())
            }
            .buttonStyle(.plain)
        } else {
            Button(intent: StopSessionIntent()) {
                Label("停止", systemImage: "stop.fill")
                    .font(.caption.weight(.semibold))
                    .foregroundStyle(onLightSurface ? KairosIslandPalette.lockTextPrimary : KairosIslandPalette.islandTextPrimary)
                    .padding(.horizontal, 11)
                    .padding(.vertical, 7)
                    .background(
                        onLightSurface ? KairosIslandPalette.lockControlFill : KairosIslandPalette.islandChipFill,
                        in: Capsule()
                    )
                    .overlay(
                        Capsule().strokeBorder(
                            onLightSurface ? KairosIslandPalette.lockHairline : KairosIslandPalette.islandRim,
                            lineWidth: 1
                        )
                    )
            }
            .buttonStyle(.plain)
        }
    }
}

/// Adaptive light-first translucent paper-glass Lock Screen card.
private struct KairosLockScreenCard: View {
    let state: KairosActivityAttributes.ContentState

    var body: some View {
        VStack(alignment: .leading, spacing: 12) {
            HStack(spacing: 12) {
                KairosMiniOrbBadge(phase: state.phase, size: 38, onLightSurface: true)

                VStack(alignment: .leading, spacing: 2) {
                    Text(state.label)
                        .font(.headline.weight(.semibold))
                        .foregroundStyle(KairosIslandPalette.lockTextPrimary)
                    Text(state.heard.isEmpty ? state.brainName : state.heard)
                        .font(.subheadline)
                        .foregroundStyle(KairosIslandPalette.lockTextSecondary)
                        .lineLimit(2)
                }

                Spacer(minLength: 8)

                if state.countdown == nil {
                    KairosIslandActions(state: state, onLightSurface: true)
                }
            }

            if let seconds = state.countdown {
                HStack(spacing: 10) {
                    Button(intent: CancelConfirmationIntent()) {
                        Text("取消 (\(seconds))")
                            .font(.subheadline.weight(.semibold).monospacedDigit())
                            .foregroundStyle(.white)
                            .frame(maxWidth: .infinity)
                            .padding(.vertical, 10)
                            .background(KairosIslandPalette.accentOrange, in: Capsule())
                    }
                    .buttonStyle(.plain)

                    Button(intent: StopSessionIntent()) {
                        Text("停止")
                            .font(.subheadline.weight(.medium))
                            .foregroundStyle(KairosIslandPalette.lockTextPrimary)
                            .padding(.horizontal, 18)
                            .padding(.vertical, 10)
                            .background(KairosIslandPalette.lockControlFill, in: Capsule())
                            .overlay(Capsule().strokeBorder(KairosIslandPalette.lockHairline, lineWidth: 1))
                    }
                    .buttonStyle(.plain)
                }
            }
        }
    }
}
