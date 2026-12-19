import Foundation

// MARK: - BLE GATT Constants (1:1 with Firmware/KairosHIDBridge/include/kairos_protocol.h)

public enum BLEHIDConstants {
    public static let deviceName = "Kairos-HID"
    public static let serviceUUIDString = "8A4F0001-3B6C-4D2E-9F1A-7C8E5D3B2A10"
    public static let commandCharacteristicUUIDString = "8A4F0002-3B6C-4D2E-9F1A-7C8E5D3B2A10"
    public static let statusCharacteristicUUIDString = "8A4F0003-3B6C-4D2E-9F1A-7C8E5D3B2A10"

    public static let defaultMaxStep = 12
    public static let defaultStepDelayMs = 15
    public static let defaultAutoRehomeMoveLimit = 15
    public static let maxAsciiChunkLength = 80
    public static let defaultWriteMTUChunkBytes = 180
}

// MARK: - Key Modifiers & Commands

public enum BLEHIDKeyModifier: String, Codable, Hashable, CaseIterable, Sendable {
    case cmd
    case shift
    case ctrl
    case alt
}

public enum BLEHIDCommand: Equatable, Sendable {
    case ping
    case home
    case tap(x: Double, y: Double)
    case doubleTap(x: Double, y: Double)
    case longPress(x: Double, y: Double, durationMs: Int)
    case drag(x1: Double, y1: Double, x2: Double, y2: Double, durationMs: Int)
    case scroll(x: Double, y: Double, dx: Int, dy: Int)
    case typeAscii(text: String)
    case paste
    case key(name: String, mods: [BLEHIDKeyModifier])
    case rehome
    case setCalibration(
        scaleX: Double,
        scaleY: Double,
        maxStep: Int,
        stepDelayMs: Int,
        screenWidth: Double? = nil,
        screenHeight: Double? = nil,
        forceRehome: Bool = false
    )

    public var wireName: String {
        switch self {
        case .ping: "ping"
        case .home: "home"
        case .tap: "tap"
        case .doubleTap: "doubleTap"
        case .longPress: "longPress"
        case .drag: "drag"
        case .scroll: "scroll"
        case .typeAscii: "typeAscii"
        case .paste: "paste"
        case .key: "key"
        case .rehome: "rehome"
        case .setCalibration: "setCalibration"
        }
    }
}

public struct BLEHIDStatusReply: Codable, Equatable, Sendable {
    public let id: UInt32
    public let ok: Bool
    public let cmd: String?
    public let error: String?
    public let elapsedMs: Int?
    public let board: String?
    public let fw: String?
    public let usb: Bool?
    public let x: Double?
    public let y: Double?
    public let scaleX: Double?
    public let scaleY: Double?
    public let maxStep: Int?
    public let stepDelayMs: Int?

    public init(
        id: UInt32,
        ok: Bool,
        cmd: String? = nil,
        error: String? = nil,
        elapsedMs: Int? = nil,
        board: String? = nil,
        fw: String? = nil,
        usb: Bool? = nil,
        x: Double? = nil,
        y: Double? = nil,
        scaleX: Double? = nil,
        scaleY: Double? = nil,
        maxStep: Int? = nil,
        stepDelayMs: Int? = nil
    ) {
        self.id = id
        self.ok = ok
        self.cmd = cmd
        self.error = error
        self.elapsedMs = elapsedMs
        self.board = board
        self.fw = fw
        self.usb = usb
        self.x = x
        self.y = y
        self.scaleX = scaleX
        self.scaleY = scaleY
        self.maxStep = maxStep
        self.stepDelayMs = stepDelayMs
    }

    private enum CodingKeys: String, CodingKey {
        case id, ok, cmd, error, elapsedMs, board, fw, usb, x, y, scaleX, scaleY, maxStep, stepDelayMs
    }

