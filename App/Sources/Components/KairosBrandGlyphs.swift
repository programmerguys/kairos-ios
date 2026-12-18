import SwiftUI

/// Kairos' provider and capability glyphs:
/// - Official provider brand marks (`BrandOpenAI`, `BrandQwen`, `BrandGemini`, `BrandFishAudio`)
///   from LobeHub Icons (`@lobehub/icons`, MIT) bundled as adaptive light/dark Image Sets in
///   `Assets.xcassets`.
/// - Capability icons (Mac mini local node, voice, loopback, recording) drawn with SF Symbols and
///   clean geometric strokes.
enum KairosBrandGlyph: Hashable, Sendable {
    case chatGPT
    case qwen
    case gemini
    case macMini
    case fishAudio
    case nativeVoice
    case onDeviceVoice
    case loopback
    case recording
    case iPhone
    case key

    static func brain(_ id: KairosBrainID) -> KairosBrandGlyph {
        switch id {
        case .chatgptSkydive: .chatGPT
        case .aliyunQwenOmni: .qwen
        case .geminiLiveDuplex: .gemini
        case .macMiniLocal: .macMini
        }
    }

    static func voice(_ engine: KairosVoiceEngine) -> KairosBrandGlyph {
        switch engine {
        case .native: .nativeVoice
        case .localTTS: .onDeviceVoice
        case .fishAudio: .fishAudio
        }
    }

    /// Soft wash behind the mark inside a tile.
    fileprivate var wash: Color {
        switch self {
        case .chatGPT, .macMini, .nativeVoice, .onDeviceVoice, .iPhone, .key:
            Color.kairosAdaptiveHex(light: 0x1B1B1B, lightAlpha: 0.05, dark: 0xFFFFFF, darkAlpha: 0.08)
        case .qwen: Color.kairosAdaptiveHex(light: 0x615CED, lightAlpha: 0.10, dark: 0x8E8AFF, darkAlpha: 0.18)
        case .gemini: Color.kairosAdaptiveHex(light: 0x4C8DF6, lightAlpha: 0.10, dark: 0x7BAAFF, darkAlpha: 0.18)
        case .fishAudio: Color.kairosAdaptiveHex(light: 0x14A7A0, lightAlpha: 0.10, dark: 0x3BD1C8, darkAlpha: 0.18)
        case .loopback: Color.kairosAdaptiveHex(light: 0x36A246, lightAlpha: 0.10, dark: 0x64CE74, darkAlpha: 0.18)
        case .recording: Color.kairosAdaptiveHex(light: 0xFF5A1F, lightAlpha: 0.10, dark: 0xFF713E, darkAlpha: 0.18)
        }
    }
}

// MARK: - Rendering

/// The bare mark, `size` points square.
struct KairosGlyphMark: View {
    let glyph: KairosBrandGlyph
    var size: CGFloat = 18

    var body: some View {
        mark
            .frame(width: size, height: size)
            .accessibilityHidden(true)
    }

    @ViewBuilder private var mark: some View {
        let line = max(1.2, size * 0.085)
        switch glyph {
        case .chatGPT:
            Image("BrandOpenAI")
                .resizable()
                .interpolation(.high)
                .scaledToFit()
        case .qwen:
            Image("BrandQwen")
                .resizable()
                .interpolation(.high)
                .scaledToFit()
        case .gemini:
            Image("BrandGemini")
                .resizable()
                .interpolation(.high)
                .scaledToFit()
        case .macMini:
            ZStack {
                DesktopNodeGlyph()
                    .stroke(KairosTheme.ink, style: StrokeStyle(lineWidth: line, lineCap: .round, lineJoin: .round))
                Circle()
                    .fill(KairosTheme.statusGreenStrong)
                    .frame(width: size * 0.11, height: size * 0.11)
                    .offset(x: size * 0.26, y: size * 0.07)
            }
        case .fishAudio:
            Image("BrandFishAudio")
                .resizable()
                .interpolation(.high)
                .scaledToFit()
        case .nativeVoice:
            SoundBars(count: 5, heights: [0.3, 0.62, 1.0, 0.62, 0.3])
                .stroke(KairosTheme.ink, style: StrokeStyle(lineWidth: line, lineCap: .round))
                .padding(size * 0.06)
        case .onDeviceVoice:
            Image(systemName: "speaker.wave.2.fill")
                .resizable().scaledToFit()
                .foregroundStyle(KairosTheme.ink)
        case .loopback:
            Lemniscate()
                .stroke(LinearGradient(colors: [KairosTheme.statusGreenStrong, Color.kairosHex(0x14A7A0)],
                                       startPoint: .leading, endPoint: .trailing),
                        style: StrokeStyle(lineWidth: line, lineCap: .round, lineJoin: .round))
        case .recording:
            ZStack {
                Circle().stroke(KairosTheme.accentOrange, lineWidth: line)
                Circle().fill(KairosTheme.accentOrange).padding(size * 0.26)
            }
            .padding(size * 0.04)
        case .iPhone:
            Image(systemName: "iphone.gen3").resizable().scaledToFit().foregroundStyle(KairosTheme.ink)
        case .key:
            Image(systemName: "key.fill").resizable().scaledToFit().foregroundStyle(KairosTheme.ink)
        }
    }
}

