import Foundation

/// Health response returned by `GET http://127.0.0.1:8789/health` from `KairosRunner-Runner.app`.
public struct XCTestRunnerHealth: Codable, Equatable, Sendable {
    public let ok: Bool
    public let width: Double
    public let height: Double
    public let orientation: Int

    public init(ok: Bool, width: Double, height: Double, orientation: Int) {
        self.ok = ok
        self.width = width
        self.height = height
        self.orientation = orientation
    }
}

/// Lifecycle state of the on-device `KairosRunner` (`dvt/xctest` UI Testing Runner).
public enum XCTestRunnerState: Equatable, Sendable {
    case idle
    case launching
    case ready(width: Double, height: Double, orientation: Int)
    case notInstalled
    case failed(String)

    public var isReady: Bool {
        if case .ready = self { return true }
        return false
    }

    public var summary: String {
        switch self {
        case .idle:
            return "XCTest Runner 待命"
        case .launching:
            return "XCTest Runner 正在拉起…"
        case .ready:
            return "XCTest Runner 就绪"
        case .notInstalled:
            return "未安装 Runner（需安装 KairosRunner）"
        case .failed(let reason):
            return reason.isEmpty ? "XCTest Runner 异常" : "XCTest Runner 异常：\(reason)"
        }
    }
}

public enum XCTestRunnerError: Error, LocalizedError, Equatable, Sendable {
    case invalidResponse
    case httpStatus(Int, String)
    case serverReportedFailure(String)
    case notInstalled
    case launchFailed(Int32)
    case launchFailure(String)
    case launchTimedOut

    public var errorDescription: String? {
        switch self {
        case .invalidResponse:
            return "KairosRunner 返回了无效的 HTTP 响应"
        case .httpStatus(let code, let body):
            return "KairosRunner HTTP \(code): \(body)"
        case .serverReportedFailure(let message):
            return "KairosRunner 执行失败：\(message)"
        case .notInstalled:
            return "未检测到 KairosRunner，请先将 KairosRunner 安装到此 iPhone"
        case .launchFailed(let rc):
            return "无法通过 DeviceHub 拉起 KairosRunner (rc=\(rc))"
        case .launchFailure(let reason):
            return "KairosRunner 拉起失败：\(reason)"
        case .launchTimedOut:
            return "等待 KairosRunner 就绪超时，请确认 KairosRunner 已安装并受信任"
        }
    }
}

/// Low-latency ephemeral HTTP client communicating with `KairosRunner-Runner.app` on `127.0.0.1:8789`.
public final class XCTestRunnerClient: Sendable {
    public typealias Transport = @Sendable (URLRequest) async throws -> (Data, URLResponse)

    public static let defaultPort: UInt16 = 8789
    public static let defaultBaseURL = URL(string: "http://127.0.0.1:\(defaultPort)")!

    public let baseURL: URL
    private let transport: Transport

    public init(
        baseURL: URL = XCTestRunnerClient.defaultBaseURL,
        transport: Transport? = nil
    ) {
        self.baseURL = baseURL
        if let transport {
            self.transport = transport
        } else {
            let config = URLSessionConfiguration.ephemeral
            config.timeoutIntervalForRequest = 8.0
            config.timeoutIntervalForResource = 12.0
            config.waitsForConnectivity = false
            config.requestCachePolicy = .reloadIgnoringLocalCacheData
            config.httpShouldSetCookies = false
            // Never route loopback 127.0.0.1 requests through Shadowrocket or system HTTP/SOCKS proxies.
            config.connectionProxyDictionary = [:]
            let session = URLSession(configuration: config)
            self.transport = { request in
                try await session.data(for: request)
            }
        }
    }

    // MARK: - Endpoints

    public func health(timeout: TimeInterval = 1.5) async throws -> XCTestRunnerHealth {
        let data = try await send(method: "GET", path: "/health", body: nil, timeout: timeout)
        let decoded = try JSONDecoder().decode(XCTestRunnerHealth.self, from: data)
        guard decoded.ok else {
            throw XCTestRunnerError.serverReportedFailure("health_not_ok")
        }
        return decoded
    }

    public func tap(nx: Double, ny: Double) async throws {
        try await postAction(path: "/tap", payload: [
            "nx": Self.clampNormalized(nx),
            "ny": Self.clampNormalized(ny)
        ])
    }

    public func doubleTap(nx: Double, ny: Double) async throws {
        try await postAction(path: "/doubleTap", payload: [
            "nx": Self.clampNormalized(nx),
            "ny": Self.clampNormalized(ny)
        ])
    }

    public func longPress(nx: Double, ny: Double, duration: Double = 0.8) async throws {
        try await postAction(path: "/longPress", payload: [
            "nx": Self.clampNormalized(nx),
            "ny": Self.clampNormalized(ny),
            "duration": min(5.0, max(0.15, duration))
        ])
    }