    public init(from decoder: Decoder) throws {
        let c = try decoder.container(keyedBy: CodingKeys.self)
        self.id = (try? c.decode(UInt32.self, forKey: .id)) ?? 0
        self.ok = try c.decode(Bool.self, forKey: .ok)
        self.cmd = try? c.decode(String.self, forKey: .cmd)
        self.error = try? c.decode(String.self, forKey: .error)
        self.elapsedMs = try? c.decode(Int.self, forKey: .elapsedMs)
        self.board = try? c.decode(String.self, forKey: .board)
        self.fw = try? c.decode(String.self, forKey: .fw)
        self.usb = try? c.decode(Bool.self, forKey: .usb)
        self.x = try? c.decode(Double.self, forKey: .x)
        self.y = try? c.decode(Double.self, forKey: .y)
        self.scaleX = try? c.decode(Double.self, forKey: .scaleX)
        self.scaleY = try? c.decode(Double.self, forKey: .scaleY)
        self.maxStep = try? c.decode(Int.self, forKey: .maxStep)
        self.stepDelayMs = try? c.decode(Int.self, forKey: .stepDelayMs)
    }
}

public enum BLEHIDCodecError: Error, LocalizedError, Equatable, Sendable {
    case invalidJSON
    case missingCommand
    case unsupportedCommand(String)
    case missingField(String)

    public var errorDescription: String? {
        switch self {
        case .invalidJSON:
            "BLE-HID 数据包 JSON 格式无效"
        case .missingCommand:
            "BLE-HID 数据包缺少 cmd 字段"
        case .unsupportedCommand(let name):
            "不支持的 BLE-HID 指令：\(name)"
        case .missingField(let field):
            "BLE-HID 数据包缺少必需字段：\(field)"
        }
    }
}

// MARK: - Wire Codec (Newline-Delimited Compact JSON)

public enum BLEHIDPacketCodec {
    private struct WireEnvelope: Codable {
        let id: UInt32
        let cmd: String
        var x: Double?
        var y: Double?
        var x1: Double?
        var y1: Double?
        var x2: Double?
        var y2: Double?
        var dx: Int?
        var dy: Int?
        var ms: Int?
        var text: String?
        var name: String?
        var mods: [String]?
        var scaleX: Double?
        var scaleY: Double?
        var maxStep: Int?
        var stepDelayMs: Int?
        var screenW: Double?
        var screenH: Double?
        var rehome: Bool?
    }

    public static func clampNormalized(_ value: Double) -> Double {
        guard value.isFinite else { return 0.5 }
        return min(1.0, max(0.0, value))
    }

    public static func round4(_ value: Double) -> Double {
        (value * 10_000.0).rounded() / 10_000.0
    }

    public static func encode(id: UInt32, command: BLEHIDCommand) throws -> Data {
        var env = WireEnvelope(id: id, cmd: command.wireName)
        switch command {
        case .ping, .home, .paste, .rehome:
            break
        case let .tap(x, y):
            env.x = round4(clampNormalized(x))
            env.y = round4(clampNormalized(y))
        case let .doubleTap(x, y):
            env.x = round4(clampNormalized(x))
            env.y = round4(clampNormalized(y))
        case let .longPress(x, y, durationMs):
            env.x = round4(clampNormalized(x))
            env.y = round4(clampNormalized(y))
            env.ms = min(5000, max(150, durationMs))
        case let .drag(x1, y1, x2, y2, durationMs):
            env.x1 = round4(clampNormalized(x1))
            env.y1 = round4(clampNormalized(y1))
            env.x2 = round4(clampNormalized(x2))
            env.y2 = round4(clampNormalized(y2))
            env.ms = min(4000, max(120, durationMs))
        case let .scroll(x, y, dx, dy):
            env.x = round4(clampNormalized(x))
            env.y = round4(clampNormalized(y))
            env.dx = min(60, max(-60, dx))
            env.dy = min(60, max(-60, dy))
        case let .typeAscii(text):
            env.text = text
        case let .key(name, mods):
            env.name = name
            if !mods.isEmpty {
                env.mods = mods.map(\.rawValue)
            }
        case let .setCalibration(scaleX, scaleY, maxStep, stepDelayMs, screenWidth, screenHeight, forceRehome):
            env.scaleX = round4(min(2.50, max(0.35, scaleX)))
            env.scaleY = round4(min(2.50, max(0.35, scaleY)))
            env.maxStep = min(40, max(2, maxStep))
            env.stepDelayMs = min(50, max(4, stepDelayMs))
            if let screenWidth { env.screenW = round4(min(3000, max(200, screenWidth))) }
            if let screenHeight { env.screenH = round4(min(3000, max(200, screenHeight))) }
            if forceRehome { env.rehome = true }
        }
        let encoder = JSONEncoder()
        encoder.outputFormatting = [.sortedKeys]
        var data = try encoder.encode(env)
        data.append(0x0A)  // '\n' frame delimiter
        return data
    }

