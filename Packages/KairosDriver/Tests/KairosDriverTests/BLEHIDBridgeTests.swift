import Foundation
import Testing
@testable import KairosDriver

@Suite("BLEHIDProtocol, Dual-Screen Calibration & BLEHIDBridgeDriver")
struct BLEHIDBridgeTests {
    // MARK: - Wire Codec Roundtrip Tests

    @Test("BLEHIDPacketCodec encodes and decodes every firmware command 1:1")
    func codecRoundtripAllCommands() throws {
        let cases: [(UInt32, BLEHIDCommand)] = [
            (1, .ping),
            (2, .home),
            (3, .tap(x: 0.25, y: 0.75)),
            (4, .doubleTap(x: 0.5, y: 0.5)),
            (5, .longPress(x: 0.3333, y: 0.6667, durationMs: 850)),
            (6, .drag(x1: 0.2, y1: 0.8, x2: 0.2, y2: 0.2, durationMs: 420)),
            (7, .scroll(x: 0.5, y: 0.5, dx: -3, dy: 8)),
            (8, .typeAscii(text: "Hello Kairos 123!")),
            (9, .paste),
            (10, .key(name: "return", mods: [])),
            (11, .key(name: "v", mods: [.cmd, .shift])),
            (12, .rehome),
            (13, .setCalibration(
                scaleX: 1.15,
                scaleY: 0.95,
                maxStep: 12,
                stepDelayMs: 15,
                screenWidth: 951,
                screenHeight: 669,
                forceRehome: true
            ))
        ]

        for (id, command) in cases {
            let encoded = try BLEHIDPacketCodec.encode(id: id, command: command)
            #expect(encoded.last == 0x0A, "Every BLE frame must terminate with newline")
            let decoded = try BLEHIDPacketCodec.decodeCommand(from: encoded)
            #expect(decoded.id == id)
            #expect(decoded.command == command)
        }
    }

