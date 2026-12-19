import Foundation
import Network
import UIKit
import XCTest

/// Lightweight native HTTP/1.1 JSON server powered by `Network.framework` (`NWListener`).
/// Runs ONLY inside an active `KairosRunnerTests` (`XCTestCase`) session on `127.0.0.1:8789`
/// (or `KAIROS_RUNNER_PORT`) and executes touch, gesture, Unicode/Chinese text, key, and Home
/// actions on the active display (`LCD` / unfolded `LCD-1`) via `XCTRunnerDaemonSession` and
/// `XCUIApplication(bundleIdentifier: "com.apple.springboard")`.
final class KairosRunnerHTTPServer: @unchecked Sendable {
    struct Request: Sendable {
        let method: String
        let path: String
        let body: Data
    }

    struct Response: Sendable {
        let statusCode: Int
        let reason: String
        let body: Data

        static func json(_ statusCode: Int = 200, reason: String = "OK", object: [String: Any]) -> Response {
            let data = (try? JSONSerialization.data(withJSONObject: object, options: [])) ?? Data("{}".utf8)
            return Response(statusCode: statusCode, reason: reason, body: data)
        }

        static func error(_ statusCode: Int, reason: String = "Bad Request", message: String) -> Response {
            json(statusCode, reason: reason, object: ["ok": false, "error": message])
        }
    }

    private struct ActiveDisplayGeometry {
        let displayID: UInt64
        let width: Double
        let height: Double
        let interfaceOrientation: Int
        let deviceOrientation: Int
        let capturedAt: CFAbsoluteTime
    }

    private struct CachedScreenSize {
        let width: Double
        let height: Double
        let capturedAt: CFAbsoluteTime
    }

    private let port: UInt16
    private let xctestSessionActive: Bool
    private let queue = DispatchQueue(label: "io.haipro.kairos.runner.http", qos: .userInteractive)
    private var listener: NWListener?
    private let onShutdown: @Sendable () -> Void
    private var cachedGeometry: ActiveDisplayGeometry?
    private var cachedScreenSizes: [String: CachedScreenSize] = [:]
    private var cachedOrientation: (displayID: UInt64, orientation: Int, capturedAt: CFAbsoluteTime)?
    private var pasteboardRestoreWorkItem: DispatchWorkItem?
    private var savedPasteboardItems: [[String: Any]]?
    private var lastWrittenPasteboardChangeCount: Int?

    init(
        port: UInt16 = 8789,
        xctestSessionActive: Bool = false,
        onShutdown: @escaping @Sendable () -> Void
    ) {
        self.port = port
        self.xctestSessionActive = xctestSessionActive
        self.onShutdown = onShutdown
    }

    func start() throws {
        guard xctestSessionActive else {
            throw NSError(
                domain: "KairosRunner",
                code: -2,
                userInfo: [NSLocalizedDescriptionKey: "Refusing to bind port \(port) outside an active XCTestCase session"]
            )
        }
        guard let nwPort = NWEndpoint.Port(rawValue: port) else {
            throw NSError(domain: "KairosRunner", code: -1, userInfo: [NSLocalizedDescriptionKey: "Invalid port \(port)"])
        }
        let params = NWParameters.tcp
        params.allowLocalEndpointReuse = true
        params.requiredLocalEndpoint = NWEndpoint.hostPort(host: .ipv4(.loopback), port: nwPort)

        let listener = try NWListener(using: params)
        listener.stateUpdateHandler = { state in
            switch state {
            case .ready:
                NSLog("[KairosRunner] HTTP listener ready on 127.0.0.1:%u", self.port)
            case .failed(let error):
                NSLog("[KairosRunner] HTTP listener failed: %@", error.localizedDescription)
            default:
                break
            }
        }
        listener.newConnectionHandler = { [weak self] connection in
            self?.handleConnection(connection)
        }
        listener.start(queue: queue)
        self.listener = listener
    }

    func stop() {
        listener?.cancel()
        listener = nil
    }

    private func handleConnection(_ connection: NWConnection) {
        connection.start(queue: queue)
        receiveHTTPRequest(on: connection, buffer: Data())
    }