/// The mark on a small continuous-corner tile with a hairline: used in cards and group headers.
struct KairosGlyphTile: View {
    let glyph: KairosBrandGlyph
    var size: CGFloat = 30

    var body: some View {
        KairosGlyphMark(glyph: glyph, size: size * 0.58)
            .frame(width: size, height: size)
            .background(glyph.wash, in: RoundedRectangle(cornerRadius: size * 0.30, style: .continuous))
            .overlay(
                RoundedRectangle(cornerRadius: size * 0.30, style: .continuous)
                    .strokeBorder(KairosTheme.hairlineStroke, lineWidth: KairosTheme.strokeWidth)
            )
    }
}

// MARK: - Shapes (unit square, scaled to `rect`)

private extension CGRect {
    func p(_ x: CGFloat, _ y: CGFloat) -> CGPoint { CGPoint(x: minX + x * width, y: minY + y * height) }
}

/// A low desktop unit seen from the front: body, top bevel and a front slot.
private struct DesktopNodeGlyph: Shape {
    func path(in rect: CGRect) -> Path {
        var path = Path(roundedRect: CGRect(x: rect.minX + rect.width * 0.06, y: rect.minY + rect.height * 0.32,
                                            width: rect.width * 0.88, height: rect.height * 0.40),
                        cornerRadius: rect.width * 0.12, style: .continuous)
        path.move(to: rect.p(0.22, 0.57))
        path.addLine(to: rect.p(0.48, 0.57))
        path.move(to: rect.p(0.30, 0.84))
        path.addLine(to: rect.p(0.70, 0.84))
        return path
    }
}

/// Vertical rounded bars, centred, heights as fractions of the rect.
private struct SoundBars: Shape {
    let count: Int
    let heights: [CGFloat]
    func path(in rect: CGRect) -> Path {
        var path = Path()
        for i in 0..<count {
            let x = rect.minX + rect.width * (CGFloat(i) + 0.5) / CGFloat(count)
            let h = rect.height * heights[min(i, heights.count - 1)]
            path.move(to: CGPoint(x: x, y: rect.midY - h / 2))
            path.addLine(to: CGPoint(x: x, y: rect.midY + h / 2))
        }
        return path
    }
}

/// A figure-eight loop: the two channels of the loopback meeting in the middle.
private struct Lemniscate: Shape {
    func path(in rect: CGRect) -> Path {
        var path = Path()
        let a = rect.width * 0.46
        let c = CGPoint(x: rect.midX, y: rect.midY)
        for step in 0...96 {
            let t = CGFloat(step) / 96 * 2 * .pi
            let d = 1 + sin(t) * sin(t)
            let point = CGPoint(x: c.x + a * cos(t) / d, y: c.y + a * sin(t) * cos(t) / d * 1.25)
            step == 0 ? path.move(to: point) : path.addLine(to: point)
        }
        path.closeSubpath()
        return path
    }
}

#Preview("Glyphs") {
    let all: [KairosBrandGlyph] = [.chatGPT, .qwen, .gemini, .macMini, .fishAudio, .nativeVoice, .onDeviceVoice, .loopback, .recording]
    HStack(spacing: 10) { ForEach(all, id: \.self) { KairosGlyphTile(glyph: $0) } }
        .padding()
        .background(KairosTheme.page)
}
