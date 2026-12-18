// Derived from Stardive (github.com/DanielOu1208/stardive @ 815b8255), Apache-2.0. Copyright 2026 Daniel Ou.
// Modified for Kairos: see THIRD_PARTY_NOTICES.md for the list of changes.

import AppIntents
import Foundation

public extension Notification.Name {
    static let kairosStopRequested = Notification.Name("kairos.liveActivity.stopRequested")
    static let kairosCancelRequested = Notification.Name("kairos.liveActivity.cancelRequested")
}

/// The Stop button in the Dynamic Island and Lock Screen.
/// Derived from Stardive (DanielOu1208/stardive @ 815b8255, `StopSessionIntent.swift`), Apache-2.0.
/// a `LiveActivityIntent` executes in the app's process without bringing the app to the foreground.
public struct StopSessionIntent: LiveActivityIntent {
    public static let title: LocalizedStringResource = "停止 Kairos 会话"
    public static let isDiscoverable: Bool = false

    public init() {}

    public func perform() async throws -> some IntentResult {
        NotificationCenter.default.post(name: .kairosStopRequested, object: nil)
        return .result()
    }
}

/// The prominent `#FF5A1F` Cancel button shown during the 3-second high-risk countdown.
public struct CancelConfirmationIntent: LiveActivityIntent {
    public static let title: LocalizedStringResource = "取消 Kairos 高危操作"
    public static let isDiscoverable: Bool = false

    public init() {}

    public func perform() async throws -> some IntentResult {
        NotificationCenter.default.post(name: .kairosCancelRequested, object: nil)
        return .result()
    }
}