    private func receiveHTTPRequest(on connection: NWConnection, buffer: Data) {
        connection.receive(minimumIncompleteLength: 1, maximumLength: 65536) { [weak self] data, _, isComplete, error in
            guard let self else {
                connection.cancel()
                return
            }
            if let error {
                NSLog("[KairosRunner] receive error: %@", error.localizedDescription)
                connection.cancel()
                return
            }
            var accumulated = buffer
            if let data, !data.isEmpty {
                accumulated.append(data)
            }
            if let request = Self.parseHTTPRequest(accumulated) {
                // Always execute XCTest / XCUIAutomation calls directly on the main thread's
                // active XCTWaiter RunLoop (never on a background NWConnection queue).
                DispatchQueue.main.async {
                    let response = MainActor.assumeIsolated {
                        self.dispatchOnMainRunLoop(request)
                    }
                    self.queue.async {
                        self.send(response, on: connection)
                    }
                }
                return
            }
            if isComplete {
                let response = Response.error(400, message: "incomplete_http_request")
                self.send(response, on: connection)
                return
            }
            if accumulated.count > 1_048_576 {
                let response = Response.error(413, reason: "Payload Too Large", message: "request_too_large")
                self.send(response, on: connection)
                return
            }
            self.receiveHTTPRequest(on: connection, buffer: accumulated)
        }
    }

    private func send(_ response: Response, on connection: NWConnection) {
        let header =
            "HTTP/1.1 \(response.statusCode) \(response.reason)\r\n" +
            "Content-Type: application/json; charset=utf-8\r\n" +
            "Content-Length: \(response.body.count)\r\n" +
            "Connection: close\r\n\r\n"
        var payload = Data(header.utf8)
        payload.append(response.body)
        connection.send(content: payload, completion: .contentProcessed { _ in
            connection.cancel()
        })
    }

    private static func parseHTTPRequest(_ data: Data) -> Request? {
        let separator = Data([0x0D, 0x0A, 0x0D, 0x0A]) // \r\n\r\n
        guard let headerEndRange = data.range(of: separator) else {
            return nil
        }
        let headerData = data.subdata(in: 0..<headerEndRange.lowerBound)
        guard let headerText = String(data: headerData, encoding: .utf8) else {
            return nil
        }
        let lines = headerText.components(separatedBy: "\r\n")
        guard let requestLine = lines.first else { return nil }
        let parts = requestLine.split(separator: " ")
        guard parts.count >= 2 else { return nil }
        let method = String(parts[0]).uppercased()
        let rawPath = String(parts[1])
        let path = rawPath.split(separator: "?", maxSplits: 1).first.map(String.init) ?? rawPath

        var contentLength = 0
        for line in lines.dropFirst() {
            if let colon = line.firstIndex(of: ":") {
                let key = line[..<colon].trimmingCharacters(in: .whitespaces).lowercased()
                if key == "content-length" {
                    let val = line[line.index(after: colon)...].trimmingCharacters(in: .whitespaces)
                    contentLength = Int(val) ?? 0
                }
            }
        }

        let bodyStart = headerEndRange.upperBound
        let availableBody = data.count - bodyStart
        guard availableBody >= contentLength else {
            return nil
        }
        let body = contentLength > 0 ? data.subdata(in: bodyStart..<(bodyStart + contentLength)) : Data()
        return Request(method: method, path: path, body: body)
    }

    // MARK: - Main-Thread XCTest RunLoop Action Dispatch

    @MainActor
    private func dispatchOnMainRunLoop(_ request: Request) -> Response {
        switch (request.method, request.path) {
        case ("GET", "/health"):
            return handleHealth()
        case ("POST", "/tap"):
            return handleTap(request.body)
        case ("POST", "/doubleTap"):
            return handleDoubleTap(request.body)
        case ("POST", "/longPress"):
            return handleLongPress(request.body)
        case ("POST", "/drag"):
            return handleDrag(request.body)
        case ("POST", "/type"):
            return handleType(request.body)
        case ("POST", "/key"):
            return handleKey(request.body)
        case ("POST", "/home"):
            return handleHome()
        case ("POST", "/shutdown"):
            onShutdown()
            return .json(object: ["ok": true])
        default:
            return .error(404, reason: "Not Found", message: "unknown_route: \(request.method) \(request.path)")
        }
    }

