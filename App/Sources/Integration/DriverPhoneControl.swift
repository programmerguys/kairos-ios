import CoreGraphics
import Foundation
import ImageIO
import KairosBrain
import KairosDriver
import UniformTypeIdentifiers

/// Bridges KairosLoop's `PhoneControl` (the brain's eyes and hands) onto KairosDriver's
/// `PhoneControlDriver` (the developer-service session over the loopback).
///
/// - `observe` captures one frame and hands it to the brain as JPEG. Screen coordinates are the
///   capture's pixel grid, so a rotated phone just yields a landscape observation.
/// - `perform` converts a brain `Action` into a bounded `PhoneAction` (fractions of the screen)
///   and delivers it only while the session is ready *and* the screen still has the geometry the
///   decision was made on. A rotation in between throws `PhoneControlError.geometryChanged`, the
///   loop looks again, and the session stays up.
@MainActor
final class DriverPhoneControl: PhoneControl {
    enum Failure: Error, LocalizedError {
        case noDriver
        case unsupported(String)
        case undecodableFrame
        var errorDescription: String? {
            switch self {
            case .noDriver: "设备服务未接入：请先通过回环连接这台 iPhone 的开发者服务"
            case .unsupported(let what): "当前驱动不支持 \(what)"
            case .undecodableFrame: "截图解码失败"
            }
        }
    }

    private let driverProvider: @MainActor () -> (any PhoneControlDriver)?
    /// Called with every decoded capture; the coordinator feeds it to the screen recorder.
    var onFrame: (@MainActor (CGImage, Date) -> Void)?
    /// Called right after a touch is delivered (mic suppression, navigation feedback).
    var onTouch: (@MainActor () -> Void)?
    private var feedback = NavigationFeedback()

    init(driver: @escaping @MainActor () -> (any PhoneControlDriver)?) {
        self.driverProvider = driver
    }

    func observe(includeImage: Bool) async throws -> Observation {
        guard let driver = driverProvider() else { throw Failure.noDriver }
        guard driver.state.isReady else { throw PhoneControlError.notReady }
        let capture = try await driver.capture(runID: UUID())
        let frame = capture.frame
        var jpeg: Data?
        if let image = Self.decode(png: capture.png) {
            let now = Date()
            if let previous = lastSize, previous != PhoneScreenSize(width: frame.width, height: frame.height) {
                feedback.screenChanged(at: now)
            }
            lastSize = PhoneScreenSize(width: frame.width, height: frame.height)
            onFrame?(image, now)
            if includeImage { jpeg = Self.jpeg(from: image) }
        } else if includeImage {
            throw Failure.undecodableFrame
        }
        return Observation(jpeg: jpeg, width: Double(frame.width), height: Double(frame.height), elements: [])
    }

    private var lastSize: PhoneScreenSize?

    func perform(_ action: Action, decidedFrom observation: Observation) async throws {
        guard let driver = driverProvider() else { throw Failure.noDriver }
        let decidedOn = PhoneScreenSize(width: Int(observation.width), height: Int(observation.height))
        if case .home = action, let buttons = driver as? PhoneHardwareButtons {
            guard driver.state.isReady, driver.inputReady else { throw PhoneControlError.notReady }
            try await buttons.pressHome()
            feedback.began(at: Date())
            onTouch?()
            return
        }
        if case .enter = action, let buttons = driver as? PhoneHardwareButtons {
            guard driver.state.isReady, driver.inputReady else { throw PhoneControlError.notReady }
            try await buttons.pressReturn()
            feedback.began(at: Date())
            onTouch?()
            return
        }
        for step in try Self.phoneActions(for: action, on: observation) {
            if case .wait(let seconds) = step {
                try await Task.sleep(for: .seconds(seconds))
                continue
            }
            guard driver.state.isReady, driver.inputReady else { throw PhoneControlError.notReady }
            guard driver.currentScreenSize == decidedOn else { throw PhoneControlError.geometryChanged }
            try await PhoneInputDelivery.deliver(
                step,
                contextIsValid: { driver.state.isReady && driver.inputReady && driver.currentScreenSize == decidedOn },
                send: { try await driver.send($0) })
            feedback.began(at: Date())
            onTouch?()
        }
    }

    // MARK: Mapping (pure, unit-testable)

    /// Brain action (screen points of the observation) -> driver actions (fractions in [0, 1)).
    nonisolated static func phoneActions(for action: Action, on observation: Observation) throws -> [PhoneAction] {
        let w = max(observation.width, 1), h = max(observation.height, 1)
        func clamp(_ v: Double) -> Double { min(max(v, 0), 0.999) }
        switch action {
        case .tapPoint(let x, let y):
            return [.tap(x: clamp(x / w), y: clamp(y / h))]
        case .tap(let index):
            guard let element = observation.element(index) else { throw Failure.unsupported("元素 #\(index)") }
            return [.tap(x: clamp(element.centerX / w), y: clamp(element.centerY / h))]
        case .type(let text):
            guard text.utf8.allSatisfy({ (32...126).contains($0) }) else { throw Failure.unsupported("非 ASCII 文本输入") }
            var chunks: [PhoneAction] = []
            var rest = Substring(text)
            while !rest.isEmpty {
                chunks.append(.typeText(String(rest.prefix(32))))
                rest = rest.dropFirst(32)
            }
            return chunks
        case .swipe(let direction):
            let (dx, dy): (Double, Double) = switch direction {
            case .up: (0, -0.3)
            case .down: (0, 0.3)
            case .left: (-0.3, 0)
            case .right: (0.3, 0)
            }
            return [.swipe(fromX: 0.5, fromY: 0.5, toX: 0.5 + dx, toY: 0.5 + dy, duration: 0.35)]
        case .wait(let seconds):
            return [.wait(seconds: max(0, seconds))]
        case .enter:
            throw Failure.unsupported("回车键")
        case .home:
            throw Failure.unsupported("回到主屏幕")
        case .open(let app):
            throw Failure.unsupported("直接打开 \(app)")
        case .confirm, .say, .done:
            return []
        }
    }

    nonisolated static func decode(png: Data) -> CGImage? {
        guard let source = CGImageSourceCreateWithData(png as CFData, nil) else { return nil }
        return CGImageSourceCreateImageAtIndex(source, 0, nil)
    }

    nonisolated static func jpeg(from image: CGImage, quality: Double = 0.7) -> Data? {
        let data = NSMutableData()
        guard let dest = CGImageDestinationCreateWithData(data, UTType.jpeg.identifier as CFString, 1, nil) else { return nil }
        CGImageDestinationAddImage(dest, image, [kCGImageDestinationLossyCompressionQuality: quality] as CFDictionary)
        return CGImageDestinationFinalize(dest) ? data as Data : nil
    }
}
