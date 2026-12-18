import SwiftUI

#if canImport(UIKit)
import UIKit
#endif

// MARK: - Adaptive Color Helper

extension Color {
    static func kairosAdaptive(
        light: (r: CGFloat, g: CGFloat, b: CGFloat, a: CGFloat),
        dark: (r: CGFloat, g: CGFloat, b: CGFloat, a: CGFloat)
    ) -> Color {
        #if canImport(UIKit)
        Color(
            UIColor { traits in
                let c = traits.userInterfaceStyle == .dark ? dark : light
                return UIColor(red: c.r, green: c.g, blue: c.b, alpha: c.a)
            }
        )
        #else
        Color(red: Double(light.r), green: Double(light.g), blue: Double(light.b), opacity: Double(light.a))
        #endif
    }

    static func kairosHex(_ hex: UInt32, alpha: Double = 1.0) -> Color {
        Color(
            red: Double((hex >> 16) & 0xFF) / 255.0,
            green: Double((hex >> 8) & 0xFF) / 255.0,
            blue: Double(hex & 0xFF) / 255.0,
            opacity: alpha
        )
    }

    static func kairosAdaptiveHex(
        light: UInt32,
        lightAlpha: CGFloat = 1.0,
        dark: UInt32,
        darkAlpha: CGFloat = 1.0
    ) -> Color {
        kairosAdaptive(
            light: (
                CGFloat((light >> 16) & 0xFF) / 255.0,
                CGFloat((light >> 8) & 0xFF) / 255.0,
                CGFloat(light & 0xFF) / 255.0,
                lightAlpha
            ),
            dark: (
                CGFloat((dark >> 16) & 0xFF) / 255.0,
                CGFloat((dark >> 8) & 0xFF) / 255.0,
                CGFloat(dark & 0xFF) / 255.0,
                darkAlpha
            )
        )
    }
}

// MARK: - Kairos Design Tokens (UI v2)

/// Kairos UI v2 design system:
/// - Light-first alabaster paper canvas (`#F1F1F3`) with crisp white (`#FFFFFF`) 24pt cards
///   and 92% translucent floating capsules; graceful adaptive dark palette without naive inversion.
/// - Authoritative charcoal ink (`#1B1B1B`) for primary actions and restrained vermilion (`#FF5A1F`)
///   reserved strictly for attention signals, active cues, and high-risk confirmations.
/// - 1pt hairline borders, diffused soft shadows, generous breathing space, and tabular numerics.
public enum KairosTheme {
    // MARK: Surfaces & Canvas

    /// Outer structural canvas (#E3E3E3 light / #0D0D0F dark).
    public static let canvas = Color.kairosAdaptiveHex(light: 0xE3E3E3, dark: 0x0D0D0F)

    /// Primary page wall (#F1F1F3 light / #111113 dark) — light paper tone that respects the status bar.
    public static let page = Color.kairosAdaptiveHex(light: 0xF1F1F3, dark: 0x111113)

    /// Primary elevated card surface (#FFFFFF light / #18181B dark).
    public static let surface = Color.kairosAdaptiveHex(light: 0xFFFFFF, dark: 0x18181B)

    /// Selected or nested elevated card surface (#FFFFFF light / #202024 dark).
    public static let surfaceElevated = Color.kairosAdaptiveHex(light: 0xFFFFFF, dark: 0x202024)

    /// 92% translucent frosted paper glass for floating capsules and docks.
    public static let floatingGlass = Color.kairosAdaptiveHex(
        light: 0xFFFFFF, lightAlpha: 0.92,
        dark: 0x1E1E21, darkAlpha: 0.92
    )

    /// Softer 80% translucent glass for transient hints and secondary chips.
    public static let floatingGlassSoft = Color.kairosAdaptiveHex(
        light: 0xFFFFFF, lightAlpha: 0.80,
        dark: 0x26262A, darkAlpha: 0.78
    )

    // MARK: Ink & Text Hierarchy (92% / 64% / 48% / 36%)

    /// Authoritative primary ink (#1B1B1B light / #F2F2F2 dark).
    public static let ink = Color.kairosAdaptiveHex(light: 0x1B1B1B, dark: 0xF2F2F2)

    /// Inverse foreground placed atop ink surfaces (#FFFFFF light / #141416 dark).
    public static let onInk = Color.kairosAdaptiveHex(light: 0xFFFFFF, dark: 0x141416)

    /// Primary body & title text (92% ink).
    public static let textPrimary = Color.kairosAdaptiveHex(
        light: 0x000000, lightAlpha: 0.92,
        dark: 0xFFFFFF, darkAlpha: 0.92
    )