    @MainActor
    private func decodeJSON(_ data: Data) -> [String: Any]? {
        guard !data.isEmpty else { return [:] }
        return (try? JSONSerialization.jsonObject(with: data)) as? [String: Any]
    }

    @MainActor
    private func clampedNormalized(_ value: Double) -> Double {
        guard value.isFinite else { return 0.5 }
        return min(1.0, max(0.0, value))
    }

    @MainActor
    private var springboard: XCUIApplication {
        XCUIApplication(bundleIdentifier: "com.apple.springboard")
    }

    /// Fast non-screenshot active display context (`displayID` + `interfaceOrientation`).
    @MainActor
    private func resolveActiveDisplayContext(forceOrientationRefresh: Bool = false) -> (displayID: UInt64, interfaceOrientation: Int, deviceOrientation: Int) {
        let now = CFAbsoluteTimeGetCurrent()
        let screen = XCUIScreen.main
        let currentDisplayID = KairosXCTestBridge.displayID(for: screen)
        let devOri = XCUIDevice.shared.orientation.rawValue

        let ifaceOri: Int
        if !forceOrientationRefresh,
           let cached = cachedOrientation,
           cached.displayID == currentDisplayID,
           (now - cached.capturedAt) < 0.8 {
            ifaceOri = cached.orientation
        } else {
            let queried = KairosXCTestBridge.currentInterfaceOrientation(withTimeout: 0.4)
            cachedOrientation = (displayID: currentDisplayID, orientation: queried, capturedAt: now)
            ifaceOri = queried
        }
        return (currentDisplayID, ifaceOri, devOri)
    }

    /// Resolves the true active display geometry (`XCUIScreen.main`), accurately tracking
    /// iPhone Duo fold/unfold (`LCD` displayID=1 vs `LCD-1` displayID=2) and display orientation.
    /// Caches point dimensions by `(displayID, interfaceOrientation)` for 30s so repeated actions
    /// and `/health` probes never stall on redundant `XCUIScreen.main.screenshot()` daemon IPCs.
    @MainActor
    private func resolveActiveDisplayGeometry(
        forceRefresh: Bool = false,
        allowScreenshot: Bool = true
    ) -> ActiveDisplayGeometry {
        let now = CFAbsoluteTimeGetCurrent()
        let screen = XCUIScreen.main
        let context = resolveActiveDisplayContext(forceOrientationRefresh: forceRefresh)
        let cacheKey = "\(context.displayID)-\(context.interfaceOrientation)"

        if !forceRefresh,
           let cachedSize = cachedScreenSizes[cacheKey],
           (now - cachedSize.capturedAt) < 30.0 {
            let geometry = ActiveDisplayGeometry(
                displayID: context.displayID,
                width: cachedSize.width,
                height: cachedSize.height,
                interfaceOrientation: context.interfaceOrientation,
                deviceOrientation: context.deviceOrientation,
                capturedAt: cachedSize.capturedAt
            )
            cachedGeometry = geometry
            return geometry
        }

        var width: Double = 0
        var height: Double = 0

        let boundsSize = KairosXCTestBridge.boundsSize(for: screen)
        if boundsSize.width > 0 && boundsSize.height > 0 {
            let isLandscape = context.interfaceOrientation == 3 || context.interfaceOrientation == 4
            let rawW = Double(boundsSize.width)
            let rawH = Double(boundsSize.height)
            if isLandscape && rawW < rawH {
                width = rawH
                height = rawW
            } else if !isLandscape && rawW > rawH {
                width = rawH
                height = rawW
            } else {
                width = rawW
                height = rawH
            }
        }

        if (width <= 0 || height <= 0) && allowScreenshot {
            let shotSize = screen.screenshot().image.size
            if shotSize.width > 0 && shotSize.height > 0 {
                width = Double(shotSize.width)
                height = Double(shotSize.height)
            }
        }

        if width <= 0 || height <= 0 {
            if let prev = cachedGeometry, prev.displayID == context.displayID, prev.width > 0, prev.height > 0 {
                width = prev.width
                height = prev.height
            } else {
                let sbFrame = springboard.frame
                width = sbFrame.width > 0 ? Double(sbFrame.width) : 393.0
                height = sbFrame.height > 0 ? Double(sbFrame.height) : 852.0
            }
        }

        cachedScreenSizes[cacheKey] = CachedScreenSize(width: width, height: height, capturedAt: now)
        let geometry = ActiveDisplayGeometry(
            displayID: context.displayID,
            width: width,
            height: height,
            interfaceOrientation: context.interfaceOrientation,
            deviceOrientation: context.deviceOrientation,
            capturedAt: now
        )
        cachedGeometry = geometry
        return geometry
    }

