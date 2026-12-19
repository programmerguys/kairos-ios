import Foundation
import Testing
@testable import KairosDriver

@Suite("XCTestRunnerClient & Bootstrapper")
struct XCTestRunnerClientTests {
    private actor Recorder {
        struct Captured: Sendable {
            let method: String
            let path: String
            let body: Data?
            func json() -> [String: Any]? {
                body.flatMap { try? JSONSerialization.jsonObject(with: $0) as? [String: Any] }
            }
        }
        var requests: [Captured] = []
        func record(_ req: URLRequest) {
            requests.append(Captured(
                method: req.httpMethod ?? "",
                path: req.url?.path ?? "",
                body: req.httpBody
            ))
        }
        func all() -> [Captured] { requests }
    }

    private func makeResponse(url: URL, status: Int = 200) -> HTTPURLResponse {
        HTTPURLResponse(url: url, statusCode: status, httpVersion: "HTTP/1.1", headerFields: ["Content-Type": "application/json"])!
    }

    @Test("health decodes xctestActive, displayID, pid, width, height, and orientation")
    func healthDecodes() async throws {
        let client = XCTestRunnerClient { req in
            let body = Data(#"{"ok":true,"xctestActive":true,"pid":7790,"displayID":2,"interfaceOrientation":4,"width":950.67,"height":668.67,"orientation":3}"#.utf8)
            return (body, makeResponse(url: req.url!))
        }
        let health = try await client.health()
        #expect(health == XCTestRunnerHealth(
            ok: true,
            xctestActive: true,
            width: 950.67,
            height: 668.67,
            orientation: 3,
            pid: 7790,
            displayID: 2,
            interfaceOrientation: 4
        ))
    }

    @Test("health rejects zombie runner when xctestActive is false or missing")
    func healthRejectsInactiveSession() async {
        let clientFalse = XCTestRunnerClient { req in
            let body = Data(#"{"ok":true,"xctestActive":false,"width":430,"height":932,"orientation":1}"#.utf8)
            return (body, makeResponse(url: req.url!))
        }
        let clientMissing = XCTestRunnerClient { req in
            let body = Data(#"{"ok":true,"width":430,"height":932,"orientation":1}"#.utf8)
            return (body, makeResponse(url: req.url!))
        }

        for client in [clientFalse, clientMissing] {
            do {
                _ = try await client.health()
                Issue.record("Expected xctest_session_inactive failure")
            } catch let err as XCTestRunnerError {
                #expect(err == .serverReportedFailure("xctest_session_inactive"))
            } catch {
                Issue.record("Unexpected error: \(error)")
            }
        }
    }

    @Test("tap, doubleTap, longPress, and drag clamp normalized coordinates")
    func normalizedCoordinateClamping() async throws {
        let recorder = Recorder()
        let client = XCTestRunnerClient { req in
            await recorder.record(req)
            return (Data(#"{"ok":true,"method":"synthesized_event","elapsedMs":42,"displayID":2}"#.utf8), makeResponse(url: req.url!))
        }

        try await client.tap(nx: -0.25, ny: 1.4)
        try await client.doubleTap(nx: 0.5, ny: 0.75)
        try await client.longPress(nx: Double.nan, ny: 0.2, duration: 0.9)
        try await client.drag(fromX: 0.1, fromY: 0.9, toX: 0.1, toY: 0.2, duration: 0.4)

        let captured = await recorder.all()
        #expect(captured.count == 4)

        #expect(captured[0].path == "/tap")
        #expect((captured[0].json()?["nx"] as? Double) == 0.0)
        #expect((captured[0].json()?["ny"] as? Double) == 1.0)

        #expect(captured[1].path == "/doubleTap")
        #expect((captured[1].json()?["nx"] as? Double) == 0.5)
        #expect((captured[1].json()?["ny"] as? Double) == 0.75)

        #expect(captured[2].path == "/longPress")
        #expect((captured[2].json()?["nx"] as? Double) == 0.5)
        #expect((captured[2].json()?["duration"] as? Double) == 0.9)

        #expect(captured[3].path == "/drag")
        #expect((captured[3].json()?["fromX"] as? Double) == 0.1)
        #expect((captured[3].json()?["toY"] as? Double) == 0.2)
    }

    @Test("type, key, and home send payloads and return structured action receipts")
    func chineseUnicodeTypeAndHome() async throws {
        let recorder = Recorder()
        let client = XCTestRunnerClient { req in
            await recorder.record(req)
            if req.url?.path == "/home" {
                return (Data(#"{"ok":true,"method":"springboard_activate","elapsedMs":315,"displayID":2,"springboardState":4}"#.utf8), makeResponse(url: req.url!))
            }
            return (Data(#"{"ok":true,"method":"synthesized_text","elapsedMs":85}"#.utf8), makeResponse(url: req.url!))
        }

        let sample = "你好，人马！打开微信给刘海发消息 🎉"
        let typeReply = try await client.type(text: sample)
        try await client.key("return")
        let homeReply = try await client.home()

        #expect(typeReply.method == "synthesized_text")
        #expect(homeReply.method == "springboard_activate")
        #expect(homeReply.elapsedMs == 315)
        #expect(homeReply.displayID == 2)

        let captured = await recorder.all()
        #expect(captured.count == 3)
        #expect(captured[0].path == "/type")
        #expect((captured[0].json()?["text"] as? String) == sample)
        #expect(captured[1].path == "/key")
        #expect((captured[1].json()?["key"] as? String) == "return")
        #expect(captured[2].path == "/home")
    }

    @Test("bootstrapper returns immediately when runner is already healthy with xctestActive=true")
    func bootstrapAlreadyHealthy() async throws {
        let launchCount = LockedCounter()
        let states = LockedStates()
        let client = XCTestRunnerClient { req in
            let body = Data(#"{"ok":true,"xctestActive":true,"width":1000,"height":1400,"orientation":3}"#.utf8)
            return (body, makeResponse(url: req.url!))
        }

        let health = try await XCTestRunnerBootstrapper.ensureReady(
            client: client,
            launch: { launchCount.increment(); return 0 },
            sleep: { _ in },
            onState: { states.append($0) }
        )

        #expect(health.width == 1000)
        #expect(health.xctestActive)
        #expect(launchCount.value() == 0)
        #expect(states.all() == [.ready(width: 1000, height: 1400, orientation: 3)])
    }

    @Test("bootstrapper relaunches when initial health comes from a zombie shell without xctestActive")
    func bootstrapReplacesZombieRunner() async throws {
        let healthCalls = LockedCounter()
        let launchCount = LockedCounter()
        let states = LockedStates()
        let client = XCTestRunnerClient { req in
            let call = healthCalls.increment()
            if call == 1 {
                // Zombie shell on port 8789 without active XCTest session
                let zombie = Data(#"{"ok":true,"xctestActive":false,"width":430,"height":932,"orientation":1}"#.utf8)
                return (zombie, makeResponse(url: req.url!))
            }
            let body = Data(#"{"ok":true,"xctestActive":true,"width":950.67,"height":668.67,"orientation":3}"#.utf8)
            return (body, makeResponse(url: req.url!))
        }

        let health = try await XCTestRunnerBootstrapper.ensureReady(
            client: client,
            launch: { launchCount.increment(); return 0 },
            pollInterval: .milliseconds(1),
            maxAttempts: 5,
            sleep: { _ in },
            onState: { states.append($0) }
        )

        #expect(health.xctestActive)
        #expect(launchCount.value() == 1)
        #expect(states.all() == [.launching, .ready(width: 950.67, height: 668.67, orientation: 3)])
    }

    @Test("bootstrapper launches runner and polls until healthy")
    func bootstrapLaunchesAndPolls() async throws {
        let healthCalls = LockedCounter()
        let launchCount = LockedCounter()
        let states = LockedStates()
        let client = XCTestRunnerClient { req in
            let call = healthCalls.increment()
            if call < 3 {
                throw URLError(.cannotConnectToHost)
            }
            let body = Data(#"{"ok":true,"xctestActive":true,"width":430,"height":932,"orientation":1}"#.utf8)
            return (body, makeResponse(url: req.url!))
        }

        let health = try await XCTestRunnerBootstrapper.ensureReady(
            client: client,
            launch: { launchCount.increment(); return 0 },
            pollInterval: .milliseconds(1),
            maxAttempts: 5,
            sleep: { _ in },
            onState: { states.append($0) }
        )

        #expect(health.ok)
        #expect(health.xctestActive)
        #expect(launchCount.value() == 1)
        #expect(states.all() == [.launching, .ready(width: 430, height: 932, orientation: 1)])
    }

    @Test("bootstrapper reports notInstalled promptly")
    func bootstrapNotInstalled() async {
        let states = LockedStates()
        let client = XCTestRunnerClient { _ in
            throw URLError(.cannotConnectToHost)
        }

        do {
            _ = try await XCTestRunnerBootstrapper.ensureReady(
                client: client,
                launch: { 0 },
                isNotInstalled: { true },
                pollInterval: .milliseconds(1),
                maxAttempts: 10,
                sleep: { _ in },
                onState: { states.append($0) }
            )
            Issue.record("Expected notInstalled error")
        } catch let err as XCTestRunnerError {
            #expect(err == .notInstalled)
        } catch {
            Issue.record("Unexpected error: \(error)")
        }
        #expect(states.all() == [.launching, .notInstalled])
    }

    @Test("bootstrapper fails immediately with specific reason instead of waiting for timeout")
    func bootstrapImmediateFailureReason() async {
        let states = LockedStates()
        let sleepCalls = LockedCounter()
        let client = XCTestRunnerClient { _ in
            throw URLError(.cannotConnectToHost)
        }

        do {
            _ = try await XCTestRunnerBootstrapper.ensureReady(
                client: client,
                launch: { 0 },
                failureReason: { "开发者证书未受信任" },
                pollInterval: .milliseconds(1),
                maxAttempts: 20,
                sleep: { _ in sleepCalls.increment() },
                onState: { states.append($0) }
            )
            Issue.record("Expected launchFailure error")
        } catch let err as XCTestRunnerError {
            #expect(err == .launchFailure("开发者证书未受信任"))
        } catch {
            Issue.record("Unexpected error: \(error)")
        }
        #expect(sleepCalls.value() == 0)
        #expect(states.all() == [.launching, .failed("开发者证书未受信任")])
    }

    @Test("bootstrapper reports launchTimedOut when runner never answers")
    func bootstrapTimeout() async {
        let states = LockedStates()
        let client = XCTestRunnerClient { _ in
            throw URLError(.cannotConnectToHost)
        }

        do {
            _ = try await XCTestRunnerBootstrapper.ensureReady(
                client: client,
                launch: { 0 },
                pollInterval: .milliseconds(1),
                maxAttempts: 3,
                sleep: { _ in },
                onState: { states.append($0) }
            )
            Issue.record("Expected launchTimedOut error")
        } catch let err as XCTestRunnerError {
            #expect(err == .launchTimedOut)
        } catch {
            Issue.record("Unexpected error: \(error)")
        }
        #expect(states.all() == [.launching, .failed("启动超时")])
    }

    @Test("bootstrapper includes stuck stage name when launch times out")
    func bootstrapTimeoutIncludesStage() async {
        let states = LockedStates()
        let client = XCTestRunnerClient { _ in
            throw URLError(.cannotConnectToHost)
        }

        do {
            _ = try await XCTestRunnerBootstrapper.ensureReady(
                client: client,
                launch: { 0 },
                currentStage: { "waiting_driver_channel" },
                pollInterval: .milliseconds(1),
                maxAttempts: 2,
                sleep: { _ in },
                onState: { states.append($0) }
            )
            Issue.record("Expected launchTimedOut error")
        } catch let err as XCTestRunnerError {
            #expect(err == .launchTimedOut)
        } catch {
            Issue.record("Unexpected error: \(error)")
        }
        #expect(states.all() == [.launching, .failed("启动超时（卡在 stage=waiting_driver_channel）")])
    }

    @Test("text input planner classifies ASCII vs Chinese/Emoji, splits lines, and scales timeouts")
    func textInputPlannerRouting() {
        #expect(XCTestTextInputPlanner.route(for: "hello world 123!@#") == .synthesizedASCII)
        #expect(XCTestTextInputPlanner.route(for: "test@example.com") == .synthesizedASCII)
        #expect(!XCTestTextInputPlanner.containsNonASCII("ABC_xyz-09"))

        #expect(XCTestTextInputPlanner.route(for: "你画我猜") == .synthesizedUnicode)
        #expect(XCTestTextInputPlanner.route(for: "你好，世界！") == .synthesizedUnicode)
        #expect(XCTestTextInputPlanner.route(for: "Hello 世界 123") == .synthesizedUnicode)
        #expect(XCTestTextInputPlanner.route(for: "打完收工 🎉") == .synthesizedUnicode)
        #expect(XCTestTextInputPlanner.containsNonASCII("人马"))

        #expect(XCTestTextInputPlanner.splitLines("你好\r\n世界\r测试") == ["你好", "世界", "测试"])
        #expect(XCTestTextInputPlanner.recommendedTimeout(for: "你好") == 8.0)
        #expect(XCTestTextInputPlanner.recommendedTimeout(for: String(repeating: "中", count: 120)) > 12.0)
        #expect(XCTestTextInputPlanner.recommendedTimeout(for: String(repeating: "中", count: 1000)) == 30.0)
    }

    @Test("type decodes pasteboard_cmd_v receipt with pasteAlertDismissed metadata")
    func typeDecodesClipboardPasteReceipt() async throws {
        let client = XCTestRunnerClient { req in
            let body = Data(#"{"ok":true,"method":"pasteboard_cmd_v","elapsedMs":184,"displayID":2,"pasteAlertDismissed":false}"#.utf8)
            return (body, makeResponse(url: req.url!))
        }
        let reply = try await client.type(text: "给刘海发消息：晚上八点见！")
        #expect(reply.ok)
        #expect(reply.method == "pasteboard_cmd_v")
        #expect(reply.elapsedMs == 184)
        #expect(reply.displayID == 2)
        #expect(reply.pasteAlertDismissed == false)
    }

    @Test("health policy skips redundant probe inside freshness window and probes once stale or idle")
    func healthPolicyFreshness() {
        let now = Date(timeIntervalSince1970: 1_000)
        let ready = XCTestRunnerState.ready(width: 466, height: 678, orientation: 1)

        #expect(!XCTestRunnerHealthPolicy.shouldProbeHealth(
            runnerState: ready,
            lastVerifiedAt: now.addingTimeInterval(-1.5),
            now: now
        ))
        #expect(XCTestRunnerHealthPolicy.shouldProbeHealth(
            runnerState: ready,
            lastVerifiedAt: now.addingTimeInterval(-5.5),
            now: now
        ))
        #expect(XCTestRunnerHealthPolicy.shouldProbeHealth(
            runnerState: ready,
            lastVerifiedAt: nil,
            now: now
        ))
        #expect(XCTestRunnerHealthPolicy.shouldProbeHealth(
            runnerState: .idle,
            lastVerifiedAt: now.addingTimeInterval(-0.5),
            now: now
        ))
    }
}

private final class LockedCounter: @unchecked Sendable {
    private let lock = NSLock()
    private var count = 0
    @discardableResult
    func increment() -> Int {
        lock.lock()
        defer { lock.unlock() }
        count += 1
        return count
    }
    func value() -> Int {
        lock.lock()
        defer { lock.unlock() }
        return count
    }
}

private final class LockedStates: @unchecked Sendable {
    private let lock = NSLock()
    private var items: [XCTestRunnerState] = []
    func append(_ s: XCTestRunnerState) {
        lock.lock()
        defer { lock.unlock() }
        items.append(s)
    }
    func all() -> [XCTestRunnerState] {
        lock.lock()
        defer { lock.unlock() }
        return items
    }
}
