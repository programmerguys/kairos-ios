// Derived from Stardive (github.com/DanielOu1208/stardive @ 815b8255), Apache-2.0. Copyright 2026 Daniel Ou.
// Modified for Kairos: see THIRD_PARTY_NOTICES.md for the list of changes.

import ActivityKit
import Foundation

/// Live Activity state for Dynamic Island and Lock Screen, adapted directly from
/// `DanielOu1208/stardive`'s `StardiveActivityAttributes.swift`.
public struct KairosActivityAttributes: ActivityAttributes {
    public enum Phase: String, Codable, Hashable, Sendable {
        case listening
        case thinking
        case acting
        case confirming
        case paused
        case done
        case error

        public var symbol: String {
            switch self {
            case .listening: return "waveform"
            case .thinking: return "ellipsis"
            case .acting: return "hand.tap.fill"
            case .confirming: return "exclamationmark.circle.fill"
            case .paused: return "pause.fill"
            case .done: return "checkmark.circle.fill"
            case .error: return "xmark.octagon.fill"
            }
        }
    }

    public struct ContentState: Codable, Hashable, Sendable {
        public var phase: Phase
        /// Active brain display name (e.g. "ChatGPT Skydive").
        public var brainName: String
        /// Short status label (e.g. "聆听中", "思考中", "确认操作").
        public var label: String
        /// Latest user utterance, assistant reply, or pending high-risk action summary.
        public var heard: String
        /// Whole seconds left before a high-risk action runs (e.g. 3, 2, 1); nil when none pending.
        public var countdown: Int?

        public init(
            phase: Phase,
            brainName: String = "ChatGPT Skydive",
            label: String,
            heard: String = "",
            countdown: Int? = nil
        ) {
            self.phase = phase
            self.brainName = brainName
            self.label = label
            self.heard = heard
            self.countdown = countdown
        }
    }

    public var startedAt: Date

    public init(startedAt: Date = Date()) {
        self.startedAt = startedAt
    }
}