    @MainActor
    private func pointInActiveDisplay(nx: Double, ny: Double, geometry: ActiveDisplayGeometry) -> CGPoint {
        CGPoint(
            x: clampedNormalized(nx) * geometry.width,
            y: clampedNormalized(ny) * geometry.height
        )
    }

    @MainActor
    private func fallbackCoordinate(for point: CGPoint) -> XCUICoordinate {
        springboard
            .coordinate(withNormalizedOffset: CGVector(dx: 0, dy: 0))
            .withOffset(CGVector(dx: point.x, dy: point.y))
    }

    @MainActor
    private func handleHealth() -> Response {
        let daemonActive = KairosXCTestBridge.isDaemonSessionActive()
        let active = xctestSessionActive && daemonActive
        guard active else {
            return .json(
                503,
                reason: "Service Unavailable",
                object: [
                    "ok": false,
                    "xctestActive": false,
                    "daemonActive": daemonActive,
                    "pid": ProcessInfo.processInfo.processIdentifier,
                    "error": "xctest_session_inactive"
                ]
            )
        }

        // Never trigger a slow screenshot on /health: return cached or bounds-derived geometry in <5ms
        // so live health probes never time out and trigger spurious runner relaunches.
        let geometry = resolveActiveDisplayGeometry(forceRefresh: false, allowScreenshot: false)
        return .json(object: [
            "ok": true,
            "xctestActive": true,
            "daemonActive": daemonActive,
            "pid": ProcessInfo.processInfo.processIdentifier,
            "displayID": geometry.displayID,
            "interfaceOrientation": geometry.interfaceOrientation,
            "width": geometry.width,
            "height": geometry.height,
            "orientation": geometry.deviceOrientation
        ])
    }

    /// Returns to the iOS Home Screen reliably on iOS 27.4 physical devices (including iPhone Duo).
    /// On iOS 27.4 physical iPhone Duo, `XCUIDevice.shared.press(.home)` stalls ~5.5s and is ignored,
    /// whereas `XCUIApplication(bundleIdentifier: "com.apple.springboard").activate()` reliably returns
    /// to the Home Screen via FrontBoard/SpringBoard.
    @MainActor
    private func handleHome() -> Response {
        guard xctestSessionActive && KairosXCTestBridge.isDaemonSessionActive() else {
            return .error(503, reason: "Service Unavailable", message: "xctest_session_inactive")
        }
        let startedAt = CFAbsoluteTimeGetCurrent()
        let context = resolveActiveDisplayContext(forceOrientationRefresh: false)

        let sb = springboard
        sb.activate()
        cachedOrientation = nil

        let elapsedMs = Int(((CFAbsoluteTimeGetCurrent() - startedAt) * 1000.0).rounded())
        let sbState = sb.state.rawValue
        NSLog("[KairosRunner] /home via springboard.activate() elapsed=%dms displayID=%llu sbState=%lu",
              elapsedMs, context.displayID, sbState)
        return .json(object: [
            "ok": true,
            "method": "springboard_activate",
            "elapsedMs": elapsedMs,
            "displayID": context.displayID,
            "springboardState": sbState
        ])
    }

