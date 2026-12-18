import CoreGraphics
import CoreVideo
import Foundation
import Testing
@testable import KairosDriver

// Kairos-specific behaviour on top of the upstream cell-use core:
// rotation without disconnect, full-screen edges, and the unified driver seam.

private let portrait = PhoneScreenSize(width: 1206, height: 2622)
private let landscape = PhoneScreenSize(width: 2622, height: 1206)

private func frame(_ runner: PhoneActionRunner, _ at: Double, _ size: PhoneScreenSize) -> PhoneFrame {
    PhoneFrame(runID: runner.snapshot.runID, width: size.width, height: size.height,
               capturedAt: at, portrait: size.isPortrait)
}

// MARK: Runner

@Test func runnerSurvivesRotationBehindAGenerationFence() throws {
    var runner = PhoneActionRunner()
    runner.start(at: 0)
    _ = runner.offer(frame(runner, 3, portrait), inputReady: true, now: 3)
    let first = frame(runner, 3.5, portrait)
    let firstOffered = runner.offer(first, inputReady: true, now: 3.5)
    #expect(firstOffered)
    let firstCommand = runner.resolve(PhoneDecision(runID: first.runID, observationID: first.id,
                                                    action: .tap(x: 0.5, y: 0.01)), now: 3.6)
    let tap = try #require(firstCommand)
    #expect(tap.screenGeneration == 0 && tap.imageHeight == 2622)
    runner.acknowledge(command: tap.id, accepted: true, now: 3.7)

    // The phone rotates. The first landscape frame only opens the new generation.
    let rotated = frame(runner, 4.8, landscape)
    let rotatedOffered = runner.offer(rotated, inputReady: true, now: 4.8)
    #expect(!rotatedOffered)
    #expect(runner.active && runner.snapshot.stopReason == nil)
    #expect(runner.snapshot.screenGeneration == 1)
    let settled = frame(runner, 5.0, landscape)
    let settledOffered = runner.offer(settled, inputReady: true, now: 5.0)
    #expect(settledOffered)
    let nextCommand = runner.resolve(PhoneDecision(runID: settled.runID, observationID: settled.id,
                                                   action: .swipe(fromX: 0.5, fromY: 0.99, toX: 0.5, toY: 0.4, duration: 0.3)),
                                     now: 5.1)
    let next = try #require(nextCommand)
    #expect(next.screenGeneration == 1 && next.imageWidth == 2622 && next.imageHeight == 1206)
}

@Test func runnerAcceptsLandscapeFromTheStart() {
    var runner = PhoneActionRunner()
    runner.start(at: 0)
    _ = runner.offer(frame(runner, 3, landscape), inputReady: true, now: 3)
    let offered = runner.offer(frame(runner, 3.2, landscape), inputReady: true, now: 3.2)
    #expect(offered)
}

// MARK: Connection setup

@MainActor private final class StubConnection: PhoneConnectionDriver {
    var onEvent: ((PhoneConnectionEvent) -> Void)?
    func startTunnel() async throws {}
    func savedDevices() async throws -> [PhonePairedDevice] { [PhonePairedDevice(id: "p", name: "Phone")] }
    func pair(onCode: @escaping @MainActor (String) -> Void) async throws -> PhonePairedDevice { .init(id: "p", name: "Phone") }
    func open(deviceID: String) async throws {}
    func close() async {}
}

@MainActor private func settle(_ condition: @escaping @MainActor () -> Bool) async throws {
    for _ in 0..<1000 { if condition() { return }; await Task.yield() }
    Issue.record("condition never settled")
}

@Test @MainActor func setupTreatsFreshLandscapeAsReadyAndNeverBlamesOrientation() async throws {
    let driver = StubConnection()
    var now = 10.0
    let setup = PhoneConnectionSetup(driver: driver, now: { now }, readinessTimeout: 5)
    setup.connect()
    try await settle { setup.state == .checkingReadiness }
    driver.onEvent?(.inputReady(true))
    driver.onEvent?(.frame(capturedAt: 10, portrait: false))
    #expect(setup.state == .ready)
    driver.onEvent?(.inputReady(false))
    now = 16
    driver.onEvent?(.frame(capturedAt: 16, portrait: false))
    try await settle { setup.state == .needsAction(.inputUnavailable) }
    await setup.disconnect()
}

// MARK: Renderer

private func solidImage(width: Int, height: Int, gray: CGFloat) -> CGImage {
    let context = CGContext(data: nil, width: width, height: height, bitsPerComponent: 8, bytesPerRow: 0,
                            space: CGColorSpaceCreateDeviceRGB(),
                            bitmapInfo: CGImageAlphaInfo.premultipliedFirst.rawValue)!
    context.setFillColor(CGColor(gray: gray, alpha: 1))
    context.fill(CGRect(x: 0, y: 0, width: width, height: height))
    return context.makeImage()!
}

