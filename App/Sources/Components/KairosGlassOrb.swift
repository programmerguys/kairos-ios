import SwiftUI
#if canImport(UIKit)
import UIKit
#endif

/// Refined Kairos UI v2 wrapper over the 3D Metal `KairosOrbBloom` engine.
/// On the light alabaster paper canvas, the dark optical lens is cradled inside a
/// crisp porcelain-white translucent medallion with a 1pt hairline rim and soft diffused shadow,
/// surrounded by a restrained phase-reactive aura.
///
/// Interactions preserved 100%:
/// - Double-tap: toggle microphone mute
/// - Long-press: cycle audio capture mode (continuous / push-to-talk)
/// - Full Reduce Motion & VoiceOver compliance
public struct KairosGlassOrb: View {
    public let phase: KairosSessionPhase
    public let audioLevel: Float
    public let isMuted: Bool
    public let size: CGFloat
    public let visible: Bool
    public let onToggleMute: () -> Void
    public let onCycleAudioMode: () -> Void

    @Environment(\.accessibilityReduceMotion) private var reduceMotion
    @Environment(\.colorScheme) private var colorScheme
    @State private var isLongPressing = false
    @State private var pulse = false

    public init(
        phase: KairosSessionPhase,
        audioLevel: Float = 0,
        isMuted: Bool = false,
        size: CGFloat = 176,
        visible: Bool = true,
        onToggleMute: @escaping () -> Void = {},
        onCycleAudioMode: @escaping () -> Void = {}
    ) {
        self.phase = phase
        self.audioLevel = audioLevel
        self.isMuted = isMuted
        self.size = size
        self.visible = visible
        self.onToggleMute = onToggleMute
        self.onCycleAudioMode = onCycleAudioMode
    }

    private var isListeningActive: Bool {
        switch phase {
        case .listening, .thinking, .acting, .confirming:
            return !isMuted
        case .idle, .paused, .error:
            return false
        }
    }

    private var outerAuraColor: Color {
        switch phase {
        case .idle, .paused:
            return KairosTheme.auraSage.opacity(colorScheme == .dark ? 0.20 : 0.36)
        case .listening:
            let energy = Double(min(max(audioLevel, 0), 1))
            return KairosTheme.auraMist.opacity(
                isMuted ? 0.16 : (colorScheme == .dark ? 0.28 : 0.48) + energy * 0.18
            )
        case .thinking:
            return KairosTheme.accentOrange.opacity(colorScheme == .dark ? 0.26 : 0.16)
        case .acting:
            return KairosTheme.statusGreen.opacity(colorScheme == .dark ? 0.24 : 0.18)
        case .confirming:
            return KairosTheme.accentOrange.opacity(colorScheme == .dark ? 0.38 : 0.26)
        case .error:
            return KairosTheme.statusError.opacity(colorScheme == .dark ? 0.32 : 0.20)
        }
    }

    private var precisionRingColor: Color {
        switch phase {
        case .thinking:
            return KairosTheme.accentOrange.opacity(0.65)
        case .acting:
            return KairosTheme.statusGreenStrong.opacity(0.55)
        case .confirming:
            return KairosTheme.accentOrange
        case .error:
            return KairosTheme.statusError.opacity(0.75)
        case .listening:
            return isMuted ? KairosTheme.hairlineStroke : KairosTheme.hairlineStrong
        case .idle, .paused:
            return KairosTheme.hairlineStroke
        }
    }

    private var audioRippleScale: CGFloat {
        guard isListeningActive && !reduceMotion else { return 1.0 }
        return 1.0 + CGFloat(min(max(audioLevel, 0), 1)) * 0.055
    }