    public static func decodeCommand(from data: Data) throws -> (id: UInt32, command: BLEHIDCommand) {
        let trimmed = trimNewlines(data)
        guard let env = try? JSONDecoder().decode(WireEnvelope.self, from: trimmed) else {
            throw BLEHIDCodecError.invalidJSON
        }
        guard !env.cmd.isEmpty else {
            throw BLEHIDCodecError.missingCommand
        }
        let cmd: BLEHIDCommand
        switch env.cmd {
        case "ping":
            cmd = .ping
        case "home":
            cmd = .home
        case "paste":
            cmd = .paste
        case "rehome":
            cmd = .rehome
        case "tap":
            guard let x = env.x else { throw BLEHIDCodecError.missingField("x") }
            guard let y = env.y else { throw BLEHIDCodecError.missingField("y") }
            cmd = .tap(x: x, y: y)
        case "doubleTap":
            guard let x = env.x else { throw BLEHIDCodecError.missingField("x") }
            guard let y = env.y else { throw BLEHIDCodecError.missingField("y") }
            cmd = .doubleTap(x: x, y: y)
        case "longPress":
            guard let x = env.x else { throw BLEHIDCodecError.missingField("x") }
            guard let y = env.y else { throw BLEHIDCodecError.missingField("y") }
            cmd = .longPress(x: x, y: y, durationMs: env.ms ?? 700)
        case "drag":
            guard let x1 = env.x1 else { throw BLEHIDCodecError.missingField("x1") }
            guard let y1 = env.y1 else { throw BLEHIDCodecError.missingField("y1") }
            guard let x2 = env.x2 else { throw BLEHIDCodecError.missingField("x2") }
            guard let y2 = env.y2 else { throw BLEHIDCodecError.missingField("y2") }
            cmd = .drag(x1: x1, y1: y1, x2: x2, y2: y2, durationMs: env.ms ?? 350)
        case "scroll":
            cmd = .scroll(x: env.x ?? 0.5, y: env.y ?? 0.5, dx: env.dx ?? 0, dy: env.dy ?? 0)
        case "typeAscii":
            guard let text = env.text else { throw BLEHIDCodecError.missingField("text") }
            cmd = .typeAscii(text: text)
        case "key":
            guard let name = env.name else { throw BLEHIDCodecError.missingField("name") }
            let mods = (env.mods ?? []).compactMap(BLEHIDKeyModifier.init(rawValue:))
            cmd = .key(name: name, mods: mods)
        case "setCalibration":
            guard let scaleX = env.scaleX else { throw BLEHIDCodecError.missingField("scaleX") }
            guard let scaleY = env.scaleY else { throw BLEHIDCodecError.missingField("scaleY") }
            cmd = .setCalibration(
                scaleX: scaleX,
                scaleY: scaleY,
                maxStep: env.maxStep ?? BLEHIDConstants.defaultMaxStep,
                stepDelayMs: env.stepDelayMs ?? BLEHIDConstants.defaultStepDelayMs,
                screenWidth: env.screenW,
                screenHeight: env.screenH,
                forceRehome: env.rehome ?? false
            )
        default:
            throw BLEHIDCodecError.unsupportedCommand(env.cmd)
        }
        return (env.id, cmd)
    }