@Test func rendererFlagsStillFramesAndFollowsRotation() async throws {
    let renderer = SkydiveRenderer(width: 390, height: 844)
    let t0 = Date(timeIntervalSince1970: 0), t1 = t0.addingTimeInterval(0.1), t2 = t0.addingTimeInterval(0.2)
    let a = try #require(await renderer.prepare(solidImage(width: 1206, height: 2622, gray: 0.2), time: t0, compareWith: nil))
    #expect(!a.duplicate && a.geometryGeneration == 0)
    let same = try #require(await renderer.prepare(solidImage(width: 1206, height: 2622, gray: 0.2), time: t1, compareWith: t0))
    #expect(same.duplicate)
    let changed = try #require(await renderer.prepare(solidImage(width: 1206, height: 2622, gray: 0.8), time: t1, compareWith: t0))
    #expect(!changed.duplicate)

    // Landscape source: long edge kept, aspect follows, never compared against portrait.
    let wide = try #require(await renderer.prepare(solidImage(width: 2622, height: 1206, gray: 0.8), time: t2, compareWith: t1))
    #expect(!wide.duplicate && wide.width > wide.height && wide.width == 844)
    #expect(wide.geometryGeneration == 1)
    #expect(CVPixelBufferGetWidth(wide.buffer) == wide.width)
}

@Test func fittedSizeKeepsLongEdgeAndEvenDimensions() {
    let p = SkydiveRenderer.fittedSize(sourceWidth: 1206, sourceHeight: 2622, longEdge: 844)
    #expect(p.height == 844 && p.width % 2 == 0 && abs(p.width - 388) <= 2)
    let l = SkydiveRenderer.fittedSize(sourceWidth: 2622, sourceHeight: 1206, longEdge: 844)
    #expect(l.width == 844 && l.height == p.width)
}

@Test func scaledToWidthKeeps720WidthAndEvenDimensions() async throws {
    let portraitScaled = SkydiveRenderer.scaledToWidth(sourceWidth: 1290, sourceHeight: 2796, targetWidth: 720)
    #expect(portraitScaled.width == 720 && portraitScaled.height == 1560)
    #expect(portraitScaled.width % 2 == 0 && portraitScaled.height % 2 == 0)

    let landscapeScaled = SkydiveRenderer.scaledToWidth(sourceWidth: 2796, sourceHeight: 1290, targetWidth: 720)
    #expect(landscapeScaled.width == 720 && landscapeScaled.height == 332)
    #expect(landscapeScaled.width % 2 == 0 && landscapeScaled.height % 2 == 0)

    let renderer = SkydiveRenderer(targetWidth: 720, height: 1560)
    let t0 = Date(timeIntervalSince1970: 0), t1 = t0.addingTimeInterval(0.1)
    let p = try #require(await renderer.prepare(solidImage(width: 1290, height: 2796, gray: 0.4), time: t0, compareWith: nil))
    #expect(p.width == 720 && p.height == 1560 && CVPixelBufferGetWidth(p.buffer) == 720 && CVPixelBufferGetHeight(p.buffer) == 1560)
    let l = try #require(await renderer.prepare(solidImage(width: 2796, height: 1290, gray: 0.6), time: t1, compareWith: nil))
    #expect(l.width == 720 && l.height == 332 && CVPixelBufferGetWidth(l.buffer) == 720 && CVPixelBufferGetHeight(l.buffer) == 332)
}

// MARK: Glide commands

@Test func glideAllowsFullScreenEdgesByDefault() throws {
    var cursor = GlideCursor(width: 1206, height: 2622)
    let topEdge = try cursor.decode(["type": "computer.click", "x": 600.0, "y": 10.0])
    #expect(topEdge == .tap(x: 600.0 / 1206, y: 10.0 / 2622))
    let homeBar = try cursor.decode(["type": "computer.drag", "from": ["x": 603.0, "y": 2615.0],
                                     "to": ["x": 603.0, "y": 1500.0]])
    #expect(homeBar?.kind == "swipe")

    var strict = GlideCursor(width: 1206, height: 2622, verticalBounds: GlideCursor.upstreamAppArea)
    var rejected = false
    do { _ = try strict.decode(["type": "computer.click", "x": 600.0, "y": 10.0]) } catch is GlideError { rejected = true }
    #expect(rejected)
}

@Test func glideCursorRescalesAcrossRotation() throws {
    var cursor = GlideCursor(width: 1206, height: 2622)
    _ = try cursor.decode(["type": "computer.move", "x": 603.0, "y": 1311.0])
    cursor.resize(width: 2622, height: 1206)
    #expect(cursor.width == 2622 && cursor.height == 1206)
    #expect(abs((cursor.x ?? 0) - 1311) < 1 && abs((cursor.y ?? 0) - 603) < 1)
    // A relative move after rotation uses the new geometry.
    let tap = try cursor.decode(["type": "computer.click", "x": ["relative": 100.0]])
    #expect(tap == .tap(x: 1411.0 / 2622, y: 603.0 / 1206))
}