    @Test("BLEHIDPacketCodec clamps out-of-range coordinates, durations, and calibration bounds")
    func codecClampsUnsafeInputs() throws {
        let tapData = try BLEHIDPacketCodec.encode(id: 1, command: .tap(x: -0.4, y: 1.8))
        let tapDecoded = try BLEHIDPacketCodec.decodeCommand(from: tapData)
        #expect(tapDecoded.command == .tap(x: 0.0, y: 1.0))

        let nanTap = try BLEHIDPacketCodec.encode(id: 2, command: .tap(x: .nan, y: .infinity))
        let nanDecoded = try BLEHIDPacketCodec.decodeCommand(from: nanTap)
        #expect(nanDecoded.command == .tap(x: 0.5, y: 0.5))

        let calData = try BLEHIDPacketCodec.encode(
            id: 3,
            command: .setCalibration(scaleX: 9.0, scaleY: 0.01, maxStep: 99, stepDelayMs: 1, screenWidth: 50, screenHeight: 9999)
        )
        let calDecoded = try BLEHIDPacketCodec.decodeCommand(from: calData)
        #expect(calDecoded.command == .setCalibration(
            scaleX: 2.5,
            scaleY: 0.35,
            maxStep: 40,
            stepDelayMs: 4,
            screenWidth: 200,
            screenHeight: 3000,
            forceRehome: false
        ))
    }

    @Test("BLEHIDPacketCodec decodes status replies and chunks oversized payloads safely")
    func statusDecodeAndChunking() throws {
        let json = Data(#"{"id":7,"ok":true,"cmd":"home","elapsedMs":58,"board":"seeed_xiao_esp32s3","fw":"0.2.5","usb":true,"x":0,"y":0,"scaleX":1.0,"scaleY":1.0,"maxStep":12,"stepDelayMs":15}"#.utf8) + Data([0x0A])
        let reply = try BLEHIDPacketCodec.decodeStatus(from: json)
        #expect(reply.id == 7)
        #expect(reply.ok)
        #expect(reply.cmd == "home")
        #expect(reply.elapsedMs == 58)
        #expect(reply.board == "seeed_xiao_esp32s3")
        #expect(reply.fw == "0.2.5")
        #expect(reply.usb == true)

        let payload = Data(repeating: UInt8(ascii: "A"), count: 145)
        let chunks = BLEHIDPacketCodec.chunkPayload(payload, maxChunkBytes: 40)
        #expect(chunks.count == 4)
        #expect(chunks.map(\.count) == [40, 40, 40, 25])
        #expect(chunks.reduce(Data(), +) == payload)
    }

    // MARK: - iPhone Duo Dual-Screen Calibration & Step Planner

    @Test("BLEHIDDualScreenCalibration distinguishes iPhone Duo folded outer vs unfolded inner displays")
    func duoDualScreenClassification() {
        // Folded outer screen (points & 3x pixels, portrait & landscape)
        #expect(BLEHIDDualScreenCalibration.displayMode(for: PhoneScreenSize(width: 466, height: 678)) == .foldedOuter)
        #expect(BLEHIDDualScreenCalibration.displayMode(for: PhoneScreenSize(width: 678, height: 466)) == .foldedOuter)
        #expect(BLEHIDDualScreenCalibration.displayMode(for: PhoneScreenSize(width: 1398, height: 2034)) == .foldedOuter)
        #expect(BLEHIDDualScreenCalibration.displayMode(for: PhoneScreenSize(width: 1206, height: 2622)) == .foldedOuter)

        // Unfolded inner screen (points & 3x pixels, landscape & portrait)
        #expect(BLEHIDDualScreenCalibration.displayMode(for: PhoneScreenSize(width: 951, height: 669)) == .unfoldedInner)
        #expect(BLEHIDDualScreenCalibration.displayMode(for: PhoneScreenSize(width: 669, height: 951)) == .unfoldedInner)
        #expect(BLEHIDDualScreenCalibration.displayMode(for: PhoneScreenSize(width: 2852, height: 2006)) == .unfoldedInner)
        #expect(BLEHIDDualScreenCalibration.displayMode(for: PhoneScreenSize(width: 2006, height: 2852)) == .unfoldedInner)

        var cal = BLEHIDDualScreenCalibration.default
        cal.outer.scaleX = 0.90
        cal.outer.scaleY = 0.90
        cal.inner.scaleX = 1.25
        cal.inner.scaleY = 1.25

        let outerCmd = cal.calibrationCommand(for: PhoneScreenSize(width: 1398, height: 2034), forceRehome: true)
        #expect(outerCmd == .setCalibration(
            scaleX: 0.90, scaleY: 0.90, maxStep: 12, stepDelayMs: 15,
            screenWidth: 466, screenHeight: 678, forceRehome: true
        ))

        // Unfolded landscape keeps 951x669
        let innerLandscape = cal.calibrationCommand(for: PhoneScreenSize(width: 2852, height: 2006), forceRehome: false)
        #expect(innerLandscape == .setCalibration(
            scaleX: 1.25, scaleY: 1.25, maxStep: 12, stepDelayMs: 15,
            screenWidth: 951, screenHeight: 669, forceRehome: false
        ))

        // Unfolded portrait swaps to 669x951
        let innerPortrait = cal.calibrationCommand(for: PhoneScreenSize(width: 2006, height: 2852), forceRehome: true)
        #expect(innerPortrait == .setCalibration(
            scaleX: 1.25, scaleY: 1.25, maxStep: 12, stepDelayMs: 15,
            screenWidth: 669, screenHeight: 951, forceRehome: true
        ))
    }

    @Test("BLEHIDStepPlanner keeps every step strictly inside linear zone and reaches exact target")
    func linearStepPlannerNoAccelerationDrift() {
        let steps = BLEHIDStepPlanner.planLinearSteps(
            fromX: 0,
            fromY: 0,
            toX: 233,
            toY: 339,
            maxStep: 12
        )
        #expect(!steps.isEmpty)
        for step in steps {
            #expect(abs(Int(step.dx)) <= 12)
            #expect(abs(Int(step.dy)) <= 12)
        }
        let sumX = steps.reduce(0) { $0 + Int($1.dx) }
        let sumY = steps.reduce(0) { $0 + Int($1.dy) }
        #expect(sumX == 233)
        #expect(sumY == 339)

        let rehomeSteps = BLEHIDStepPlanner.planRehomeSteps(spanX: 951, spanY: 669, maxStep: 12)
        #expect(rehomeSteps.count >= 40)
        #expect(rehomeSteps.allSatisfy { $0.dx < 0 && $0.dy < 0 })

        #expect(BLEHIDStepPlanner.shouldAutoRehome(
            previousSize: PhoneScreenSize(width: 1398, height: 2034),
            currentSize: PhoneScreenSize(width: 2852, height: 2006),
            movesSinceRehome: 1
        ))
        #expect(!BLEHIDStepPlanner.shouldAutoRehome(
            previousSize: PhoneScreenSize(width: 1398, height: 2034),
            currentSize: PhoneScreenSize(width: 1398, height: 2034),
            movesSinceRehome: 3
        ))
        #expect(BLEHIDStepPlanner.shouldAutoRehome(
            previousSize: PhoneScreenSize(width: 1398, height: 2034),
            currentSize: PhoneScreenSize(width: 1398, height: 2034),
            movesSinceRehome: 15
        ))
    }

    @Test("BLEHIDTextInputPlanner routes pure ASCII to chunked typeAscii and Chinese/Emoji to clipboard paste")
    func textInputPlannerRouting() {
        #expect(BLEHIDTextInputPlanner.isPureHIDASCII("Hello, World! 123"))
        #expect(!BLEHIDTextInputPlanner.isPureHIDASCII("你好，世界"))
        #expect(!BLEHIDTextInputPlanner.isPureHIDASCII("Go 🚀"))

        let asciiPlan = BLEHIDTextInputPlanner.plan("line1\r\nline2", maxChunkLength: 80)
        #expect(asciiPlan == [.ascii("line1"), .newline, .ascii("line2")])

        let longAscii = String(repeating: "a", count: 95)
        let chunkedPlan = BLEHIDTextInputPlanner.plan(longAscii, maxChunkLength: 40)
        #expect(chunkedPlan == [
            .ascii(String(repeating: "a", count: 40)),
            .ascii(String(repeating: "a", count: 40)),
            .ascii(String(repeating: "a", count: 15))
        ])

        let chinesePlan = BLEHIDTextInputPlanner.plan("打开微信给刘海发消息：晚上见！🎉")
        #expect(chinesePlan == [.clipboardPaste("打开微信给刘海发消息：晚上见！🎉")])
    }

    // MARK: - BLEHIDBridgeDriver End-to-End Mock Transport Tests

    @MainActor
    private final class MockBLETransport: BLEHIDTransport {
        var onStateChange: (@MainActor (BLEHIDConnectionState) -> Void)?
        var onStatusData: (@MainActor (Data) -> Void)?
        var maxWriteChunkBytes: Int = 180

        var scanCount = 0
        var disconnectCount = 0
        var sentCommands: [(id: UInt32, command: BLEHIDCommand)] = []
        var replyOverride: (@MainActor (UInt32, BLEHIDCommand) -> BLEHIDStatusReply?)?
        var suppressReplies = false

        func startScanningAndConnect() {
            scanCount += 1
            onStateChange?(.ready(peripheralName: BLEHIDConstants.deviceName, board: nil, firmwareVersion: nil))
        }

        func disconnect() {
            disconnectCount += 1
            onStateChange?(.idle)
        }

        func writeCommandData(_ data: Data) async throws {
            let decoded = try BLEHIDPacketCodec.decodeCommand(from: data)
            sentCommands.append(decoded)
            guard !suppressReplies else { return }

            let reply = replyOverride?(decoded.id, decoded.command) ?? BLEHIDStatusReply(
                id: decoded.id,
                ok: true,
                cmd: decoded.command.wireName,
                elapsedMs: 18,
                board: "seeed_xiao_esp32s3",
                fw: "0.2.5",
                usb: true
            )
            let encoded = try JSONEncoder().encode(reply) + Data([0x0A])
            Task { @MainActor [weak self] in
                self?.onStatusData?(encoded)
            }
        }
    }

    @Test("BLEHIDBridgeDriver executes home, tap, doubleTap, longPress, drag, scroll, and auto-recalibrates on Duo unfold")
    @MainActor
    func driverPointerAndDuoScreenSwitch() async throws {
        let transport = MockBLETransport()
        var currentSize = PhoneScreenSize(width: 1398, height: 2034) // Folded outer
        var cal = BLEHIDDualScreenCalibration.default
        cal.outer.scaleX = 0.95
        cal.outer.scaleY = 0.95
        cal.inner.scaleX = 1.20
        cal.inner.scaleY = 1.20

        let driver = BLEHIDBridgeDriver(
            transport: transport,
            calibration: cal,
            clipboardWriter: { _ in },
            commandTimeout: .seconds(2),
            pasteSettleDelay: .zero
        )
        driver.screenSizeProvider = { currentSize }
        driver.scanAndConnect()
        try await Task.sleep(for: .milliseconds(30))

        #expect(driver.backend == .bleHIDBridge)
        #expect(driver.state == .ready)
        #expect(driver.inputReady)

        let homeReply = try await driver.home()
        #expect(homeReply.ok)
        #expect(homeReply.cmd == "home")

        _ = try await driver.tap(nx: 0.5, ny: 0.5)
        _ = try await driver.doubleTap(nx: 0.4, ny: 0.6)
        _ = try await driver.longPress(nx: 0.3, ny: 0.7, duration: 0.9)
        _ = try await driver.drag(fromX: 0.5, fromY: 0.8, toX: 0.5, toY: 0.2, duration: 0.4)
        _ = try await driver.scroll(nx: 0.5, ny: 0.5, dx: 0, dy: -6)

        // Unfold iPhone Duo -> next tap must push inner calibration with forceRehome=true
        currentSize = PhoneScreenSize(width: 2852, height: 2006)
        _ = try await driver.tap(nx: 0.8, ny: 0.2)

        #expect(driver.activeDisplayMode == .unfoldedInner)

        let cmds = transport.sentCommands.map(\.command)
        #expect(cmds.contains(.home))
        #expect(cmds.contains(.tap(x: 0.5, y: 0.5)))
        #expect(cmds.contains(.doubleTap(x: 0.4, y: 0.6)))
        #expect(cmds.contains(.longPress(x: 0.3, y: 0.7, durationMs: 900)))
        #expect(cmds.contains(.drag(x1: 0.5, y1: 0.8, x2: 0.5, y2: 0.2, durationMs: 400)))
        #expect(cmds.contains(.scroll(x: 0.5, y: 0.5, dx: 0, dy: -6)))
        #expect(cmds.contains(.setCalibration(
            scaleX: 1.20, scaleY: 1.20, maxStep: 12, stepDelayMs: 15,
            screenWidth: 951, screenHeight: 669, forceRehome: true
        )))
    }

    @Test("BLEHIDBridgeDriver types ASCII directly and routes Chinese/Emoji via clipboard + Cmd+V paste")
    @MainActor
    func driverAsciiAndChineseClipboardPaste() async throws {
        let transport = MockBLETransport()
        var pastedClipboardTexts: [String] = []

        let driver = BLEHIDBridgeDriver(
            transport: transport,
            clipboardWriter: { text in pastedClipboardTexts.append(text) },
            commandTimeout: .seconds(2),
            pasteSettleDelay: .zero
        )
        driver.scanAndConnect()
        await driver.waitForHandshake()
        transport.sentCommands.removeAll()

        _ = try await driver.typeText("hello\nworld")
        _ = try await driver.typeText("你好，人马！打开微信 🎉")
        _ = try await driver.pressKey("backspace")

        #expect(pastedClipboardTexts == ["你好，人马！打开微信 🎉"])
        #expect(transport.sentCommands.map(\.command) == [
            .typeAscii(text: "hello"),
            .key(name: "return", mods: []),
            .typeAscii(text: "world"),
            .paste,
            .key(name: "backspace", mods: [])
        ])
    }

    @Test("BLEHIDBridgeDriver surfaces clear errors when disconnected, clipboard fails, or firmware returns error")
    @MainActor
    func driverErrorSurfacing() async {
        let transport = MockBLETransport()
        let driver = BLEHIDBridgeDriver(
            transport: transport,
            clipboardWriter: { _ in throw BLEHIDDriverError.clipboardWriteFailed("blocked") },
            commandTimeout: .milliseconds(80),
            pasteSettleDelay: .zero
        )

        // 1) Not connected
        do {
            _ = try await driver.home()
            Issue.record("Expected notConnected error")
        } catch let err as BLEHIDDriverError {
            #expect(err == .notConnected)
        } catch {
            Issue.record("Unexpected error: \(error)")
        }

        // 2) Connected -> clipboard failure does not send stale paste
        driver.scanAndConnect()
        try? await Task.sleep(for: .milliseconds(30))
        transport.sentCommands.removeAll()

        do {
            _ = try await driver.typeText("中文测试")
            Issue.record("Expected clipboardWriteFailed error")
        } catch let err as BLEHIDDriverError {
            #expect(err == .clipboardWriteFailed("blocked"))
        } catch {
            Issue.record("Unexpected error: \(error)")
        }
        #expect(!transport.sentCommands.map(\.command).contains(.paste))

        // 3) Firmware error reply
        transport.replyOverride = { id, cmd in
            BLEHIDStatusReply(id: id, ok: false, cmd: cmd.wireName, error: "usb_not_mounted")
        }
        do {
            _ = try await driver.home()
            Issue.record("Expected firmwareReportedError")
        } catch let err as BLEHIDDriverError {
            #expect(err == .firmwareReportedError("usb_not_mounted"))
        } catch {
            Issue.record("Unexpected error: \(error)")
        }

        // 4) Timeout
        transport.replyOverride = nil
        transport.suppressReplies = true
        do {
            _ = try await driver.rehome()
            Issue.record("Expected commandTimedOut")
        } catch let err as BLEHIDDriverError {
            #expect(err == .commandTimedOut("rehome"))
        } catch {
            Issue.record("Unexpected error: \(error)")
        }
    }
}