    /// Secondary descriptive text (64% ink).
    public static let textSecondary = Color.kairosAdaptiveHex(
        light: 0x000000, lightAlpha: 0.64,
        dark: 0xFFFFFF, darkAlpha: 0.64
    )

    /// Tertiary metadata & captions (48% ink).
    public static let textTertiary = Color.kairosAdaptiveHex(
        light: 0x000000, lightAlpha: 0.48,
        dark: 0xFFFFFF, darkAlpha: 0.48
    )

    /// Quaternary whisper hints & inactive glyphs (36% ink).
    public static let textQuaternary = Color.kairosAdaptiveHex(
        light: 0x000000, lightAlpha: 0.36,
        dark: 0xFFFFFF, darkAlpha: 0.36
    )

    // MARK: Borders & Subtle Fills

    /// Precision 1pt hairline border (8% black / 8% white).
    public static let hairlineStroke = Color.kairosAdaptiveHex(
        light: 0x000000, lightAlpha: 0.08,
        dark: 0xFFFFFF, darkAlpha: 0.08
    )

    /// Emphasized 1pt hairline for active or focused controls (16% black / 16% white).
    public static let hairlineStrong = Color.kairosAdaptiveHex(
        light: 0x000000, lightAlpha: 0.16,
        dark: 0xFFFFFF, darkAlpha: 0.16
    )

    /// Subtle control fill for neutral pills and inputs (6% black / 8% white).
    public static let controlFill = Color.kairosAdaptiveHex(
        light: 0x000000, lightAlpha: 0.06,
        dark: 0xFFFFFF, darkAlpha: 0.08
    )

    /// Barely-there recessed tile surface (4% black / 4% white).
    public static let subtleFill = Color.kairosAdaptiveHex(
        light: 0x000000, lightAlpha: 0.04,
        dark: 0xFFFFFF, darkAlpha: 0.04
    )

    /// Crisp top specular edge for floating white glass capsules.
    public static let specularRim = Color.kairosAdaptiveHex(
        light: 0xFFFFFF, lightAlpha: 0.95,
        dark: 0xFFFFFF, darkAlpha: 0.14
    )

    // MARK: Brand & Attention Accent (Restrained)

    /// Signature warm vermilion accent (#FF5A1F) — reserved for status dots, active cues, and confirmations.
    public static let accentOrange = Color.kairosHex(0xFF5A1F)

    /// Pressed vermilion state (#E94E17).
    public static let accentOrangePressed = Color.kairosHex(0xE94E17)

    /// Soft vermilion highlight (#FF713E).
    public static let accentOrangeHighlight = Color.kairosHex(0xFF713E)

    /// Tinted vermilion chip background.
    public static let accentOrangeSurface = Color.kairosAdaptiveHex(
        light: 0xFF5A1F, lightAlpha: 0.10,
        dark: 0xFF5A1F, darkAlpha: 0.18
    )

    // MARK: Semantic Status

    /// Active / completed progress green (#64CE74).
    public static let statusGreen = Color.kairosHex(0x64CE74)

    /// High-contrast green for icons and labels on light surfaces (#36A246).
    public static let statusGreenStrong = Color.kairosHex(0x36A246)

    /// Soft green pill surface (#A6F0B2 tint light / #26332B dark).
    public static let statusGreenSurface = Color.kairosAdaptiveHex(
        light: 0xA6F0B2, lightAlpha: 0.36,
        dark: 0x26332B, darkAlpha: 1.0
    )

    /// Restrained semantic crimson for errors & destructive actions (#CC2A4A).
    public static let statusError = Color.kairosHex(0xCC2A4A)

    /// Tinted error surface (8% crimson light / 16% dark).
    public static let statusErrorSurface = Color.kairosAdaptiveHex(
        light: 0xCC2A4A, lightAlpha: 0.08,
        dark: 0xCC2A4A, darkAlpha: 0.16
    )

    /// Paused / queued / waiting indicator.
    public static let statusWaiting = textTertiary

    // MARK: Soft Ambient Pastels (Whisper-Quiet Canvas Breath)

    /// Soft sky mist for listening breath (#C5DCEF light / #22303B dark).
    public static let auraMist = Color.kairosAdaptiveHex(light: 0xC5DCEF, dark: 0x22303B)

    /// Warm peach for thinking / confirming breath (#F3CEB9 light / #3A2C24 dark).
    public static let auraPeach = Color.kairosAdaptiveHex(light: 0xF3CEB9, dark: 0x3A2C24)

    /// Soft sage for calm idle harmony (#C4DFCB light / #26332B dark).
    public static let auraSage = Color.kairosAdaptiveHex(light: 0xC4DFCB, dark: 0x26332B)

    // MARK: Geometry & Spacing Metrics

