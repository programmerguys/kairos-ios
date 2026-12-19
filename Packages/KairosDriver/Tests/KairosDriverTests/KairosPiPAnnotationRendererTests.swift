import CoreGraphics
import CoreMedia
import CoreVideo
import Foundation
import Testing
@testable import KairosDriver

struct KairosPiPAnnotationRendererTests {
    private func makeTestScreenshot(width: Int = 360, height: Int = 780) -> CGImage {
        let colorSpace = CGColorSpaceCreateDeviceRGB()
        let ctx = CGContext(
            data: nil,
            width: width,
            height: height,
            bitsPerComponent: 8,
            bytesPerRow: width * 4,
            space: colorSpace,
            bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue
        )!
        // Clean light-gray background so #FF5A1F highlight pixels stand out unambiguously
        ctx.setFillColor(red: 0.90, green: 0.90, blue: 0.92, alpha: 1.0)
        ctx.fill(CGRect(x: 0, y: 0, width: width, height: height))
        return ctx.makeImage()!
    }

    @Test("Renders 720x280 pixel buffer with vermilion red-box highlight and multi-line Chinese text")
    func rendersRedBoxAndChineseText() {
        let renderer = KairosPiPAnnotationRenderer(width: 720, height: 280)
        let screenshot = makeTestScreenshot()
        let state = PiPAnnotationState(
            statusBadge: "Kairos · 指示区域",
            text: "已为你找到目标按钮，点击右上角「发送」即可提交当前表单内容，请确认是否继续。",
            highlightRegion: PiPHighlightRegion(x: 0.25, y: 0.30, width: 0.30, height: 0.14),
            isUrgent: true,
            footerText: "ChatGPT Skydive"
        )

        let pixelBuffer = renderer.renderPixelBuffer(state: state, screenshot: screenshot)
        #expect(pixelBuffer != nil)
        guard let buffer = pixelBuffer else { return }

        #expect(CVPixelBufferGetWidth(buffer) == 720)
        #expect(CVPixelBufferGetHeight(buffer) == 280)
        #expect(CVPixelBufferGetPixelFormatType(buffer) == kCVPixelFormatType_32BGRA)

        CVPixelBufferLockBaseAddress(buffer, .readOnly)
        defer { CVPixelBufferUnlockBaseAddress(buffer, .readOnly) }
        guard let base = CVPixelBufferGetBaseAddress(buffer) else {
            Issue.record("Missing pixel buffer base address")
            return
        }
        let bytesPerRow = CVPixelBufferGetBytesPerRow(buffer)
        let ptr = base.assumingMemoryBound(to: UInt8.self)

        // Check vermilion orange (#FF5A1F -> high R, medium G, low B) in the left card area
        // and dark ink pixels (#1B1B1B) in the right Chinese text area.
        var vermilionPixels = 0
        var darkInkPixels = 0
        for y in 0..<280 {
            let row = ptr + y * bytesPerRow
            for x in 0..<720 {
                let b = Int(row[x * 4 + 0])
                let g = Int(row[x * 4 + 1])
                let r = Int(row[x * 4 + 2])
                if x < 250 && r > 220 && g > 60 && g < 130 && b < 60 {
                    vermilionPixels += 1
                }
                if x > 260 && r < 60 && g < 60 && b < 60 {
                    darkInkPixels += 1
                }
            }
        }
        #expect(vermilionPixels > 100)
        #expect(darkInkPixels > 100)
    }

    @Test("Renders point highlight and valid immediate CMSampleBuffer without screenshot")
    func rendersSampleBufferAndPointIndicator() {
        let renderer = KairosPiPAnnotationRenderer()
        let state = PiPAnnotationState(
            statusBadge: "Kairos · 回复",
            text: "正在查看微信未读消息",
            highlightRegion: PiPHighlightRegion(x: 0.5, y: 0.5),
            isUrgent: false
        )
        #expect(state.highlightRegion?.isPoint == true)

        let sample = renderer.renderSampleBuffer(
            state: state,
            screenshot: nil,
            presentationTime: CMTime(seconds: 1.0, preferredTimescale: 600)
        )
        #expect(sample != nil)
        if let sample {
            #expect(CMSampleBufferDataIsReady(sample))
            #expect(CMSampleBufferGetImageBuffer(sample) != nil)
        }
    }
}