    public static func decodeStatus(from data: Data) throws -> BLEHIDStatusReply {
        let trimmed = trimNewlines(data)
        guard let reply = try? JSONDecoder().decode(BLEHIDStatusReply.self, from: trimmed) else {
            throw BLEHIDCodecError.invalidJSON
        }
        return reply
    }

    /// Splits an encoded frame into BLE-MTU-safe chunks.
    public static func chunkPayload(_ data: Data, maxChunkBytes: Int = BLEHIDConstants.defaultWriteMTUChunkBytes) -> [Data] {
        let limit = max(20, maxChunkBytes)
        guard data.count > limit else { return data.isEmpty ? [] : [data] }
        var chunks: [Data] = []
        var offset = 0
        while offset < data.count {
            let end = min(data.count, offset + limit)
            chunks.append(data.subdata(in: offset..<end))
            offset = end
        }
        return chunks
    }

    private static func trimNewlines(_ data: Data) -> Data {
        guard let str = String(data: data, encoding: .utf8) else { return data }
        return Data(str.trimmingCharacters(in: .whitespacesAndNewlines).utf8)
    }
}

// MARK: - iPhone Duo Dual-Screen Calibration Profiles

public enum BLEHIDDisplayMode: String, Codable, CaseIterable, Equatable, Sendable {
    /// Folded outer screen (iPhone Duo ~466x678 pt, or standard single-screen iPhone).
    case foldedOuter
    /// Unfolded inner screen (iPhone Duo ~951x669 pt, or tablet-class display).
    case unfoldedInner

    public var title: String {
        switch self {
        case .foldedOuter: "外屏"
        case .unfoldedInner: "展开内屏"
        }
    }
}

public struct BLEHIDCalibrationProfile: Codable, Equatable, Sendable {
    public var scaleX: Double
    public var scaleY: Double
    public var maxStep: Int
    public var stepDelayMs: Int
    public var referenceWidth: Double
    public var referenceHeight: Double

    public init(
        scaleX: Double = 1.0,
        scaleY: Double = 1.0,
        maxStep: Int = BLEHIDConstants.defaultMaxStep,
        stepDelayMs: Int = BLEHIDConstants.defaultStepDelayMs,
        referenceWidth: Double,
        referenceHeight: Double
    ) {
        self.scaleX = Self.clampScale(scaleX)
        self.scaleY = Self.clampScale(scaleY)
        self.maxStep = Self.clampMaxStep(maxStep)
        self.stepDelayMs = Self.clampStepDelayMs(stepDelayMs)
        self.referenceWidth = min(3000, max(200, referenceWidth))
        self.referenceHeight = min(3000, max(200, referenceHeight))
    }

    public static let defaultOuter = BLEHIDCalibrationProfile(
        scaleX: 1.0,
        scaleY: 1.0,
        maxStep: BLEHIDConstants.defaultMaxStep,
        stepDelayMs: BLEHIDConstants.defaultStepDelayMs,
        referenceWidth: 466,
        referenceHeight: 678
    )

    public static let defaultInner = BLEHIDCalibrationProfile(
        scaleX: 1.0,
        scaleY: 1.0,
        maxStep: BLEHIDConstants.defaultMaxStep,
        stepDelayMs: BLEHIDConstants.defaultStepDelayMs,
        referenceWidth: 951,
        referenceHeight: 669
    )

    public static func clampScale(_ value: Double) -> Double {
        guard value.isFinite else { return 1.0 }
        return min(2.50, max(0.35, (value * 100).rounded() / 100))
    }

    public static func clampMaxStep(_ value: Int) -> Int {
        min(40, max(2, value))
    }

    public static func clampStepDelayMs(_ value: Int) -> Int {
        min(50, max(4, value))
    }

    /// Adjusts reference width/height to match the live frame orientation (portrait vs landscape).
    public func orientedDimensions(for screenSize: PhoneScreenSize?) -> (width: Double, height: Double) {
        guard let screenSize, screenSize.width > 0, screenSize.height > 0 else {
            return (referenceWidth, referenceHeight)
        }
        let refLong = max(referenceWidth, referenceHeight)
        let refShort = min(referenceWidth, referenceHeight)
        if screenSize.isPortrait {
            return (refShort, refLong)
        } else {
            return (refLong, refShort)
        }
    }
}