    /// Warm 24pt continuous corner radius for primary cards and sheets.
    public static let cardCornerRadius: CGFloat = 24
    /// Secondary nested container radius.
    public static let nestedCornerRadius: CGFloat = 16
    /// Compact metric tile & input field radius.
    public static let metricCornerRadius: CGFloat = 12
    /// Floating bottom dock radius.
    public static let dockCornerRadius: CGFloat = 32
    /// Full capsule radius.
    public static let capsuleCornerRadius: CGFloat = 999
    /// Hairline stroke width.
    public static let strokeWidth: CGFloat = 1
    /// Standard mobile screen horizontal gutter.
    public static let screenGutter: CGFloat = 16
    /// Standard vertical item gap.
    public static let itemGap: CGFloat = 12
    /// Minimum touch target for icon buttons.
    public static let minTouchTarget: CGFloat = 48
}

// MARK: - Motion Curves (Restrained Profile)

public enum KairosMotion {
    /// Smooth damped spring for drawers and progressive disclosures (~320ms feel).
    public static let sheetSpring = Animation.spring(response: 0.36, dampingFraction: 0.88, blendDuration: 0.08)

    /// Crisp tactile spring for selection and dock controls (~240ms feel).
    public static let tactile = Animation.spring(response: 0.24, dampingFraction: 0.82)

    /// Quick press response (120ms).
    public static let press = Animation.easeOut(duration: 0.12)

    /// Calm state transition for status text, dots, and transient hints (220ms).
    public static let calmTransition = Animation.easeInOut(duration: 0.22)

    /// Slow restrained ambient breath (2.6s).
    public static let ambientBreath = Animation.easeInOut(duration: 2.6).repeatForever(autoreverses: true)

    /// Standard press scale feedback.
    public static let pressScale: CGFloat = 0.97
}

// MARK: - Typography

public enum KairosTypography {
    /// Page / hero display heading (24pt Regular).
    public static let heading = Font.system(size: 24, weight: .regular, design: .default)
    /// Context / navigation header title (18pt Medium).
    public static let contextTitle = Font.system(size: 18, weight: .medium, design: .default)
    /// Primary body & label (16pt Regular / Medium).
    public static let body = Font.system(size: 16, weight: .regular, design: .default)
    public static let label = Font.system(size: 16, weight: .medium, design: .default)
    /// Top status capsule label (14pt Medium).
    public static let statusCapsule = Font.system(size: 14, weight: .medium, design: .default)
    /// Restrained single-line live status readout beneath the orb (15pt Regular).
    public static let liveStatus = Font.system(size: 15, weight: .regular, design: .default)
    /// Section overline / header (12pt Medium, subtle tracking applied at call site).
    public static let sectionTitle = Font.system(size: 12, weight: .medium, design: .default)
    /// Card title (15pt Semibold).
    public static let cardTitle = Font.system(size: 15, weight: .semibold, design: .default)
    /// Card metadata & secondary description (13pt Regular).
    public static let cardSubtitle = Font.system(size: 13, weight: .regular, design: .default)
    /// Compact tabular numeric readout for quotas, costs, and rates.
    public static let metricMono = Font.system(size: 12, weight: .medium, design: .monospaced).monospacedDigit()
    /// Prominent tabular numeric readout for ledger KPIs.
    public static let metricHero = Font.system(size: 18, weight: .semibold, design: .monospaced).monospacedDigit()
    /// Micro status badges and chips (11pt Medium).
    public static let microBadge = Font.system(size: 11, weight: .medium, design: .default)
}

// MARK: - Paper Card & Floating Capsule Modifiers

/// Warm 24pt crisp white card with 1pt hairline border and soft diffused elevation shadow.
public struct KairosPaperCardModifier: ViewModifier {
    @Environment(\.colorScheme) private var colorScheme

    let cornerRadius: CGFloat
    let fillColor: Color
    let borderColor: Color
    let borderWidth: CGFloat

    public func body(content: Content) -> some View {
        let shape = RoundedRectangle(cornerRadius: cornerRadius, style: .continuous)
        content
            .background(shape.fill(fillColor))
            .overlay(shape.strokeBorder(borderColor, lineWidth: borderWidth))
            .clipShape(shape)
            .shadow(
                color: colorScheme == .dark ? Color.black.opacity(0.32) : Color.black.opacity(0.04),
                radius: colorScheme == .dark ? 8 : 3,
                x: 0,
                y: colorScheme == .dark ? 4 : 1
            )
    }
}

/// 92% translucent floating capsule with crisp specular rim and gentle diffused float shadow.
public struct KairosFloatingCapsuleModifier: ViewModifier {
    @Environment(\.colorScheme) private var colorScheme

