import CoreGraphics
import CoreMedia
import CoreText
import CoreVideo
import Foundation

/// Normalized target region in `[0, 1]` screen coordinates (origin at top-left).
public struct PiPHighlightRegion: Sendable, Equatable {
    public var x: Double
    public var y: Double
    public var width: Double
    public var height: Double

    public init(x: Double, y: Double, width: Double = 0, height: Double = 0) {
        self.x = min(1, max(0, x))
        self.y = min(1, max(0, y))
        self.width = min(1 - self.x, max(0, width))
        self.height = min(1 - self.y, max(0, height))
    }

    public var isPoint: Bool { width <= 0.001 && height <= 0.001 }
    public var centerX: Double { min(1, max(0, x + width * 0.5)) }
    public var centerY: Double { min(1, max(0, y + height * 0.5)) }
}

/// Snapshot rendered into the Picture-in-Picture floating annotation window.
public struct PiPAnnotationState: Sendable, Equatable {
    public var statusBadge: String
    public var text: String
    public var highlightRegion: PiPHighlightRegion?
    public var isUrgent: Bool
    public var footerText: String?

    public init(
        statusBadge: String,
        text: String,
        highlightRegion: PiPHighlightRegion? = nil,
        isUrgent: Bool = false,
        footerText: String? = nil
    ) {
        self.statusBadge = statusBadge
        self.text = text
        self.highlightRegion = highlightRegion
        self.isUrgent = isUrgent
        self.footerText = footerText
    }
}

/// Renders a restrained light-paper (`#F7F7F9`) 720×280 PiP frame combining:
/// - Left card: cropped local screenshot with crisp `#FF5A1F` red-box / target indicator
/// - Right column: multi-line Chinese annotation in high-contrast ink (`#1B1B1B`)
public struct KairosPiPAnnotationRenderer: Sendable {
    public let width: Int
    public let height: Int

    public init(width: Int = 720, height: Int = 280) {
        self.width = max(160, width)
        self.height = max(80, height)
    }

    /// Renders `state` and optional `screenshot` into a 32BGRA IOSurface-backed `CVPixelBuffer`.
    public func renderPixelBuffer(
        state: PiPAnnotationState,
        screenshot: CGImage?
    ) -> CVPixelBuffer? {
        let attrs: [CFString: Any] = [
            kCVPixelBufferCGImageCompatibilityKey: true,
            kCVPixelBufferCGBitmapContextCompatibilityKey: true,
            kCVPixelBufferIOSurfacePropertiesKey: [:] as CFDictionary,
        ]
        var pixelBuffer: CVPixelBuffer?
        let status = CVPixelBufferCreate(
            kCFAllocatorDefault,
            width,
            height,
            kCVPixelFormatType_32BGRA,
            attrs as CFDictionary,
            &pixelBuffer
        )
        guard status == kCVReturnSuccess, let buffer = pixelBuffer else { return nil }

        CVPixelBufferLockBaseAddress(buffer, [])
        defer { CVPixelBufferUnlockBaseAddress(buffer, []) }

        guard let baseAddress = CVPixelBufferGetBaseAddress(buffer) else { return nil }
        let bytesPerRow = CVPixelBufferGetBytesPerRow(buffer)
        let colorSpace = CGColorSpaceCreateDeviceRGB()
        let bitmapInfo = CGBitmapInfo.byteOrder32Little.rawValue | CGImageAlphaInfo.premultipliedFirst.rawValue
        guard let ctx = CGContext(
            data: baseAddress,
            width: width,
            height: height,
            bitsPerComponent: 8,
            bytesPerRow: bytesPerRow,
            space: colorSpace,
            bitmapInfo: bitmapInfo
        ) else {
            return nil
        }

        draw(state: state, screenshot: screenshot, into: ctx)
        return buffer
    }