    public func drag(
        fromX: Double,
        fromY: Double,
        toX: Double,
        toY: Double,
        duration: Double = 0.35
    ) async throws {
        try await postAction(path: "/drag", payload: [
            "fromX": Self.clampNormalized(fromX),
            "fromY": Self.clampNormalized(fromY),
            "toX": Self.clampNormalized(toX),
            "toY": Self.clampNormalized(toY),
            "duration": min(3.0, max(0.05, duration))
        ])
    }

    /// Native Unicode / Chinese text input via `POST /type`.
    public func type(text: String) async throws {
        guard !text.isEmpty else { return }
        try await postAction(path: "/type", payload: ["text": text])
    }

    /// Special key injection (`return|backspace|delete|escape|tab|space|up|down|left|right`).
    public func key(_ key: String) async throws {
        try await postAction(path: "/key", payload: ["key": key])
    }

    public func home() async throws {
        try await postAction(path: "/home", payload: [:])
    }

    public func shutdown() async throws {
        try await postAction(path: "/shutdown", payload: [:])
    }

    // MARK: - Helpers

    public static func clampNormalized(_ value: Double) -> Double {
        guard value.isFinite else { return 0.5 }
        return min(1.0, max(0.0, value))
    }

    private struct ActionReply: Decodable {
        let ok: Bool
        let error: String?
    }

    private func postAction(path: String, payload: [String: Any]) async throws {
        let body = try JSONSerialization.data(withJSONObject: payload, options: [])
        let data = try await send(method: "POST", path: path, body: body, timeout: 8.0)
        if !data.isEmpty, let reply = try? JSONDecoder().decode(ActionReply.self, from: data) {
            if !reply.ok {
                throw XCTestRunnerError.serverReportedFailure(reply.error ?? "unknown_error")
            }
        }
    }

    private func send(
        method: String,
        path: String,
        body: Data?,
        timeout: TimeInterval
    ) async throws -> Data {
        guard let url = URL(string: path, relativeTo: baseURL) else {
            throw XCTestRunnerError.invalidResponse
        }
        var request = URLRequest(url: url, cachePolicy: .reloadIgnoringLocalCacheData, timeoutInterval: timeout)
        request.httpMethod = method
        request.setValue("application/json", forHTTPHeaderField: "Accept")
        if let body {
            request.httpBody = body
            request.setValue("application/json; charset=utf-8", forHTTPHeaderField: "Content-Type")
        }
        let (data, response) = try await transport(request)
        guard let http = response as? HTTPURLResponse else {
            throw XCTestRunnerError.invalidResponse
        }
        guard (200..<300).contains(http.statusCode) else {
            let text = String(data: data, encoding: .utf8) ?? ""
            throw XCTestRunnerError.httpStatus(http.statusCode, text)
        }
        return data
    }
}

/// Probes `GET /health` first; if the runner is not alive yet, triggers `launch()` and polls until ready.
public enum XCTestRunnerBootstrapper {
    public static func ensureReady(
        client: XCTestRunnerClient,
        launch: @Sendable () -> Int32,
        isNotInstalled: @Sendable () -> Bool = { false },
        failureReason: @Sendable () -> String? = { nil },
        currentStage: @Sendable () -> String? = { nil },
        pollInterval: Duration = .milliseconds(300),
        maxAttempts: Int = 50,
        sleep: @Sendable (Duration) async throws -> Void = { try await Task.sleep(for: $0) },
        onState: @Sendable (XCTestRunnerState) -> Void = { _ in }
    ) async throws -> XCTestRunnerHealth {
        if let health = try? await client.health(timeout: 1.0) {
            onState(.ready(width: health.width, height: health.height, orientation: health.orientation))
            return health
        }

        onState(.launching)
        let rc = launch()
        guard rc == 0 else {
            let err = XCTestRunnerError.launchFailed(rc)
            onState(.failed(err.localizedDescription))
            throw err
        }

        for _ in 0..<max(1, maxAttempts) {
            try Task.checkCancellation()
            if isNotInstalled() {
                onState(.notInstalled)
                throw XCTestRunnerError.notInstalled
            }
            if let reason = failureReason(), !reason.isEmpty {
                onState(.failed(reason))
                throw XCTestRunnerError.launchFailure(reason)
            }
            if let health = try? await client.health(timeout: 1.0) {
                onState(.ready(width: health.width, height: health.height, orientation: health.orientation))
                return health
            }
            try await sleep(pollInterval)
        }

        if isNotInstalled() {
            onState(.notInstalled)
            throw XCTestRunnerError.notInstalled
        }
        if let reason = failureReason(), !reason.isEmpty {
            onState(.failed(reason))
            throw XCTestRunnerError.launchFailure(reason)
        }
        let stuckStage = currentStage()?.trimmingCharacters(in: .whitespacesAndNewlines) ?? ""
        let timeoutSummary = stuckStage.isEmpty ? "启动超时" : "启动超时（卡在 stage=\(stuckStage)）"
        onState(.failed(timeoutSummary))
        throw XCTestRunnerError.launchTimedOut
    }
}