    let fillColor: Color
    let borderColor: Color
    let borderWidth: CGFloat
    let elevated: Bool

    public func body(content: Content) -> some View {
        let shape = Capsule(style: .continuous)
        content
            .background {
                ZStack {
                    shape.fill(.ultraThinMaterial)
                    shape.fill(fillColor)
                }
            }
            .overlay {
                shape.strokeBorder(borderColor, lineWidth: borderWidth)
            }
            .clipShape(shape)
            .shadow(
                color: colorScheme == .dark
                    ? Color.black.opacity(elevated ? 0.55 : 0.35)
                    : Color.black.opacity(elevated ? 0.10 : 0.05),
                radius: elevated ? 18 : 8,
                x: 0,
                y: elevated ? 8 : 2
            )
            .shadow(
                color: colorScheme == .dark ? .clear : Color.black.opacity(0.04),
                radius: 3,
                x: 0,
                y: 1
            )
    }
}

/// Subtle tactile press style matching the restrained 0.97 scale motion profile.
public struct KairosTactileButtonStyle: ButtonStyle {
    public init() {}

    public func makeBody(configuration: Configuration) -> some View {
        configuration.label
            .scaleEffect(configuration.isPressed ? KairosMotion.pressScale : 1.0)
            .animation(KairosMotion.press, value: configuration.isPressed)
    }
}

public extension View {
    /// Applies Kairos UI v2 crisp paper card styling (default 24pt radius, 1pt hairline, diffused shadow).
    func kairosPaperCard(
        cornerRadius: CGFloat = KairosTheme.cardCornerRadius,
        fill: Color = KairosTheme.surface,
        borderColor: Color = KairosTheme.hairlineStroke,
        borderWidth: CGFloat = KairosTheme.strokeWidth
    ) -> some View {
        modifier(
            KairosPaperCardModifier(
                cornerRadius: cornerRadius,
                fillColor: fill,
                borderColor: borderColor,
                borderWidth: borderWidth
            )
        )
    }

    /// Applies Kairos UI v2 translucent 92% white floating capsule styling.
    func kairosFloatingCapsule(
        fill: Color = KairosTheme.floatingGlass,
        borderColor: Color = KairosTheme.hairlineStroke,
        borderWidth: CGFloat = KairosTheme.strokeWidth,
        elevated: Bool = false
    ) -> some View {
        modifier(
            KairosFloatingCapsuleModifier(
                fillColor: fill,
                borderColor: borderColor,
                borderWidth: borderWidth,
                elevated: elevated
            )
        )
    }
}

// MARK: - Adaptive Paper-Craft Canvas Backdrop

/// Translucent warm-neutral paper canvas (`#F1F1F3` light / `#111113` dark) with an
/// ultra-subtle ambient aura centered behind the orb. Never darkens or swallows the status bar.
public struct KairosCanvasBackdrop: View {
    @Environment(\.colorScheme) private var colorScheme

    public var accentIntensity: Double = 0.0
    public var isListening: Bool = false

    public init(accentIntensity: Double = 0.0, isListening: Bool = false) {
        self.accentIntensity = accentIntensity
        self.isListening = isListening
    }

    public var body: some View {
        ZStack {
            KairosTheme.page
                .ignoresSafeArea()

            // Soft gallery-paper top light wash (gives effortless depth in light mode)
            LinearGradient(
                colors: [
                    colorScheme == .dark ? Color.white.opacity(0.025) : Color.white.opacity(0.55),
                    Color.clear
                ],
                startPoint: .top,
                endPoint: .center
            )
            .ignoresSafeArea()

            // Whisper-quiet neutral / mist ambient aura behind the center orb
            RadialGradient(
                colors: [
                    (isListening ? KairosTheme.auraMist : KairosTheme.auraSage)
                        .opacity(colorScheme == .dark ? 0.22 : 0.34),
                    Color.clear
                ],
                center: .init(x: 0.5, y: 0.43),
                startRadius: 20,
                endRadius: 260
            )
            .ignoresSafeArea()

            // Warm vermilion-peach breath only during thinking / high-risk confirmation
            if accentIntensity > 0.001 {
                RadialGradient(
                    colors: [
                        KairosTheme.auraPeach.opacity((colorScheme == .dark ? 0.30 : 0.48) * accentIntensity),
                        KairosTheme.accentOrange.opacity((colorScheme == .dark ? 0.10 : 0.07) * accentIntensity),
                        Color.clear
                    ],
                    center: .init(x: 0.5, y: 0.43),
                    startRadius: 16,
                    endRadius: 250
                )
                .ignoresSafeArea()
            }
        }
        .allowsHitTesting(false)
    }
}