    /// Renders `state` directly into a `CMSampleBuffer` marked for immediate display in `AVSampleBufferDisplayLayer`.
    public func renderSampleBuffer(
        state: PiPAnnotationState,
        screenshot: CGImage?,
        presentationTime: CMTime = CMTime(seconds: ProcessInfo.processInfo.systemUptime, preferredTimescale: 600)
    ) -> CMSampleBuffer? {
        guard let pixelBuffer = renderPixelBuffer(state: state, screenshot: screenshot) else {
            return nil
        }
        var formatDescription: CMVideoFormatDescription?
        let fmtStatus = CMVideoFormatDescriptionCreateForImageBuffer(
            allocator: kCFAllocatorDefault,
            imageBuffer: pixelBuffer,
            formatDescriptionOut: &formatDescription
        )
        guard fmtStatus == noErr, let format = formatDescription else { return nil }

        var timing = CMSampleTimingInfo(
            duration: CMTime(value: 1, timescale: 30),
            presentationTimeStamp: presentationTime,
            decodeTimeStamp: .invalid
        )
        var sampleBuffer: CMSampleBuffer?
        let sbStatus = CMSampleBufferCreateReadyWithImageBuffer(
            allocator: kCFAllocatorDefault,
            imageBuffer: pixelBuffer,
            formatDescription: format,
            sampleTiming: &timing,
            sampleBufferOut: &sampleBuffer
        )
        guard sbStatus == noErr, let sample = sampleBuffer else { return nil }

        if let attachments = CMSampleBufferGetSampleAttachmentsArray(sample, createIfNecessary: true) {
            let dict = unsafeBitCast(CFArrayGetValueAtIndex(attachments, 0), to: CFMutableDictionary.self)
            CFDictionarySetValue(
                dict,
                Unmanaged.passUnretained(kCMSampleAttachmentKey_DisplayImmediately).toOpaque(),
                Unmanaged.passUnretained(kCFBooleanTrue).toOpaque()
            )
        }
        return sample
    }

    // MARK: - Drawing

    private func draw(state: PiPAnnotationState, screenshot: CGImage?, into ctx: CGContext) {
        let w = CGFloat(width)
        let h = CGFloat(height)
        let canvas = CGRect(x: 0, y: 0, width: w, height: h)

        // 1. Warm paper-white canvas (#F7F7F9)
        ctx.setFillColor(Self.color(0xF7, 0xF7, 0xF9))
        ctx.fill(canvas)

        // Subtle outer hairline border (#E5E5EA)
        ctx.setStrokeColor(Self.color(0xE5, 0xE5, 0xEA))
        ctx.setLineWidth(2)
        ctx.stroke(canvas.insetBy(dx: 1, dy: 1))

        // 2. Left thumbnail / cropped red-box card
        let pad: CGFloat = 16
        let cardW: CGFloat = min(224, w * 0.32)
        let cardRect = CGRect(x: pad, y: pad, width: cardW, height: h - pad * 2)
        drawThumbnailCard(in: cardRect, screenshot: screenshot, region: state.highlightRegion, ctx: ctx)

        // 3. Right column: status badge + multi-line Chinese text + footer
        let textX = cardRect.maxX + 20
        let textW = max(80, w - textX - pad)

        // Top badge row (CoreGraphics origin is bottom-left)
        let badgeY = h - pad - 24
        let dotColor = (state.isUrgent || state.highlightRegion != nil)
            ? Self.color(0xFF, 0x5A, 0x1F)
            : Self.color(0x22, 0xC5, 0x5E)
        ctx.setFillColor(dotColor)
        ctx.fillEllipse(in: CGRect(x: textX, y: badgeY + 5, width: 10, height: 10))

        let badgeText = state.statusBadge.isEmpty ? "Kairos" : state.statusBadge
        drawSingleLine(
            badgeText,
            fontName: "PingFangSC-Medium",
            size: 16,
            color: Self.color(0x6E, 0x6E, 0x73),
            rect: CGRect(x: textX + 18, y: badgeY - 1, width: textW - 18, height: 24),
            ctx: ctx
        )

        // Subtle hairline divider below badge
        let dividerY = badgeY - 10
        ctx.setStrokeColor(Self.color(0xE8, 0xE8, 0xEC))
        ctx.setLineWidth(1)
        ctx.move(to: CGPoint(x: textX, y: dividerY))
        ctx.addLine(to: CGPoint(x: textX + textW, y: dividerY))
        ctx.strokePath()

        // Bottom footer
        let footerH: CGFloat = 22
        let footerY: CGFloat = pad
        let footer: String
        if let customFooter = state.footerText, !customFooter.isEmpty {
            footer = customFooter
        } else if let region = state.highlightRegion {
            let px = Int((region.centerX * 100).rounded())
            let py = Int((region.centerY * 100).rounded())
            footer = "目标位置 \(px)%, \(py)%"
        } else {
            footer = "Kairos 实时标注"
        }
        drawSingleLine(
            footer,
            fontName: "Menlo-Regular",
            size: 13,
            color: Self.color(0x8E, 0x8E, 0x93),
            rect: CGRect(x: textX, y: footerY, width: textW, height: footerH),
            ctx: ctx
        )

        // Main multi-line Chinese body
        let bodyBottom = footerY + footerH + 8
        let bodyTop = dividerY - 10
        let bodyRect = CGRect(x: textX, y: bodyBottom, width: textW, height: max(40, bodyTop - bodyBottom))
        let displayText = state.text.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty
            ? "等待模型指令与标注..."
            : state.text
        let fontSize: CGFloat = displayText.count > 44 ? 22 : 26
        drawMultilineText(
            displayText,
            fontSize: fontSize,
            color: Self.color(0x1B, 0x1B, 0x1B),
            rect: bodyRect,
            ctx: ctx
        )
    }