    public var body: some View {
        let cradleDiameter = size * 1.16

        ZStack {
            // 1) Whisper-quiet diffused aura ring
            Circle()
                .fill(
                    RadialGradient(
                        colors: [outerAuraColor, Color.clear],
                        center: .center,
                        startRadius: size * 0.28,
                        endRadius: size * 0.80
                    )
                )
                .frame(width: size * 1.60, height: size * 1.60)
                .scaleEffect((!reduceMotion && pulse ? 1.05 : 0.96) * audioRippleScale)

            // 2) Porcelain-white architectural cradle with 1pt hairline and diffused gallery shadow
            Circle()
                .fill(KairosTheme.floatingGlass)
                .frame(width: cradleDiameter, height: cradleDiameter)
                .overlay {
                    Circle()
                        .strokeBorder(
                            colorScheme == .dark ? KairosTheme.hairlineStroke : KairosTheme.specularRim,
                            lineWidth: 1.5
                        )
                        .padding(0.5)
                }
                .overlay {
                    Circle()
                        .strokeBorder(
                            precisionRingColor,
                            lineWidth: phase.isConfirming ? 2.0 : 1.0
                        )
                }
                .shadow(
                    color: colorScheme == .dark ? Color.black.opacity(0.45) : Color.black.opacity(0.07),
                    radius: 22,
                    x: 0,
                    y: 12
                )
                .shadow(
                    color: colorScheme == .dark ? .clear : Color.black.opacity(0.03),
                    radius: 4,
                    x: 0,
                    y: 2
                )
                .scaleEffect(!reduceMotion && phase.isConfirming && pulse ? 1.03 : 1.0)

            // 3) 3D Metal Optical Lens (`KairosOrbBloom`)
            KairosOrbBloom(
                size: size * 0.92,
                listening: isListeningActive,
                visible: visible
            )
            .opacity(isMuted ? 0.68 : 1.0)

            // 4) Restrained muted indicator pill at the bottom edge of the cradle
            if isMuted {
                HStack(spacing: 4) {
                    Image(systemName: "mic.slash.fill")
                        .font(.system(size: 12, weight: .semibold))
                        .foregroundStyle(KairosTheme.accentOrange)
                    Text("已静音")
                        .font(KairosTypography.microBadge)
                        .foregroundStyle(KairosTheme.textSecondary)
                }
                .padding(.horizontal, 10)
                .padding(.vertical, 5)
                .kairosFloatingCapsule(borderColor: KairosTheme.hairlineStroke)
                .offset(y: cradleDiameter * 0.50)
                .transition(.opacity.combined(with: .scale(scale: 0.92)))
            }
        }
        .frame(width: cradleDiameter + 20, height: cradleDiameter + 20)
        .scaleEffect(isLongPressing ? KairosMotion.pressScale : 1.0)
        .animation(KairosMotion.tactile, value: isLongPressing)
        .animation(KairosMotion.calmTransition, value: phase)
        .animation(KairosMotion.calmTransition, value: isMuted)
        .contentShape(Circle())
        .onTapGesture(count: 2) {
            triggerHaptic(.light)
            onToggleMute()
        }
        .onLongPressGesture(
            minimumDuration: 0.45,
            maximumDistance: 24,
            pressing: { pressing in
                isLongPressing = pressing
            },
            perform: {
                triggerHaptic(.medium)
                onCycleAudioMode()
            }
        )
        .onAppear {
            guard !reduceMotion else { return }
            withAnimation(KairosMotion.ambientBreath) {
                pulse = true
            }
        }
        .accessibilityElement(children: .ignore)
        .accessibilityLabel("Kairos 光环微件")
        .accessibilityValue(isMuted ? "\(phase.statusLine)，已静音" : phase.statusLine)
        .accessibilityHint("双击静音或恢复麦克风，长按切换收音模式")
    }

    private enum HapticStyle { case light, medium }

    private func triggerHaptic(_ style: HapticStyle) {
        #if canImport(UIKit)
        let generator = UIImpactFeedbackGenerator(style: style == .light ? .light : .medium)
        generator.impactOccurred()
        #endif
    }
}

#Preview("KairosGlassOrb · Light Listening") {
    ZStack {
        KairosCanvasBackdrop(isListening: true)
        KairosGlassOrb(phase: .listening, audioLevel: 0.42, isMuted: false)
    }
}

#Preview("KairosGlassOrb · Light Confirming") {
    ZStack {
        KairosCanvasBackdrop(accentIntensity: 0.9)
        KairosGlassOrb(phase: .confirming(actionSummary: "确认支付 ¥128", countdown: 3), audioLevel: 0, isMuted: false)
    }
}