    @MainActor
    private func handleTap(_ body: Data) -> Response {
        guard let json = decodeJSON(body),
              let nx = (json["nx"] as? NSNumber)?.doubleValue,
              let ny = (json["ny"] as? NSNumber)?.doubleValue else {
            return .error(400, message: "missing_nx_ny")
        }
        let startedAt = CFAbsoluteTimeGetCurrent()
        let geometry = resolveActiveDisplayGeometry()
        let point = pointInActiveDisplay(nx: nx, ny: ny, geometry: geometry)

        if let err = KairosXCTestBridge.synthesizeTap(
            at: point,
            displayID: geometry.displayID,
            interfaceOrientation: geometry.interfaceOrientation,
            holdDuration: 0.05,
            timeout: 5.0
        ) {
            if err.hasPrefix("missing_") {
                fallbackCoordinate(for: point).tap()
            } else {
                NSLog("[KairosRunner] /tap failed: %@", err)
                return .error(500, reason: "Internal Server Error", message: err)
            }
        }
        let elapsedMs = Int(((CFAbsoluteTimeGetCurrent() - startedAt) * 1000.0).rounded())
        return .json(object: [
            "ok": true,
            "method": "synthesized_event",
            "elapsedMs": elapsedMs,
            "displayID": geometry.displayID
        ])
    }

    @MainActor
    private func handleDoubleTap(_ body: Data) -> Response {
        guard let json = decodeJSON(body),
              let nx = (json["nx"] as? NSNumber)?.doubleValue,
              let ny = (json["ny"] as? NSNumber)?.doubleValue else {
            return .error(400, message: "missing_nx_ny")
        }
        let startedAt = CFAbsoluteTimeGetCurrent()
        let geometry = resolveActiveDisplayGeometry()
        let point = pointInActiveDisplay(nx: nx, ny: ny, geometry: geometry)

        if let err = KairosXCTestBridge.synthesizeDoubleTap(
            at: point,
            displayID: geometry.displayID,
            interfaceOrientation: geometry.interfaceOrientation,
            timeout: 5.0
        ) {
            if err.hasPrefix("missing_") {
                fallbackCoordinate(for: point).doubleTap()
            } else {
                NSLog("[KairosRunner] /doubleTap failed: %@", err)
                return .error(500, reason: "Internal Server Error", message: err)
            }
        }
        let elapsedMs = Int(((CFAbsoluteTimeGetCurrent() - startedAt) * 1000.0).rounded())
        return .json(object: [
            "ok": true,
            "method": "synthesized_event",
            "elapsedMs": elapsedMs,
            "displayID": geometry.displayID
        ])
    }

    @MainActor
    private func handleLongPress(_ body: Data) -> Response {
        guard let json = decodeJSON(body),
              let nx = (json["nx"] as? NSNumber)?.doubleValue,
              let ny = (json["ny"] as? NSNumber)?.doubleValue else {
            return .error(400, message: "missing_nx_ny")
        }
        let rawDuration = (json["duration"] as? NSNumber)?.doubleValue ?? 0.8
        let duration = min(5.0, max(0.15, rawDuration))
        let startedAt = CFAbsoluteTimeGetCurrent()
        let geometry = resolveActiveDisplayGeometry()
        let point = pointInActiveDisplay(nx: nx, ny: ny, geometry: geometry)

        if let err = KairosXCTestBridge.synthesizeTap(
            at: point,
            displayID: geometry.displayID,
            interfaceOrientation: geometry.interfaceOrientation,
            holdDuration: duration,
            timeout: max(6.0, duration + 3.0)
        ) {
            if err.hasPrefix("missing_") {
                fallbackCoordinate(for: point).press(forDuration: duration)
            } else {
                NSLog("[KairosRunner] /longPress failed: %@", err)
                return .error(500, reason: "Internal Server Error", message: err)
            }
        }
        let elapsedMs = Int(((CFAbsoluteTimeGetCurrent() - startedAt) * 1000.0).rounded())
        return .json(object: [
            "ok": true,
            "method": "synthesized_event",
            "elapsedMs": elapsedMs,
            "displayID": geometry.displayID
        ])
    }