public struct BLEHIDDualScreenCalibration: Codable, Equatable, Sendable {
    public var outer: BLEHIDCalibrationProfile
    public var inner: BLEHIDCalibrationProfile

    public init(
        outer: BLEHIDCalibrationProfile = .defaultOuter,
        inner: BLEHIDCalibrationProfile = .defaultInner
    ) {
        self.outer = outer
        self.inner = inner
    }

    public static let `default` = BLEHIDDualScreenCalibration()

    /// Classifies a captured `PhoneScreenSize` (pixels or logical points) into iPhone Duo
    /// folded outer screen vs unfolded inner screen.
    public static func displayMode(for screenSize: PhoneScreenSize?) -> BLEHIDDisplayMode {
        guard let size = screenSize, size.width > 0, size.height > 0 else {
            return .foldedOuter
        }
        let shortSide = min(size.width, size.height)
        let longSide = max(size.width, size.height)
        // Pixel space (e.g. Duo unfolded ~2852x2006 px -> shortSide >= 1650).
        if shortSide >= 1650 {
            return .unfoldedInner
        }
        // Logical point space (e.g. Duo unfolded ~951x669 pt -> longSide <= 1200 && shortSide >= 560).
        if longSide <= 1200 && shortSide >= 560 {
            return .unfoldedInner
        }
        return .foldedOuter
    }

    public func profile(for mode: BLEHIDDisplayMode) -> BLEHIDCalibrationProfile {
        switch mode {
        case .foldedOuter: outer
        case .unfoldedInner: inner
        }
    }

    public func activeProfile(for screenSize: PhoneScreenSize?) -> (mode: BLEHIDDisplayMode, profile: BLEHIDCalibrationProfile) {
        let mode = Self.displayMode(for: screenSize)
        return (mode, profile(for: mode))
    }

    public func calibrationCommand(
        for screenSize: PhoneScreenSize?,
        forceRehome: Bool = false
    ) -> BLEHIDCommand {
        let (_, active) = activeProfile(for: screenSize)
        let dims = active.orientedDimensions(for: screenSize)
        return .setCalibration(
            scaleX: active.scaleX,
            scaleY: active.scaleY,
            maxStep: active.maxStep,
            stepDelayMs: active.stepDelayMs,
            screenWidth: dims.width,
            screenHeight: dims.height,
            forceRehome: forceRehome
        )
    }
}

// MARK: - Linear-Zone AssistiveTouch Step Planner (Mirrors Firmware Anti-Drift Algorithm)

public enum BLEHIDStepPlanner {
    public struct Step: Equatable, Sendable {
        public let dx: Int8
        public let dy: Int8
        public init(dx: Int8, dy: Int8) {
            self.dx = dx
            self.dy = dy
        }
    }

    /// Generates bounded linear-zone HID mouse steps from `(fromX, fromY)` to `(toX, toY)`
    /// such that every step satisfies `|dx| <= maxStep && |dy| <= maxStep`.
    public static func planLinearSteps(
        fromX: Double,
        fromY: Double,
        toX: Double,
        toY: Double,
        maxStep: Int = BLEHIDConstants.defaultMaxStep
    ) -> [Step] {
        let limit = BLEHIDCalibrationProfile.clampMaxStep(maxStep)
        let totalDx = toX - fromX
        let totalDy = toY - fromY
        let stepsX = Int(ceil(abs(totalDx) / Double(limit)))
        let stepsY = Int(ceil(abs(totalDy) / Double(limit)))
        let totalSteps = max(stepsX, stepsY)
        guard totalSteps > 0 else { return [] }

        var curX = fromX
        var curY = fromY
        var result: [Step] = []
        result.reserveCapacity(totalSteps)

        for i in 1...totalSteps {
            let progress = Double(i) / Double(totalSteps)
            let desiredX = fromX + totalDx * progress
            let desiredY = fromY + totalDy * progress
            let dx = min(limit, max(-limit, Int((desiredX - curX).rounded())))
            let dy = min(limit, max(-limit, Int((desiredY - curY).rounded())))
            if dx != 0 || dy != 0 {
                result.append(Step(dx: Int8(dx), dy: Int8(dy)))
                curX += Double(dx)
                curY += Double(dy)
            }
        }
        return result
    }

