// Derived from Stardive (github.com/DanielOu1208/stardive @ 815b8255), Apache-2.0. Copyright 2026 Daniel Ou.
// Modified for Kairos: see THIRD_PARTY_NOTICES.md for the list of changes.

import Foundation

/// The loop's source of time, so tests can run countdowns and pauses without waiting.
public protocol AgentClock: Sendable {
    func now() -> Date
    func sleep(seconds: TimeInterval) async throws
}

/// Real time clock.
public struct SystemClock: AgentClock {
    public init() {}

    public func now() -> Date { Date() }

    public func sleep(seconds: TimeInterval) async throws {
        try await Task.sleep(nanoseconds: UInt64(max(0, seconds) * 1_000_000_000))
    }
}
