import Foundation
import XCTest

/// Long-lived UI Test entry point for `KairosRunner-Runner.app`.
/// Starts the loopback JSON HTTP server on `127.0.0.1:8789` (or `KAIROS_RUNNER_PORT`) and stays
/// resident until explicitly asked to shut down (`POST /shutdown`) or terminated by `testmanagerd`.
final class KairosRunnerTests: XCTestCase {
    @MainActor
    func testRunKairosRunnerServer() {
        continueAfterFailure = true
        let envPort = ProcessInfo.processInfo.environment["KAIROS_RUNNER_PORT"].flatMap(UInt16.init)
        let port = envPort ?? 8789

        let shutdownExpectation = expectation(description: "KairosRunner shutdown")
        let server = KairosRunnerHTTPServer(port: port) {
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

        NSLog("[KairosRunner] Server running on 127.0.0.1:%u", port)
        wait(for: [shutdownExpectation], timeout: .infinity)
        server.stop()
    }
}