    private func drawThumbnailCard(
        in rect: CGRect,
        screenshot: CGImage?,
        region: PiPHighlightRegion?,
        ctx: CGContext
    ) {
        let radius: CGFloat = 18
        let clipPath = CGPath(roundedRect: rect, cornerWidth: radius, cornerHeight: radius, transform: nil)

        ctx.saveGState()
        ctx.addPath(clipPath)
        ctx.clip()

        // Card fill
        ctx.setFillColor(Self.color(0xFF, 0xFF, 0xFF))
        ctx.fill(rect)

        if let screenshot {
            let imgW = CGFloat(screenshot.width)
            let imgH = CGFloat(screenshot.height)
            if let region, imgW > 1, imgH > 1 {
                // Local zoomed crop around highlightRegion so red box is unmistakably clear
                let cardAspect = rect.width / max(1, rect.height)
                var cropNormW = max(region.width * 2.4, 0.42)
                var cropNormH = max(region.height * 2.4, 0.28)
                // Adjust crop aspect to match cardAspect in pixel space
                let currentPixelAspect = (cropNormW * imgW) / max(1, cropNormH * imgH)
                if currentPixelAspect < cardAspect {
                    cropNormW = min(1.0, (cropNormH * imgH * cardAspect) / imgW)
                } else {
                    cropNormH = min(1.0, (cropNormW * imgW / cardAspect) / imgH)
                }
                cropNormW = min(1.0, max(0.2, cropNormW))
                cropNormH = min(1.0, max(0.15, cropNormH))

                var cropX = region.centerX - cropNormW * 0.5
                var cropY = region.centerY - cropNormH * 0.5
                cropX = min(1.0 - cropNormW, max(0.0, cropX))
                cropY = min(1.0 - cropNormH, max(0.0, cropY))

                let pixelCrop = CGRect(
                    x: (cropX * imgW).rounded(.down),
                    y: (cropY * imgH).rounded(.down),
                    width: max(1, (cropNormW * imgW).rounded(.up)),
                    height: max(1, (cropNormH * imgH).rounded(.up))
                )
                let cropped = screenshot.cropping(to: pixelCrop) ?? screenshot
                ctx.interpolationQuality = .high
                ctx.draw(cropped, in: rect)

                // Subtle dark scrim only around edges isn't needed; draw crisp #FF5A1F highlight
                let localX = (region.x - cropX) / max(0.0001, cropNormW)
                let localY = (region.y - cropY) / max(0.0001, cropNormH)
                let localW = region.width / max(0.0001, cropNormW)
                let localH = region.height / max(0.0001, cropNormH)

                // Convert top-left local coords into CoreGraphics bottom-left coords inside `rect`
                if region.isPoint {
                    let cx = rect.minX + CGFloat(localX) * rect.width
                    let cy = rect.maxY - CGFloat(localY) * rect.height
                    drawPointIndicator(at: CGPoint(x: cx, y: cy), ctx: ctx)
                } else {
                    let boxW = max(18, CGFloat(localW) * rect.width)
                    let boxH = max(18, CGFloat(localH) * rect.height)
                    let boxX = rect.minX + CGFloat(localX) * rect.width
                    let boxY = rect.maxY - CGFloat(localY) * rect.height - boxH
                    let boxRect = CGRect(x: boxX, y: boxY, width: boxW, height: boxH).intersection(rect.insetBy(dx: 4, dy: 4))
                    drawRectHighlight(boxRect.isNull ? rect.insetBy(dx: 24, dy: 24) : boxRect, ctx: ctx)
                }
            } else {
                // Full preview fitted cleanly into card
                ctx.interpolationQuality = .high
                let drawRect = aspectFillRect(imageSize: CGSize(width: imgW, height: imgH), in: rect)
                ctx.draw(screenshot, in: drawRect)
            }
        } else {
            // Minimal paper placeholder when no screenshot has arrived yet
            ctx.setFillColor(Self.color(0xF1, 0xF1, 0xF4))
            ctx.fill(rect)
            let center = CGPoint(x: rect.midX, y: rect.midY + 12)
            drawPointIndicator(at: center, ctx: ctx)
            drawSingleLine(
                "实时画面",
                fontName: "PingFangSC-Medium",
                size: 14,
                color: Self.color(0x8E, 0x8E, 0x93),
                rect: CGRect(x: rect.minX + 12, y: rect.minY + 26, width: rect.width - 24, height: 22),
                alignment: .center,
                ctx: ctx
            )
        }

        ctx.restoreGState()

        // Crisp 1pt hairline border around card
        ctx.saveGState()
        ctx.addPath(clipPath)
        ctx.setStrokeColor(Self.color(0xDD, 0xDD, 0xE2))
        ctx.setLineWidth(1.5)
        ctx.strokePath()
        ctx.restoreGState()
    }