    @MainActor
    private func handleDrag(_ body: Data) -> Response {
        guard let json = decodeJSON(body),
              let fromX = (json["fromX"] as? NSNumber)?.doubleValue,
              let fromY = (json["fromY"] as? NSNumber)?.doubleValue,
              let toX = (json["toX"] as? NSNumber)?.doubleValue,
              let toY = (json["toY"] as? NSNumber)?.doubleValue else {
            return .error(400, message: "missing_drag_coordinates")
        }
        let rawDuration = (json["duration"] as? NSNumber)?.doubleValue ?? 0.35
        let duration = min(3.0, max(0.05, rawDuration))
        let startedAt = CFAbsoluteTimeGetCurrent()
        let geometry = resolveActiveDisplayGeometry()
        let start = pointInActiveDisplay(nx: fromX, ny: fromY, geometry: geometry)
        let end = pointInActiveDisplay(nx: toX, ny: toY, geometry: geometry)

        if let err = KairosXCTestBridge.synthesizeDrag(
            from: start,
            to: end,
            displayID: geometry.displayID,
            interfaceOrientation: geometry.interfaceOrientation,
            holdDuration: 0.03,
            dragDuration: duration,
            timeout: max(6.0, duration + 3.0)
        ) {
            if err.hasPrefix("missing_") {
                let startCoord = fallbackCoordinate(for: start)
                let endCoord = fallbackCoordinate(for: end)
                let distPoints = hypot(end.x - start.x, end.y - start.y)
                let pointsPerSecond = max(120.0, min(3500.0, Double(distPoints) / duration))
                startCoord.press(
                    forDuration: 0.03,
                    thenDragTo: endCoord,
                    withVelocity: XCUIGestureVelocity(rawValue: CGFloat(pointsPerSecond)),
                    thenHoldForDuration: 0.0
                )
            } else {
                NSLog("[KairosRunner] /drag failed: %@", err)
                return .error(500, reason: "Internal Server Error", message: err)
            }
        }
        let elapsedMs = Int(((CFAbsoluteTimeGetCurrent() - startedAt) * 1000.0).rounded())
        return .json(object: [
            "ok": true,
            "method": "synthesized_event",
            "elapsedMs": elapsedMs,
            "displayID": geometry.displayID
        ])
    }

    /// Returns true if `text` contains any non-ASCII character (Chinese, CJK punctuation, Emoji, etc.).
    static func containsNonASCII(_ text: String) -> Bool {
        text.unicodeScalars.contains { scalar in
            scalar.value < 0x20 || scalar.value > 0x7E
        }
    }

    /// Dynamic timeout so long Chinese or English paragraphs never hit a fixed 8s ceiling.
    static func typingTimeout(for text: String) -> TimeInterval {
        min(30.0, max(8.0, Double(text.count) * 0.08 + 4.0))
    }

    @MainActor
    private func handleType(_ body: Data) -> Response {
        guard let json = decodeJSON(body),
              let text = json["text"] as? String else {
            return .error(400, message: "missing_text")
        }
        guard !text.isEmpty else {
            return .json(object: ["ok": true])
        }
        let startedAt = CFAbsoluteTimeGetCurrent()
        let context = resolveActiveDisplayContext(forceOrientationRefresh: false)
        let timeout = Self.typingTimeout(for: text)
        let isUnicode = Self.containsNonASCII(text)

        // Verified on iOS 27.4 physical iPhone Duo: both `XCPointerEventPath.typeText:`
        // (via `XCTRunnerDaemonSession.synthesizeEvent:`) and `_XCT_sendString:` natively inject
        // full UTF-8 (Chinese characters, full-width punctuation, Emoji, and ASCII) from a
        // background Runner with zero paste-permission alerts and zero clipboard side effects,
        // whereas background `UIPasteboard.general` writes are blocked by `pasteboardd` (PBErrorDomain 10/11).
        if KairosXCTestBridge.synthesizeText(
            text,
            displayID: context.displayID,
            interfaceOrientation: context.interfaceOrientation,
            typingSpeed: 60,
            timeout: timeout
        ) == nil {
            let elapsedMs = Int(((CFAbsoluteTimeGetCurrent() - startedAt) * 1000.0).rounded())
            NSLog("[KairosRunner] /type ok method=synthesized_text len=%lu unicode=%d elapsed=%dms displayID=%llu",
                  text.count, isUnicode ? 1 : 0, elapsedMs, context.displayID)
            return .json(object: [
                "ok": true,
                "method": "synthesized_text",
                "elapsedMs": elapsedMs,
                "displayID": context.displayID
            ])
        }

        if KairosXCTestBridge.sendString(viaDaemonProxy: text, frequency: 60, timeout: timeout) == nil {
            let elapsedMs = Int(((CFAbsoluteTimeGetCurrent() - startedAt) * 1000.0).rounded())
            NSLog("[KairosRunner] /type ok method=daemon_proxy len=%lu unicode=%d elapsed=%dms displayID=%llu",
                  text.count, isUnicode ? 1 : 0, elapsedMs, context.displayID)
            return .json(object: [
                "ok": true,
                "method": "daemon_proxy",
                "elapsedMs": elapsedMs,
                "displayID": context.displayID
            ])
        }

        if typeIntoSpringboardFocusedElement(text) {
            let elapsedMs = Int(((CFAbsoluteTimeGetCurrent() - startedAt) * 1000.0).rounded())
            return .json(object: [
                "ok": true,
                "method": "springboard_type",
                "elapsedMs": elapsedMs,
                "displayID": context.displayID
            ])
        }

        if let pasteResult = pasteUnicodeText(
            text,
            displayID: context.displayID,
            interfaceOrientation: context.interfaceOrientation
        ) {
            let elapsedMs = Int(((CFAbsoluteTimeGetCurrent() - startedAt) * 1000.0).rounded())
            return .json(object: [
                "ok": true,
                "method": pasteResult.method,
                "elapsedMs": elapsedMs,
                "displayID": context.displayID,
                "pasteAlertDismissed": pasteResult.pasteAlertDismissed
            ])
        }

        return .error(500, reason: "Internal Server Error", message: "text_injection_failed")
    }