    /// Generates the top-left `(0, 0)` homing sweep + settle steps.
    public static func planRehomeSteps(
        spanX: Double,
        spanY: Double,
        maxStep: Int = BLEHIDConstants.defaultMaxStep
    ) -> [Step] {
        let diagX = max(1, spanX) * 1.45
        let diagY = max(1, spanY) * 1.45
        let sweepStep: Int8 = -36
        let sweepCount = max(12, max(Int(ceil(diagX / 36.0)), Int(ceil(diagY / 36.0))))
        let settleStep = Int8(-min(16, max(2, maxStep)))
        var steps: [Step] = Array(repeating: Step(dx: sweepStep, dy: sweepStep), count: sweepCount)
        steps.append(contentsOf: Array(repeating: Step(dx: settleStep, dy: settleStep), count: 4))
        return steps
    }

    /// Returns true when the bridge should rehome to `(0, 0)` before the next pointer move.
    public static func shouldAutoRehome(
        previousSize: PhoneScreenSize?,
        currentSize: PhoneScreenSize?,
        movesSinceRehome: Int,
        maxMovesBeforeRehome: Int = BLEHIDConstants.defaultAutoRehomeMoveLimit
    ) -> Bool {
        if previousSize != currentSize, currentSize != nil {
            return true
        }
        return movesSinceRehome >= max(1, maxMovesBeforeRehome)
    }

    public static func estimatedDurationMs(stepCount: Int, stepDelayMs: Int = BLEHIDConstants.defaultStepDelayMs) -> Int {
        max(0, stepCount) * BLEHIDCalibrationProfile.clampStepDelayMs(stepDelayMs)
    }
}

// MARK: - Text Input Routing (ASCII Direct vs Unicode Clipboard + Cmd+V)

public enum BLEHIDTextInputSegment: Equatable, Sendable {
    case ascii(String)
    case newline
    case clipboardPaste(String)
}

public enum BLEHIDTextInputPlanner {
    /// True when every scalar is printable US-ASCII (`0x20...0x7E`) or newline/tab.
    public static func isPureHIDASCII(_ text: String) -> Bool {
        text.unicodeScalars.allSatisfy { scalar in
            (0x20...0x7E).contains(scalar.value) || scalar.value == 0x0A || scalar.value == 0x0D || scalar.value == 0x09
        }
    }

    /// Plans how `typeText` should be delivered over ESP32-S3 USB-HID:
    /// - Pure ASCII: split into <= `maxChunkLength` `typeAscii` commands with explicit `return` on newlines.
    /// - Any Chinese / Unicode / Emoji: single clipboard write + `paste` (`Cmd+V`) so IME never mangles characters.
    public static func plan(
        _ text: String,
        maxChunkLength: Int = BLEHIDConstants.maxAsciiChunkLength
    ) -> [BLEHIDTextInputSegment] {
        guard !text.isEmpty else { return [] }
        let normalized = text
            .replacingOccurrences(of: "\r\n", with: "\n")
            .replacingOccurrences(of: "\r", with: "\n")

        guard isPureHIDASCII(normalized) else {
            return [.clipboardPaste(normalized)]
        }

        let chunkLimit = max(8, maxChunkLength)
        let lines = normalized.split(separator: "\n", omittingEmptySubsequences: false)
        var segments: [BLEHIDTextInputSegment] = []
        for (idx, line) in lines.enumerated() {
            if !line.isEmpty {
                var rest = line
                while !rest.isEmpty {
                    let chunk = String(rest.prefix(chunkLimit))
                    segments.append(.ascii(chunk))
                    rest = rest.dropFirst(chunkLimit)
                }
            }
            if idx < lines.count - 1 {
                segments.append(.newline)
            }
        }
        return segments
    }
}