    private func drawRectHighlight(_ rect: CGRect, ctx: CGContext) {
        let path = CGPath(roundedRect: rect, cornerWidth: 8, cornerHeight: 8, transform: nil)
        ctx.saveGState()
        ctx.addPath(path)
        ctx.setFillColor(Self.color(0xFF, 0x5A, 0x1F, alpha: 0.14))
        ctx.fillPath()

        ctx.addPath(path)
        ctx.setStrokeColor(Self.color(0xFF, 0x5A, 0x1F, alpha: 0.35))
        ctx.setLineWidth(7)
        ctx.strokePath()

        ctx.addPath(path)
        ctx.setStrokeColor(Self.color(0xFF, 0x5A, 0x1F))
        ctx.setLineWidth(3)
        ctx.strokePath()
        ctx.restoreGState()
    }

    private func drawPointIndicator(at center: CGPoint, ctx: CGContext) {
        ctx.saveGState()
        let outer = CGRect(x: center.x - 18, y: center.y - 18, width: 36, height: 36)
        ctx.setFillColor(Self.color(0xFF, 0x5A, 0x1F, alpha: 0.18))
        ctx.fillEllipse(in: outer)
        ctx.setStrokeColor(Self.color(0xFF, 0x5A, 0x1F))
        ctx.setLineWidth(2.5)
        ctx.strokeEllipse(in: outer)

        let inner = CGRect(x: center.x - 6, y: center.y - 6, width: 12, height: 12)
        ctx.setFillColor(Self.color(0xFF, 0x5A, 0x1F))
        ctx.fillEllipse(in: inner)
        ctx.setStrokeColor(Self.color(0xFF, 0xFF, 0xFF))
        ctx.setLineWidth(2)
        ctx.strokeEllipse(in: inner)
        ctx.restoreGState()
    }