    @MainActor
    private func pasteUnicodeText(
        _ text: String,
        displayID: UInt64,
        interfaceOrientation: Int
    ) -> (method: String, pasteAlertDismissed: Bool)? {
        pasteboardRestoreWorkItem?.cancel()
        pasteboardRestoreWorkItem = nil

        let pasteboard = UIPasteboard.general
        let beforeChangeCount = pasteboard.changeCount
        if savedPasteboardItems == nil,
           let lastCount = lastWrittenPasteboardChangeCount,
           beforeChangeCount == lastCount {
            // Current pasteboard content is already from KairosRunner.
        } else if savedPasteboardItems == nil,
                  pasteboard.hasStrings || pasteboard.hasURLs || pasteboard.hasImages {
            savedPasteboardItems = pasteboard.items
        }

        pasteboard.string = text
        let writtenChangeCount = pasteboard.changeCount
        // On iOS 16–27, `pasteboardd` blocks background processes from mutating UIPasteboard.general
        // (PBErrorDomain 10/11), leaving `changeCount` unchanged. Fail closed instead of falsely succeeding.
        guard writtenChangeCount != beforeChangeCount else {
            NSLog("[KairosRunner] pasteboard write rejected (background PBErrorDomain); aborting Cmd+V fallback")
            savedPasteboardItems = nil
            return nil
        }
        lastWrittenPasteboardChangeCount = writtenChangeCount

        RunLoop.current.run(mode: .default, before: Date(timeIntervalSinceNow: 0.03))

        if let err = KairosXCTestBridge.synthesizePaste(
            withDisplayID: displayID,
            interfaceOrientation: interfaceOrientation,
            timeout: 5.0
        ) {
            NSLog("[KairosRunner] synthesizePaste Cmd+V failed: %@", err)
            schedulePasteboardRestore(expectedChangeCount: writtenChangeCount, delay: 0.1)
            return nil
        }

        RunLoop.current.run(mode: .default, before: Date(timeIntervalSinceNow: 0.12))
        let dismissed = dismissPastePermissionAlertIfPresent()
        if dismissed {
            RunLoop.current.run(mode: .default, before: Date(timeIntervalSinceNow: 0.08))
        }

        schedulePasteboardRestore(expectedChangeCount: writtenChangeCount, delay: 0.45)
        return ("pasteboard_cmd_v", dismissed)
    }

    @MainActor
    private func schedulePasteboardRestore(expectedChangeCount: Int, delay: TimeInterval) {
        let work = DispatchWorkItem { [weak self] in
            MainActor.assumeIsolated {
                guard let self else { return }
                let pasteboard = UIPasteboard.general
                defer {
                    self.savedPasteboardItems = nil
                    self.lastWrittenPasteboardChangeCount = nil
                    self.pasteboardRestoreWorkItem = nil
                }
                guard pasteboard.changeCount == expectedChangeCount else { return }
                if let backup = self.savedPasteboardItems {
                    pasteboard.items = backup
                } else {
                    pasteboard.items = []
                }
            }
        }
        pasteboardRestoreWorkItem = work
        DispatchQueue.main.asyncAfter(deadline: .now() + delay, execute: work)
    }

