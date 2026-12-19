import Foundation
import Network
import ObjectiveC
import os
import UIKit
import XCTest

/// Lightweight native HTTP/1.1 JSON server powered by `Network.framework` (`NWListener`).
/// Runs inside `KairosRunner-Runner.app` on `127.0.0.1:8789` (or `KAIROS_RUNNER_PORT`) and
/// executes touch, gesture, Unicode/Chinese text, key, and Home actions via XCTest / testmanagerd.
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

    private let port: UInt16
    private let queue = DispatchQueue(label: "io.haipro.kairos.runner.http", qos: .userInteractive)
    private var listener: NWListener?
    private let onShutdown: @Sendable () -> Void

    init(port: UInt16 = 8789, onShutdown: @escaping @Sendable () -> Void) {
        self.port = port
        self.onShutdown = onShutdown
    }

    func start() throws {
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
                Task { @MainActor in
                    let response = await self.dispatch(request)
                    self.send(response, on: connection)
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

    // MARK: - MainActor Action Dispatch

    @MainActor
    private func dispatch(_ request: Request) async -> Response {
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
            return await handleType(request.body)
        case ("POST", "/key"):
            return await handleKey(request.body)
        case ("POST", "/home"):
            XCUIDevice.shared.press(.home)
            return .json(object: ["ok": true])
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
    private func clampedNormalized(_ value: Double) -> CGFloat {
        CGFloat(min(1.0, max(0.0, value)))
    }

    @MainActor
    private var rootElement: XCUIApplication {
        XCUIApplication(bundleIdentifier: "com.apple.springboard")
    }

    @MainActor
    private func coordinate(nx: Double, ny: Double) -> XCUICoordinate {
        rootElement.coordinate(withNormalizedOffset: CGVector(dx: clampedNormalized(nx), dy: clampedNormalized(ny)))
    }

    @MainActor
    private func handleHealth() -> Response {
        let springboardFrame = rootElement.frame
        let width: Double
        let height: Double
        if springboardFrame.width > 0 && springboardFrame.height > 0 {
            width = Double(springboardFrame.width)
            height = Double(springboardFrame.height)
        } else {
            let size = XCUIScreen.main.screenshot().image.size
            width = Double(size.width)
            height = Double(size.height)
        }
        let orientation = XCUIDevice.shared.orientation.rawValue
        return .json(object: [
            "ok": true,
            "width": width,
            "height": height,
            "orientation": orientation
        ])
    }

    @MainActor
    private func handleTap(_ body: Data) -> Response {
        guard let json = decodeJSON(body),
              let nx = (json["nx"] as? NSNumber)?.doubleValue,
              let ny = (json["ny"] as? NSNumber)?.doubleValue else {
            return .error(400, message: "missing_nx_ny")
        }
        coordinate(nx: nx, ny: ny).tap()
        return .json(object: ["ok": true])
    }

    @MainActor
    private func handleDoubleTap(_ body: Data) -> Response {
        guard let json = decodeJSON(body),
              let nx = (json["nx"] as? NSNumber)?.doubleValue,
              let ny = (json["ny"] as? NSNumber)?.doubleValue else {
            return .error(400, message: "missing_nx_ny")
        }
        coordinate(nx: nx, ny: ny).doubleTap()
        return .json(object: ["ok": true])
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
        coordinate(nx: nx, ny: ny).press(forDuration: duration)
        return .json(object: ["ok": true])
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
        let start = coordinate(nx: fromX, ny: fromY)
        let end = coordinate(nx: toX, ny: toY)

        let frame = rootElement.frame
        let screenW = frame.width > 0 ? frame.width : 400
        let screenH = frame.height > 0 ? frame.height : 850
        let distPoints = hypot((CGFloat(toX - fromX)) * screenW, (CGFloat(toY - fromY)) * screenH)
        let pointsPerSecond = max(120.0, min(3500.0, Double(distPoints) / duration))
        start.press(
            forDuration: 0.03,
            thenDragTo: end,
            withVelocity: XCUIGestureVelocity(rawValue: CGFloat(pointsPerSecond)),
            thenHoldForDuration: 0.0
        )
        return .json(object: ["ok": true])
    }

    @MainActor
    private func handleType(_ body: Data) async -> Response {
        guard let json = decodeJSON(body),
              let text = json["text"] as? String else {
            return .error(400, message: "missing_text")
        }
        guard !text.isEmpty else {
            return .json(object: ["ok": true])
        }
        if await sendStringViaDaemonProxy(text) {
            return .json(object: ["ok": true, "method": "daemon_proxy"])
        }
        if typeIntoSpringboardFocusedElement(text) {
            return .json(object: ["ok": true, "method": "springboard_type"])
        }
        UIPasteboard.general.string = text
        return .json(object: ["ok": true, "method": "pasteboard_fallback"])
    }

    @MainActor
    private func handleKey(_ body: Data) async -> Response {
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

        if await sendStringViaDaemonProxy(mapped) {
            return .json(object: ["ok": true, "method": "daemon_proxy"])
        }
        if typeIntoSpringboardFocusedElement(mapped) {
            return .json(object: ["ok": true, "method": "springboard_type"])
        }
        return .error(500, reason: "Internal Server Error", message: "key_injection_unavailable")
    }

    // MARK: - Native Unicode / Chinese Typing via XCTRunnerDaemonSession

    @MainActor
    private func sendStringViaDaemonProxy(_ text: String, frequency: UInt = 60) async -> Bool {
        guard let sessionClass = NSClassFromString("XCTRunnerDaemonSession") as? NSObject.Type else {
            return false
        }
        let sharedSel = NSSelectorFromString("sharedSession")
        guard sessionClass.responds(to: sharedSel),
              let sessionObj = sessionClass.perform(sharedSel)?.takeUnretainedValue() as? NSObject else {
            return false
        }
        let proxySel = NSSelectorFromString("daemonProxy")
        guard sessionObj.responds(to: proxySel),
              let proxyObj = sessionObj.perform(proxySel)?.takeUnretainedValue() as? NSObject else {
            return false
        }
        let sendSel = NSSelectorFromString("_XCT_sendString:maximumFrequency:completion:")
        guard proxyObj.responds(to: sendSel) else {
            return false
        }

        typealias SendStringIMP = @convention(c) (
            AnyObject,
            Selector,
            NSString,
            UInt,
            @convention(block) (NSError?) -> Void
        ) -> Void

        guard let method = class_getInstanceMethod(type(of: proxyObj), sendSel) else {
            return false
        }
        let imp = method_getImplementation(method)
        let fn = unsafeBitCast(imp, to: SendStringIMP.self)

        return await withCheckedContinuation { continuation in
            let resumed = OSAllocatedUnfairLock(initialState: false)
            fn(proxyObj, sendSel, text as NSString, frequency) { error in
                let shouldResume = resumed.withLock { already -> Bool in
                    if already { return false }
                    already = true
                    return true
                }
                guard shouldResume else { return }
                if let error {
                    NSLog("[KairosRunner] _XCT_sendString error: %@", error.localizedDescription)
                    continuation.resume(returning: false)
                } else {
                    continuation.resume(returning: true)
                }
            }
        }
    }

    @MainActor
    private func typeIntoSpringboardFocusedElement(_ text: String) -> Bool {
        let springboard = XCUIApplication(bundleIdentifier: "com.apple.springboard")
        let searchField = springboard.searchFields.firstMatch
        if searchField.exists && searchField.isHittable {
            searchField.typeText(text)
            return true
        }
        let textField = springboard.textFields.firstMatch
        if textField.exists && textField.isHittable {
            textField.typeText(text)
            return true
        }
        let textView = springboard.textViews.firstMatch
        if textView.exists && textView.isHittable {
            textView.typeText(text)
            return true
        }
        return false
    }
}