    private func drawSingleLine(
        _ text: String,
        fontName: String,
        size: CGFloat,
        color: CGColor,
        rect: CGRect,
        alignment: CTTextAlignment = .left,
        ctx: CGContext
    ) {
        let font = CTFontCreateWithName(fontName as CFString, size, nil)
        var align = alignment
        let paragraph = withUnsafePointer(to: &align) { ptr in
            var settings = [
                CTParagraphStyleSetting(
                    spec: .alignment,
                    valueSize: MemoryLayout<CTTextAlignment>.size,
                    value: ptr
                )
            ]
            return CTParagraphStyleCreate(&settings, settings.count)
        }
        let attrs: [CFString: Any] = [
            kCTFontAttributeName: font,
            kCTForegroundColorAttributeName: color,
            kCTParagraphStyleAttributeName: paragraph,
        ]
        let attrStr = CFAttributedStringCreate(kCFAllocatorDefault, text as CFString, attrs as CFDictionary)!
        let framesetter = CTFramesetterCreateWithAttributedString(attrStr)
        let path = CGPath(rect: rect, transform: nil)
        let frame = CTFramesetterCreateFrame(framesetter, CFRange(location: 0, length: 0), path, nil)
        ctx.saveGState()
        ctx.textMatrix = .identity
        CTFrameDraw(frame, ctx)
        ctx.restoreGState()
    }

    private func drawMultilineText(
        _ text: String,
        fontSize: CGFloat,
        color: CGColor,
        rect: CGRect,
        ctx: CGContext
    ) {
        let font = CTFontCreateWithName("PingFangSC-Semibold" as CFString, fontSize, nil)
        var lineSpacing: CGFloat = 6
        var lineBreak = CTLineBreakMode.byCharWrapping
        let paragraph = withUnsafePointer(to: &lineSpacing) { spPtr in
            withUnsafePointer(to: &lineBreak) { lbPtr in
                var settings = [
                    CTParagraphStyleSetting(
                        spec: .lineSpacingAdjustment,
                        valueSize: MemoryLayout<CGFloat>.size,
                        value: spPtr
                    ),
                    CTParagraphStyleSetting(
                        spec: .lineBreakMode,
                        valueSize: MemoryLayout<CTLineBreakMode>.size,
                        value: lbPtr
                    ),
                ]
                return CTParagraphStyleCreate(&settings, settings.count)
            }
        }
        let attrs: [CFString: Any] = [
            kCTFontAttributeName: font,
            kCTForegroundColorAttributeName: color,
            kCTParagraphStyleAttributeName: paragraph,
        ]
        let attrStr = CFAttributedStringCreate(kCFAllocatorDefault, text as CFString, attrs as CFDictionary)!
        let framesetter = CTFramesetterCreateWithAttributedString(attrStr)
        let path = CGPath(rect: rect, transform: nil)
        let frame = CTFramesetterCreateFrame(framesetter, CFRange(location: 0, length: 0), path, nil)
        ctx.saveGState()
        ctx.textMatrix = .identity
        CTFrameDraw(frame, ctx)
        ctx.restoreGState()
    }

    private func aspectFillRect(imageSize: CGSize, in bounds: CGRect) -> CGRect {
        guard imageSize.width > 0, imageSize.height > 0 else { return bounds }
        let scale = max(bounds.width / imageSize.width, bounds.height / imageSize.height)
        let drawW = imageSize.width * scale
        let drawH = imageSize.height * scale
        return CGRect(
            x: bounds.midX - drawW * 0.5,
            y: bounds.midY - drawH * 0.5,
            width: drawW,
            height: drawH
        )
    }

    private static func color(_ r: UInt8, _ g: UInt8, _ b: UInt8, alpha: CGFloat = 1.0) -> CGColor {
        CGColor(
            colorSpace: CGColorSpaceCreateDeviceRGB(),
            components: [CGFloat(r) / 255.0, CGFloat(g) / 255.0, CGFloat(b) / 255.0, alpha]
        )!
    }
}