    /// Dismisses ONLY the iOS cross-app paste permission alert ("允许粘贴" / "Allow Paste")
    /// if SpringBoard currently presents one immediately after `Cmd+V`. Never touches any
    /// other system alert (Camera, Microphone, Location, Notifications, etc.).
    @MainActor
    private func dismissPastePermissionAlertIfPresent() -> Bool {
        let sb = springboard
        let alerts = sb.alerts
        guard alerts.count > 0 else { return false }
        let alert = alerts.firstMatch
        guard alert.exists else { return false }
        let allowTitles = ["允许粘贴", "Allow Paste"]
        for title in allowTitles {
            let button = alert.buttons[title]
            if button.exists && button.isHittable {
                NSLog("[KairosRunner] Accepting iOS paste confirmation alert (%@)", title)
                button.tap()
                return true
            }
        }
        return false
    }

    @MainActor
    private func handleKey(_ body: Data) -> Response {
        guard let json = decodeJSON(body),
              let rawKey = (json["key"] as? String)?.lowercased() else {
            return .error(400, message: "missing_key")
        }
        let mapped: String
        switch rawKey {
        case "return", "enter":
            mapped = XCUIKeyboardKey.return.rawValue
        case "backspace", "delete":
            mapped = XCUIKeyboardKey.delete.rawValue
        case "escape", "esc":
            mapped = XCUIKeyboardKey.escape.rawValue
        case "tab":
            mapped = XCUIKeyboardKey.tab.rawValue
        case "space":
            mapped = XCUIKeyboardKey.space.rawValue
        case "up":
            mapped = XCUIKeyboardKey.upArrow.rawValue
        case "down":
            mapped = XCUIKeyboardKey.downArrow.rawValue
        case "left":
            mapped = XCUIKeyboardKey.leftArrow.rawValue
        case "right":
            mapped = XCUIKeyboardKey.rightArrow.rawValue
        default:
            return .error(400, message: "unsupported_key: \(rawKey)")
        }

        let startedAt = CFAbsoluteTimeGetCurrent()
        let context = resolveActiveDisplayContext(forceOrientationRefresh: false)

        if KairosXCTestBridge.synthesizeText(
            mapped,
            displayID: context.displayID,
            interfaceOrientation: context.interfaceOrientation,
            typingSpeed: 60,
            timeout: 5.0
        ) == nil {
            let elapsedMs = Int(((CFAbsoluteTimeGetCurrent() - startedAt) * 1000.0).rounded())
            return .json(object: [
                "ok": true,
                "method": "synthesized_text",
                "elapsedMs": elapsedMs,
                "displayID": context.displayID
            ])
        }
        if KairosXCTestBridge.sendString(viaDaemonProxy: mapped, frequency: 60, timeout: 5.0) == nil {
            let elapsedMs = Int(((CFAbsoluteTimeGetCurrent() - startedAt) * 1000.0).rounded())
            return .json(object: [
                "ok": true,
                "method": "daemon_proxy",
                "elapsedMs": elapsedMs,
                "displayID": context.displayID
            ])
        }
        if typeIntoSpringboardFocusedElement(mapped) {
            let elapsedMs = Int(((CFAbsoluteTimeGetCurrent() - startedAt) * 1000.0).rounded())
            return .json(object: [
                "ok": true,
                "method": "springboard_type",
                "elapsedMs": elapsedMs,
                "displayID": context.displayID
            ])
        }
        return .error(500, reason: "Internal Server Error", message: "key_injection_unavailable")
    }

    @MainActor
    private func typeIntoSpringboardFocusedElement(_ text: String) -> Bool {
        let sb = springboard
        let searchField = sb.searchFields.firstMatch
        if searchField.exists && searchField.isHittable {
            searchField.typeText(text)
            return true
        }
        let textField = sb.textFields.firstMatch
        if textField.exists && textField.isHittable {
            textField.typeText(text)
            return true
        }
        let textView = sb.textViews.firstMatch
        if textView.exists && textView.isHittable {
            textView.typeText(text)
            return true
        }
        return false
    }
}
