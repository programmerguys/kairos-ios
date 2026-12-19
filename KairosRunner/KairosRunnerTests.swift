import Foundation
import XCTest

/// Long-lived UI Test entry point for `KairosRunner-Runner.app`.
/// Starts the loopback JSON HTTP server on `127.0.0.1:8789` (or `KAIROS_RUNNER_PORT`) ONLY inside
/// an active `XCTestCase` run authorized by `testmanagerd`, and stays resident until `POST /shutdown`
/// or termination by `testmanagerd`.
final class KairosRunnerTests: XCTestCase {
    @MainActor
    func testRunKairosRunnerServer() {
        continueAfterFailure = true
        let envPort = ProcessInfo.processInfo.environment["KAIROS_RUNNER_PORT"].flatMap(UInt16.init)
        let port = envPort ?? 8789

        let shutdownExpectation = expectation(description: "KairosRunner shutdown")
        let server = KairosRunnerHTTPServer(port: port, xctestSessionActive: true) {
            DispatchQueue.main.async {
                shutdownExpectation.fulfill()
            }
        }

        do {
            try server.start()
        } catch {
            XCTFail("Failed to start KairosRunner HTTP server on port \(port): \(error)")
            return
        }

        NSLog("[KairosRunner] Active XCTest server running on 127.0.0.1:%u (pid=%d, daemonActive=%d)",
              port,
              ProcessInfo.processInfo.processIdentifier,
              KairosXCTestBridge.isDaemonSessionActive() ? 1 : 0)
        wait(for: [shutdownExpectation], timeout: .infinity)
        server.stop()
    }
}
