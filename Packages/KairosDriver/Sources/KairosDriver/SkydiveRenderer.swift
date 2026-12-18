// Derived from cell-use / skydive-ios (Examples/CellUseDemo/SkydiveRenderer.swift @ ce85dbd4), Apache-2.0.
// Copyright 2026 Raynan Wuyep and cell-use contributors. See Licenses/cell-use-NOTICE.txt.
// Modified for Kairos (2026-12-18): see THIRD_PARTY_NOTICES.md for the list of changes.

import CoreGraphics
import CoreVideo
import Foundation

// The worker writes a pooled buffer once. From then on the app only reads it.
public struct PreparedScreen: @unchecked Sendable {
    public let buffer: CVPixelBuffer
    /// Byte-identical to the previous prepared frame (same geometry).
    public let duplicate: Bool
    public let width: Int
    public let height: Int
    /// Bumped when the output geometry changes (rotation); matches the runner's fence.
    public let geometryGeneration: Int
}

/// Renders phone frames into a reusable BGRA pool and flags still frames.
///
/// Kairos changes from the upstream demo:
/// - `adaptsToSource`: the output keeps its long edge but follows the source's
///   aspect ratio, so a landscape frame re-creates the pool instead of being
///   squashed into portrait. The session never has to disconnect to rotate.
/// - Duplicate detection compares only the visible bytes of each row; the
///   pool's row padding is uninitialised and made `memcmp` over
///   `stride * height` miss genuinely identical frames.
public actor SkydiveRenderer {
    public enum SizingMode: Sendable, Equatable {
        case longEdge(Int)
        case targetWidth(Int)
    }

    private var pool: CVPixelBufferPool?
    private var previous: CVPixelBuffer?
    private var previousTime = Date.distantPast
    public private(set) var width: Int
    public private(set) var height: Int
    public private(set) var geometryGeneration = 0
    private let sizingMode: SizingMode
    private let adaptsToSource: Bool

    public init(width: Int, height: Int, adaptsToSource: Bool = true) {
        precondition(width > 0 && height > 0)
        self.width = width
        self.height = height
        self.sizingMode = .longEdge(max(width, height))
        self.adaptsToSource = adaptsToSource
    }

    /// Initializes a renderer that scales every incoming frame proportionally to `targetWidth`
    /// (default 720 px for low-bandwidth WebRTC streaming), keeping even width and height.
    public init(targetWidth: Int, height: Int) {
        precondition(targetWidth > 0 && height > 0)
        let evenWidth = max(2, (targetWidth / 2) * 2)
        let evenHeight = max(2, (height / 2) * 2)
        self.width = evenWidth
        self.height = evenHeight
        self.sizingMode = .targetWidth(evenWidth)
        self.adaptsToSource = true
    }

    /// Output size for a source image: long edge fixed, aspect from the source,
    /// even dimensions for encoders.
    public static func fittedSize(sourceWidth: Int, sourceHeight: Int, longEdge: Int) -> (width: Int, height: Int) {
        guard sourceWidth > 0, sourceHeight > 0 else { return (longEdge, longEdge) }
        let scale = Double(longEdge) / Double(max(sourceWidth, sourceHeight))
        func even(_ v: Double) -> Int { max(2, Int((v / 2).rounded()) * 2) }
        return (even(Double(sourceWidth) * scale), even(Double(sourceHeight) * scale))
    }

    /// Output size for a source image scaled proportionally to `targetWidth` (default 720 px),
    /// keeping both width and height even (minimum 2) for video encoders.
    public static func scaledToWidth(sourceWidth: Int, sourceHeight: Int, targetWidth: Int = 720) -> (width: Int, height: Int) {
        let evenWidth = max(2, (targetWidth / 2) * 2)
        guard sourceWidth > 0, sourceHeight > 0 else { return (evenWidth, evenWidth) }
        let scale = Double(evenWidth) / Double(sourceWidth)
        func even(_ v: Double) -> Int { max(2, Int((v / 2).rounded()) * 2) }
        return (evenWidth, even(Double(sourceHeight) * scale))
    }

    /// Forces a new output geometry (drops the pool and the duplicate baseline).
    public func resize(width: Int, height: Int) {
        guard width > 0, height > 0, width != self.width || height != self.height else { return }
        // Adopting the first source's aspect is not a rotation.
        if pool != nil { geometryGeneration += 1 }
        self.width = width; self.height = height
        pool = nil; previous = nil; previousTime = .distantPast
    }

    public func prepare(_ image: CGImage, time: Date, compareWith: Date?) -> PreparedScreen? {
        guard !Task.isCancelled else { return nil }
        if adaptsToSource {
            let size: (width: Int, height: Int) = switch sizingMode {
            case .longEdge(let edge):
                Self.fittedSize(sourceWidth: image.width, sourceHeight: image.height, longEdge: edge)
            case .targetWidth(let target):
                Self.scaledToWidth(sourceWidth: image.width, sourceHeight: image.height, targetWidth: target)
            }
            resize(width: size.width, height: size.height)
        }
        if pool == nil {
            let format: [CFString: Any] = [
                kCVPixelBufferWidthKey: width, kCVPixelBufferHeightKey: height,
                kCVPixelBufferPixelFormatTypeKey: kCVPixelFormatType_32BGRA,
                kCVPixelBufferCGImageCompatibilityKey: true,
                kCVPixelBufferCGBitmapContextCompatibilityKey: true
            ]
            guard CVPixelBufferPoolCreate(nil, nil, format as CFDictionary, &pool) == kCVReturnSuccess else { return nil }
        }
        var output: CVPixelBuffer?
        guard let pool, CVPixelBufferPoolCreatePixelBuffer(nil, pool, &output) == kCVReturnSuccess,
              let pixel = output, CVPixelBufferLockBaseAddress(pixel, []) == kCVReturnSuccess else { return nil }
        defer { CVPixelBufferUnlockBaseAddress(pixel, []) }
        let stride = CVPixelBufferGetBytesPerRow(pixel)
        guard let base = CVPixelBufferGetBaseAddress(pixel),
              let context = CGContext(data: base, width: width, height: height, bitsPerComponent: 8, bytesPerRow: stride,
                space: CGColorSpaceCreateDeviceRGB(),
                bitmapInfo: CGImageAlphaInfo.premultipliedFirst.rawValue | CGBitmapInfo.byteOrder32Little.rawValue) else { return nil }
        context.setBlendMode(.copy)
        context.draw(image, in: CGRect(x: 0, y: 0, width: width, height: height))
        context.flush()
        let visibleRowBytes = width * 4
        if compareWith == previousTime, let previous, CVPixelBufferGetBytesPerRow(previous) == stride,
           CVPixelBufferGetWidth(previous) == width, CVPixelBufferGetHeight(previous) == height,
           CVPixelBufferLockBaseAddress(previous, .readOnly) == kCVReturnSuccess {
            defer { CVPixelBufferUnlockBaseAddress(previous, .readOnly) }
            if let last = CVPixelBufferGetBaseAddress(previous) {
                var same = true
                for row in 0..<height where memcmp(base + row * stride, last + row * stride, visibleRowBytes) != 0 {
                    same = false; break
                }
                if same {
                    return PreparedScreen(buffer: pixel, duplicate: true, width: width, height: height,
                                          geometryGeneration: geometryGeneration)
                }
            }
        }
        previous = pixel
        previousTime = time
        return PreparedScreen(buffer: pixel, duplicate: false, width: width, height: height,
                              geometryGeneration: geometryGeneration)
    }
}
