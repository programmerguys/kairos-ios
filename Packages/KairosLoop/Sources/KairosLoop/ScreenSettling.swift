// Derived from Stardive (github.com/DanielOu1208/stardive @ 815b8255), Apache-2.0. Copyright 2026 Daniel Ou.
// Modified for Kairos: see THIRD_PARTY_NOTICES.md for the list of changes.

import Foundation
import KairosBrain
#if canImport(CoreGraphics) && canImport(ImageIO)
import CoreGraphics
import ImageIO
#endif

/// Decides when the screen has stopped moving after a batch of actions.
public protocol ScreenSettling: Sendable {
    func waitUntilSettled(phone: any PhoneControl, clock: any AgentClock) async throws
    func settledLook(phone: any PhoneControl, clock: any AgentClock) async throws -> Observation
}

extension ScreenSettling {
    public func settledLook(phone: any PhoneControl, clock: any AgentClock) async throws -> Observation {
        try await waitUntilSettled(phone: phone, clock: clock)
        return try await phone.observe(includeImage: true)
    }
}

/// Settled means two consecutive element lists are equal.
public struct ElementListSettling: ScreenSettling {
    public var timeout: TimeInterval
    public var pollInterval: TimeInterval

    public init(timeout: TimeInterval = 1.5, pollInterval: TimeInterval = 0.15) {
        self.timeout = timeout
        self.pollInterval = pollInterval
    }

    public func waitUntilSettled(phone: any PhoneControl, clock: any AgentClock) async throws {
        let deadline = clock.now().addingTimeInterval(timeout)
        var previous: [ScreenElement]?
        while clock.now().addingTimeInterval(pollInterval) <= deadline {
            try await clock.sleep(seconds: pollInterval)
            let elements = try await phone.observe(includeImage: false).elements
            if elements == previous { return }
            previous = elements
        }
    }

    public func settledLook(phone: any PhoneControl, clock: any AgentClock) async throws -> Observation {
        let deadline = clock.now().addingTimeInterval(timeout)
        try await clock.sleep(seconds: pollInterval)
        var look = try await phone.observe(includeImage: true)
        var latest = try await phone.observe(includeImage: false).elements
        if latest == look.elements { return look }
        var looked = false
        while clock.now().addingTimeInterval(pollInterval) <= deadline {
            try await clock.sleep(seconds: pollInterval)
            look = try await phone.observe(includeImage: true)
            looked = true
            if look.elements == latest { return look }
            latest = look.elements
        }
        return looked ? look : try await phone.observe(includeImage: true)
    }
}

/// Visual pixel-diff screen settling fence for screenshot-only drivers (where `elements` is empty).
///
/// Downsamples consecutive screenshots to a tiny grayscale grid (`sampleSize × sampleSize`) and
/// considers the screen settled once the normalized mean absolute luminance difference drops at or
/// below `diffThreshold`. Falls back cleanly to raw byte/element comparison when an observation
/// carries non-image or synthetic test payloads.
public struct PixelDiffScreenSettling: ScreenSettling {
    public var timeout: TimeInterval
    public var pollInterval: TimeInterval
    public var initialDelay: TimeInterval
    public var diffThreshold: Double
    public var sampleSize: Int

    public init(
        timeout: TimeInterval = 1.8,
        pollInterval: TimeInterval = 0.16,
        initialDelay: TimeInterval = 0.14,
        diffThreshold: Double = 0.008,
        sampleSize: Int = 32
    ) {
        self.timeout = timeout
        self.pollInterval = pollInterval
        self.initialDelay = initialDelay
        self.diffThreshold = diffThreshold
        self.sampleSize = max(4, sampleSize)
    }

    public func waitUntilSettled(phone: any PhoneControl, clock: any AgentClock) async throws {
        _ = try await settledLook(phone: phone, clock: clock)
    }

    public func settledLook(phone: any PhoneControl, clock: any AgentClock) async throws -> Observation {
        let deadline = clock.now().addingTimeInterval(timeout)
        if initialDelay > 0 {
            try await clock.sleep(seconds: initialDelay)
        }
        var previous = try await phone.observe(includeImage: true)
        var previousLuma = previous.jpeg.flatMap { Self.grayscaleFingerprint(from: $0, sampleSize: sampleSize) }

        while clock.now().addingTimeInterval(pollInterval) <= deadline {
            try await clock.sleep(seconds: pollInterval)
            let current = try await phone.observe(includeImage: true)
            let currentLuma = current.jpeg.flatMap { Self.grayscaleFingerprint(from: $0, sampleSize: sampleSize) }

            if Self.isSettled(
                previous: previous,
                previousLuma: previousLuma,
                current: current,
                currentLuma: currentLuma,
                threshold: diffThreshold
            ) {
                return current
            }
            previous = current
            previousLuma = currentLuma
        }
        return previous
    }

    /// Computes normalized mean absolute luminance difference in `[0, 1]` between two encoded images.
    public static func meanAbsoluteDifference(
        between firstImageData: Data,
        and secondImageData: Data,
        sampleSize: Int = 32
    ) -> Double? {
        guard let a = grayscaleFingerprint(from: firstImageData, sampleSize: max(4, sampleSize)),
              let b = grayscaleFingerprint(from: secondImageData, sampleSize: max(4, sampleSize)),
              a.count == b.count, !a.isEmpty
        else { return nil }
        return meanAbsoluteDifference(a, b)
    }

    private static func isSettled(
        previous: Observation,
        previousLuma: [UInt8]?,
        current: Observation,
        currentLuma: [UInt8]?,
        threshold: Double
    ) -> Bool {
        // Screen size / orientation change always means still transitioning.
        if Int(previous.width.rounded()) != Int(current.width.rounded())
            || Int(previous.height.rounded()) != Int(current.height.rounded()) {
            return false
        }
        if let a = previousLuma, let b = currentLuma, a.count == b.count, !a.isEmpty {
            return meanAbsoluteDifference(a, b) <= threshold
        }
        if let a = previous.jpeg, let b = current.jpeg {
            return a == b
        }
        return previous.elements == current.elements
    }

    private static func meanAbsoluteDifference(_ a: [UInt8], _ b: [UInt8]) -> Double {
        var total = 0
        for index in 0..<a.count {
            total += abs(Int(a[index]) - Int(b[index]))
        }
        return Double(total) / (Double(a.count) * 255.0)
    }

    private static func grayscaleFingerprint(from data: Data, sampleSize: Int) -> [UInt8]? {
        #if canImport(CoreGraphics) && canImport(ImageIO)
        guard !data.isEmpty,
              let source = CGImageSourceCreateWithData(data as CFData, nil),
              let image = CGImageSourceCreateImageAtIndex(source, 0, nil)
        else { return nil }
        var pixels = [UInt8](repeating: 0, count: sampleSize * sampleSize)
        let colorSpace = CGColorSpaceCreateDeviceGray()
        let ok = pixels.withUnsafeMutableBytes { rawBuffer -> Bool in
            guard let baseAddress = rawBuffer.baseAddress,
                  let context = CGContext(
                      data: baseAddress,
                      width: sampleSize,
                      height: sampleSize,
                      bitsPerComponent: 8,
                      bytesPerRow: sampleSize,
                      space: colorSpace,
                      bitmapInfo: CGImageAlphaInfo.none.rawValue
                  )
            else { return false }
            context.interpolationQuality = .low
            context.draw(image, in: CGRect(x: 0, y: 0, width: sampleSize, height: sampleSize))
            return true
        }
        return ok ? pixels : nil
        #else
        return nil
        #endif
    }
}
