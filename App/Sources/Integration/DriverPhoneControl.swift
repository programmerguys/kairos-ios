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
        if !(driver is BLEHIDBridgeDriver) {
            guard driver.state.isReady else { throw PhoneControlError.notReady }
        }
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
        if let bleHID = driver as? BLEHIDBridgeDriver {
            try await performViaBLEHID(action, on: observation, bleHID: bleHID, decidedOn: decidedOn)
            return
        }
        if let xctest = driver as? PhoneXCTestActions {
            try await performViaXCTest(action, on: observation, xctest: xctest, driver: driver, decidedOn: decidedOn)
            return
        }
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
        if case .key(let special) = action, let buttons = driver as? PhoneHardwareButtons {
            guard driver.state.isReady, driver.inputReady else { throw PhoneControlError.notReady }
            try await buttons.pressKey(special)
            feedback.began(at: Date())
            onTouch?()
            return
        }
        if case .type(let text) = action {
            try await performTextInput(text, driver: driver, decidedOn: decidedOn)
            return
        }
        if case .open(let app) = action {
            try await performOpenAppViaSpotlight(app, driver: driver)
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

    private func performViaBLEHID(
        _ action: Action,
        on observation: Observation,
        bleHID: BLEHIDBridgeDriver,
        decidedOn: PhoneScreenSize
    ) async throws {
        let w = max(observation.width, 1), h = max(observation.height, 1)
        func clamp(_ v: Double) -> Double { min(max(v, 0), 0.999) }
        func ensureGeometry() throws {
            if let current = bleHID.currentScreenSize, current != decidedOn {
                throw PhoneControlError.geometryChanged
            }
        }

        switch action {
        case .tapPoint(let x, let y):
            try ensureGeometry()
            _ = try await bleHID.tap(nx: clamp(x / w), ny: clamp(y / h))
        case .doubleTapPoint(let x, let y):
            try ensureGeometry()
            _ = try await bleHID.doubleTap(nx: clamp(x / w), ny: clamp(y / h))
        case .longPressPoint(let x, let y, let duration):
            try ensureGeometry()
            _ = try await bleHID.longPress(nx: clamp(x / w), ny: clamp(y / h), duration: min(3.0, max(0.3, duration)))
        case .drag(let fromX, let fromY, let toX, let toY, let duration):
            try ensureGeometry()
            let fx = clamp(fromX / w), fy = clamp(fromY / h)
            var tx = clamp(toX / w), ty = clamp(toY / h)
            if fx == tx && fy == ty { tx = clamp(fx + 0.005) }
            _ = try await bleHID.drag(fromX: fx, fromY: fy, toX: tx, toY: ty, duration: min(1.5, max(0.15, duration)))
        case .swipe(let direction):
            try ensureGeometry()
            let (dx, dy): (Double, Double) = switch direction {
            case .up: (0, -0.3)
            case .down: (0, 0.3)
            case .left: (-0.3, 0)
            case .right: (0.3, 0)
            }
            _ = try await bleHID.drag(fromX: 0.5, fromY: 0.5, toX: 0.5 + dx, toY: 0.5 + dy, duration: 0.35)
        case .tap(let index):
            try ensureGeometry()
            guard let element = observation.element(index) else { throw Failure.unsupported("元素 #\(index)") }
            _ = try await bleHID.tap(nx: clamp(element.centerX / w), ny: clamp(element.centerY / h))
        case .type(let text):
            try ensureGeometry()
            _ = try await bleHID.typeText(text)
        case .enter:
            _ = try await bleHID.pressKey("return")
        case .key(let special):
            _ = try await bleHID.pressKey(special.rawValue)
        case .home:
            _ = try await bleHID.home()
        case .open(let app):
            _ = try await bleHID.home()
            try await Task.sleep(for: .milliseconds(450))
            _ = try await bleHID.drag(fromX: 0.5, fromY: 0.30, toX: 0.5, toY: 0.77, duration: 0.35)
            try await Task.sleep(for: .milliseconds(450))
            let trimmed = app.trimmingCharacters(in: .whitespacesAndNewlines)
            if !trimmed.isEmpty {
                _ = try await bleHID.typeText(trimmed)
                try await Task.sleep(for: .milliseconds(350))
                _ = try await bleHID.pressKey("return")
            }
        case .wait(let seconds):
            try await Task.sleep(for: .seconds(max(0, seconds)))
            return
        case .confirm, .say, .done:
            return
        }
        feedback.began(at: Date())
        onTouch?()
    }

    private func performViaXCTest(
        _ action: Action,
        on observation: Observation,
        xctest: PhoneXCTestActions,
        driver: any PhoneControlDriver,
        decidedOn: PhoneScreenSize
    ) async throws {
        guard driver.state.isReady else { throw PhoneControlError.notReady }
        let w = max(observation.width, 1), h = max(observation.height, 1)
        func clamp(_ v: Double) -> Double { min(max(v, 0), 0.999) }
        func ensureGeometry() throws {
            if let current = driver.currentScreenSize, current != decidedOn {
                throw PhoneControlError.geometryChanged
            }
        }

        switch action {
        case .tapPoint(let x, let y):
            try ensureGeometry()
            try await xctest.tap(nx: clamp(x / w), ny: clamp(y / h))
        case .doubleTapPoint(let x, let y):
            try ensureGeometry()
            try await xctest.doubleTap(nx: clamp(x / w), ny: clamp(y / h))
        case .longPressPoint(let x, let y, let duration):
            try ensureGeometry()
            try await xctest.longPress(nx: clamp(x / w), ny: clamp(y / h), duration: min(3.0, max(0.3, duration)))
        case .drag(let fromX, let fromY, let toX, let toY, let duration):
            try ensureGeometry()
            let fx = clamp(fromX / w), fy = clamp(fromY / h)
            var tx = clamp(toX / w), ty = clamp(toY / h)
            if fx == tx && fy == ty { tx = clamp(fx + 0.005) }
            try await xctest.drag(fromX: fx, fromY: fy, toX: tx, toY: ty, duration: min(1.5, max(0.15, duration)))
        case .swipe(let direction):
            try ensureGeometry()
            let (dx, dy): (Double, Double) = switch direction {
            case .up: (0, -0.3)
            case .down: (0, 0.3)
            case .left: (-0.3, 0)
            case .right: (0.3, 0)
            }
            try await xctest.drag(fromX: 0.5, fromY: 0.5, toX: 0.5 + dx, toY: 0.5 + dy, duration: 0.35)
        case .tap(let index):
            try ensureGeometry()
            guard let element = observation.element(index) else { throw Failure.unsupported("元素 #\(index)") }
            try await xctest.tap(nx: clamp(element.centerX / w), ny: clamp(element.centerY / h))
        case .type(let text):
            try ensureGeometry()
            let normalized = text.replacingOccurrences(of: "\r\n", with: "\n").replacingOccurrences(of: "\r", with: "\n")
            let segments = normalized.split(separator: "\n", omittingEmptySubsequences: false)
            for (idx, segment) in segments.enumerated() {
                if !segment.isEmpty {
                    try await xctest.typeText(String(segment))
                }
                if idx < segments.count - 1 {
                    try await xctest.pressReturn()
                }
            }
        case .enter:
            try await xctest.pressReturn()
        case .key(let special):
            try await xctest.pressKey(special)
        case .home:
            try await xctest.pressHome()
        case .open(let app):
            try await xctest.pressHome()
            try await Task.sleep(for: .milliseconds(450))
            try await xctest.drag(fromX: 0.5, fromY: 0.30, toX: 0.5, toY: 0.77, duration: 0.35)
            try await Task.sleep(for: .milliseconds(450))
            let trimmed = app.trimmingCharacters(in: .whitespacesAndNewlines)
            if !trimmed.isEmpty {
                try await xctest.typeText(trimmed)
                try await Task.sleep(for: .milliseconds(350))
                try await xctest.pressReturn()
            }
        case .wait(let seconds):
            try await Task.sleep(for: .seconds(max(0, seconds)))
            return
        case .confirm, .say, .done:
            return
        }
        feedback.began(at: Date())
        onTouch?()
    }

    private func performTextInput(
        _ rawText: String,
        driver: any PhoneControlDriver,
        decidedOn: PhoneScreenSize
    ) async throws {
        let normalized = rawText.replacingOccurrences(of: "\r\n", with: "\n").replacingOccurrences(of: "\r", with: "\n")
        let nonNewlineBytes = normalized.utf8.filter { $0 != 0x0A }
        guard nonNewlineBytes.allSatisfy({ (32...126).contains($0) }) else {
            throw RecoverableActionError(
                code: "non_ascii_unsupported",
                message: "US HID keyboard only accepts ASCII; type ASCII pinyin and tap the Chinese candidate bar, or use Spotlight."
            )
        }
        let segments = normalized.split(separator: "\n", omittingEmptySubsequences: false)
        for (idx, segment) in segments.enumerated() {
            if !segment.isEmpty {
                var rest = segment
                while !rest.isEmpty {
                    let chunk = String(rest.prefix(32))
                    rest = rest.dropFirst(32)
                    guard driver.state.isReady, driver.inputReady else { throw PhoneControlError.notReady }
                    guard driver.currentScreenSize == decidedOn else { throw PhoneControlError.geometryChanged }
                    try await PhoneInputDelivery.deliver(
                        .typeText(chunk),
                        contextIsValid: { driver.state.isReady && driver.inputReady && driver.currentScreenSize == decidedOn },
                        send: { try await driver.send($0) }
                    )
                    feedback.began(at: Date())
                    onTouch?()
                }
            }
            if idx < segments.count - 1, let buttons = driver as? PhoneHardwareButtons {
                guard driver.state.isReady, driver.inputReady else { throw PhoneControlError.notReady }
                try await buttons.pressReturn()
                feedback.began(at: Date())
                onTouch?()
            }
        }
    }

    private func performOpenAppViaSpotlight(_ app: String, driver: any PhoneControlDriver) async throws {
        guard driver.state.isReady, driver.inputReady else { throw PhoneControlError.notReady }
        if let buttons = driver as? PhoneHardwareButtons {
            try await buttons.pressHome()
            feedback.began(at: Date())
            onTouch?()
            try await Task.sleep(for: .milliseconds(450))
        }
        guard driver.state.isReady, driver.inputReady else { throw PhoneControlError.notReady }
        let spotlightSwipe = PhoneAction.swipe(fromX: 0.5, fromY: 0.30, toX: 0.5, toY: 0.77, duration: 0.35)
        try await PhoneInputDelivery.deliver(
            spotlightSwipe,
            contextIsValid: { driver.state.isReady && driver.inputReady },
            send: { try await driver.send($0) }
        )
        feedback.began(at: Date())
        onTouch?()
        try await Task.sleep(for: .milliseconds(450))
        let trimmed = app.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty, trimmed.utf8.allSatisfy({ (32...126).contains($0) }) else {
            return
        }
        var rest = Substring(trimmed)
        while !rest.isEmpty {
            let chunk = String(rest.prefix(32))
            rest = rest.dropFirst(32)
            try await PhoneInputDelivery.deliver(
                .typeText(chunk),
                contextIsValid: { driver.state.isReady && driver.inputReady },
                send: { try await driver.send($0) }
            )
            feedback.began(at: Date())
            onTouch?()
        }
        try await Task.sleep(for: .milliseconds(350))
        if let buttons = driver as? PhoneHardwareButtons {
            try await buttons.pressReturn()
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
        case .doubleTapPoint(let x, let y):
            let fx = clamp(x / w), fy = clamp(y / h)
            return [.tap(x: fx, y: fy), .wait(seconds: 0.08), .tap(x: fx, y: fy)]
        case .longPressPoint(let x, let y, let duration):
            return [.longPress(x: clamp(x / w), y: clamp(y / h), duration: min(3.0, max(0.3, duration)))]
        case .drag(let fromX, let fromY, let toX, let toY, let duration):
            let fx = clamp(fromX / w), fy = clamp(fromY / h)
            var tx = clamp(toX / w), ty = clamp(toY / h)
            if fx == tx && fy == ty {
                tx = clamp(fx + 0.005)
            }
            return [.swipe(fromX: fx, fromY: fy, toX: tx, toY: ty, duration: min(1.0, max(0.2, duration)))]
        case .tap(let index):
            guard let element = observation.element(index) else { throw Failure.unsupported("元素 #\(index)") }
            return [.tap(x: clamp(element.centerX / w), y: clamp(element.centerY / h))]
        case .type(let text):
            let normalized = text.replacingOccurrences(of: "\r\n", with: "\n").replacingOccurrences(of: "\r", with: "\n")
            var chunks: [PhoneAction] = []
            for segment in normalized.split(separator: "\n", omittingEmptySubsequences: true) {
                var rest = segment
                while !rest.isEmpty {
                    chunks.append(.typeText(String(rest.prefix(32))))
                    rest = rest.dropFirst(32)
                }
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
        case .key(let special):
            throw Failure.unsupported("功能键 \(special.rawValue)")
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
