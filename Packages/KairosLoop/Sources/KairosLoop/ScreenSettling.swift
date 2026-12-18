// Derived from Stardive (github.com/DanielOu1208/stardive @ 815b8255), Apache-2.0. Copyright 2026 Daniel Ou.
// Modified for Kairos: see THIRD_PARTY_NOTICES.md for the list of changes.

import Foundation
import KairosBrain

/// Decides when the screen has stopped moving after a batch of actions.
public protocol ScreenSettling: Sendable {
    func waitUntilSettled(phone: any PhoneControl, clock: any AgentClock) async throws
    func settledLook(phone: any PhoneControl, clock: any AgentClock) async throws -> Observation
}

extension ScreenSettling {
    public func settledLook(phone: any PhoneControl, clock: any AgentClock) async throws -> Observation {
        try await waitUntilSettled(phone: phone, clock: clock)
        return try await phone.observe(includeImage: true)
    }
}

/// Settled means two consecutive element lists are equal.
public struct ElementListSettling: ScreenSettling {
    public var timeout: TimeInterval
    public var pollInterval: TimeInterval

    public init(timeout: TimeInterval = 1.5, pollInterval: TimeInterval = 0.15) {
        self.timeout = timeout
        self.pollInterval = pollInterval
    }

    public func waitUntilSettled(phone: any PhoneControl, clock: any AgentClock) async throws {
        let deadline = clock.now().addingTimeInterval(timeout)
        var previous: [ScreenElement]?
        while clock.now().addingTimeInterval(pollInterval) <= deadline {
            try await clock.sleep(seconds: pollInterval)
            let elements = try await phone.observe(includeImage: false).elements
            if elements == previous { return }
            previous = elements
        }
    }

    public func settledLook(phone: any PhoneControl, clock: any AgentClock) async throws -> Observation {
        let deadline = clock.now().addingTimeInterval(timeout)
        try await clock.sleep(seconds: pollInterval)
        var look = try await phone.observe(includeImage: true)
        var latest = try await phone.observe(includeImage: false).elements
        if latest == look.elements { return look }
        var looked = false
        while clock.now().addingTimeInterval(pollInterval) <= deadline {
            try await clock.sleep(seconds: pollInterval)
            look = try await phone.observe(includeImage: true)
            looked = true
            if look.elements == latest { return look }
            latest = look.elements
        }
        return looked ? look : try await phone.observe(includeImage: true)
    }
}
