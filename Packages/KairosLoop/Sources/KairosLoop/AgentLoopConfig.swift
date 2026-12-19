// Derived from Stardive (github.com/DanielOu1208/stardive @ 815b8255), Apache-2.0. Copyright 2026 Daniel Ou.
// Modified for Kairos: see THIRD_PARTY_NOTICES.md for the list of changes.

import Foundation

/// Configuration for `AgentLoop`.
///
/// Obeys the 0-hard-cutoff rule: no step limit, no model-call limit, no duration limit,
/// and no single-run cost cutoff.
public struct AgentLoopConfig: Sendable {
    /// Length of the cancellable countdown before a risky action, in whole seconds.
    public var confirmationSeconds: Int
    /// How long "Done", an error, "Stopped" or "Cancelled" stays up before returning to listening.
    public var outcomePause: TimeInterval
    /// How long after a task ends an utterance still counts as a natural correction of it.
    public var correctionWindow: TimeInterval
    /// The oldest glance taken during speech that a new turn may reuse, in seconds.
    public var glanceFreshness: TimeInterval
    /// How the loop waits for the screen to stop changing between model calls.
    public var settling: any ScreenSettling
    /// Whether a turn starts from the partial transcript while the user is still speaking.
    public var startsWhileSpeaking: Bool
    /// How long a look serves for asking the model again while the user is still speaking.
    public var earlyLookLifetime: TimeInterval
    /// The most taps of one reply sent to the phone in a single request.
    public var maxTapsTogether: Int
    /// How long a tap waits for the next line of the reply so keypad taps batch together.
    public var tapGatherPause: TimeInterval

    public init(
        confirmationSeconds: Int = 3,
        outcomePause: TimeInterval = 1.2,
        correctionWindow: TimeInterval = 5,
        glanceFreshness: TimeInterval = 0.7,
        settling: any ScreenSettling = PixelDiffScreenSettling(),
        startsWhileSpeaking: Bool = true,
        earlyLookLifetime: TimeInterval = 2,
        maxTapsTogether: Int = 8,
        tapGatherPause: TimeInterval = 0.04
    ) {
        self.confirmationSeconds = confirmationSeconds
        self.outcomePause = outcomePause
        self.correctionWindow = correctionWindow
        self.glanceFreshness = glanceFreshness
        self.settling = settling
        self.startsWhileSpeaking = startsWhileSpeaking
        self.earlyLookLifetime = earlyLookLifetime
        self.maxTapsTogether = maxTapsTogether
        self.tapGatherPause = tapGatherPause
    }
}