@Test func rotationFencesQueuedCommandsLikeNavigation() {
    var feedback = NavigationFeedback()
    let change = Date(timeIntervalSince1970: 100)
    feedback.screenChanged(at: change)
    #expect(feedback.generation == 1)
    #expect(!feedback.accepts(arrival: 1, kind: "computer.click"))
    #expect(feedback.accepts(arrival: 1, kind: "computer.inspect"))
    #expect(!feedback.ready(previous: change.addingTimeInterval(0.1), frame: change.addingTimeInterval(0.2)))
    #expect(feedback.ready(previous: change.addingTimeInterval(0.1), frame: change.addingTimeInterval(0.4)))
    feedback.published(at: 5)
    #expect(!feedback.accepts(arrival: 4, kind: "computer.click"))
    #expect(feedback.accepts(arrival: 5, kind: "computer.click"))
}

// MARK: Unified driver

@MainActor final class SimulatedPhoneDriver: PhoneControlDriver {
    let backend = PhoneControlBackend.simulated
    var state: PhoneConnectionState = .idle
    var inputReady = false
    var currentScreenSize: PhoneScreenSize? = portrait
    var clock = 0.0
    var sent: [PhoneInputEvent] = []
    var onSend: ((Int) -> Void)?
    func connect(deviceID: String?) async throws { state = .ready; inputReady = true }
    func capture(runID: UUID) async throws -> PhoneScreenCapture {
        guard state.isReady, let size = currentScreenSize else { throw PhoneControlError.notReady }
        return PhoneScreenCapture(frame: PhoneFrame(runID: runID, width: size.width, height: size.height,
                                                    capturedAt: clock, portrait: size.isPortrait),
                                  png: Data([137, 80, 78, 71]))
    }
    func send(_ event: PhoneInputEvent) async throws { sent.append(event); onSend?(sent.count) }
    func disconnect() async { state = .idle; inputReady = false }
}

private func command(_ action: PhoneAction, _ size: PhoneScreenSize) -> PhoneActionRunner.InputCommand {
    PhoneActionRunner.InputCommand(id: UUID(), observationID: UUID(), action: action,
                                   imageWidth: size.width, imageHeight: size.height, screenGeneration: 0)
}

@Test @MainActor func performRefusesCommandsDecidedOnAnotherGeometry() async throws {
    let driver = SimulatedPhoneDriver()
    await #expect(throws: PhoneControlError.notReady) { try await driver.perform(command(.tap(x: 0.5, y: 0.5), portrait)) }
    try await driver.connect(deviceID: nil)
    driver.currentScreenSize = landscape
    await #expect(throws: PhoneControlError.geometryChanged) { try await driver.perform(command(.tap(x: 0.5, y: 0.5), portrait)) }
    #expect(driver.sent.isEmpty)
    try await driver.perform(command(.tap(x: 0.5, y: 0.5), landscape))
    #expect(driver.sent == [.tap(x: 0.5, y: 0.5)])
}

@Test @MainActor func rotationMidSwipeReleasesTouchAndNeverReplays() async throws {
    let driver = SimulatedPhoneDriver()
    try await driver.connect(deviceID: nil)
    driver.onSend = { count in if count == 3 { driver.currentScreenSize = landscape } }
    let swipe = command(.swipe(fromX: 0.5, fromY: 0.9, toX: 0.5, toY: 0.2, duration: 0.3), portrait)
    await #expect(throws: PhoneInputDelivery.Failure.self) { try await driver.perform(swipe, sleep: { _ in }) }
    #expect(driver.sent.count == 4 && driver.sent.last == .releaseAll)
}

/// Runner + scripted agent + driver, with the phone rotating between steps.
@Test @MainActor func endToEndLoopKeepsRunningThroughRotation() async throws {
    let driver = SimulatedPhoneDriver()
    try await driver.connect(deviceID: nil)
    let agent = ScriptedPhoneAgent(actions: [.tap(x: 0.1, y: 0.02), .tap(x: 0.9, y: 0.97), .finish])
    var config = PhoneActionRunner.Configuration(); config.initialDelay = 0.1; config.afterTapDelay = 0.1
    var runner = PhoneActionRunner(configuration: config)
    runner.start(at: 0)
    var decisions = 0
    for step in 0..<40 where runner.active {
        driver.clock = 0.2 + Double(step) * 0.2
        if step == 3 { driver.currentScreenSize = landscape }
        let capture = try await driver.capture(runID: runner.snapshot.runID)
        guard runner.offer(capture.frame, inputReady: driver.inputReady, now: driver.clock) else { continue }
        let observation = PhoneObservation(frame: capture.frame, screenshotPNG: capture.png, decisionIndex: decisions,
                                           acceptedTapCount: runner.snapshot.acceptedTapCount)
        decisions += 1
        let decision = try await agent.nextAction(for: observation)
        guard let cmd = runner.resolve(decision, now: driver.clock + 0.05) else { continue }
        try await driver.perform(cmd, sleep: { _ in })
        runner.acknowledge(command: cmd.id, accepted: true, now: driver.clock + 0.06)
    }
    #expect(runner.snapshot.status == .completed)
    #expect(runner.snapshot.acceptedTapCount == 2)
    #expect(runner.snapshot.screenGeneration == 1)
    #expect(driver.sent == [.tap(x: 0.1, y: 0.02), .tap(x: 0.9, y: 0.97)])
}
