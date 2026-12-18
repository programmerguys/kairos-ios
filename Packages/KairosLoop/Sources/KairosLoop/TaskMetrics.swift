// Derived from Stardive (github.com/DanielOu1208/stardive @ 815b8255), Apache-2.0. Copyright 2026 Daniel Ou.
// Modified for Kairos: see THIRD_PARTY_NOTICES.md for the list of changes.

import Foundation
import KairosBrain

/// Transparent per-task timing and execution metrics (zero hard limits).
public struct TaskMetrics: Sendable, Equatable {
    public enum Outcome: Sendable, Equatable {
        case done
        case failed(String)
        case interrupted
    }

    public var instruction: String
    public var outcome: Outcome
    public var utteranceReceivedAt: Date
    public var startedEarlyBy: TimeInterval
    public var firstActionEmittedAfter: TimeInterval?
    public var firstActionPerformedAfter: TimeInterval?
    public var modelCalls: Int
    public var earlyModelCalls: Int
    public var actions: Int
    public var totalTime: TimeInterval
    public var modelTimings: [ModelTiming]

    init(instruction: String, utteranceReceivedAt: Date) {
        self.instruction = instruction
        self.outcome = .interrupted
        self.utteranceReceivedAt = utteranceReceivedAt
        self.startedEarlyBy = 0
        self.modelCalls = 0
        self.earlyModelCalls = 0
        self.actions = 0
        self.totalTime = 0
        self.modelTimings = []
    }
}
