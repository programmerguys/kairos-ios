// Derived from Stardive (github.com/DanielOu1208/stardive @ 815b8255), Apache-2.0. Copyright 2026 Daniel Ou.
// Modified for Kairos: see THIRD_PARTY_NOTICES.md for the list of changes.

import Foundation
import KairosBrain

/// Why a task ended without finishing. Zero artificial limit errors.
enum TaskFailure: Error, Equatable {
    case model(String)
    case phone(String)

    var label: String {
        switch self {
        case .model: "Model Error"
        case .phone: "Phone Error"
        }
    }

    var detail: String {
        switch self {
        case .model(let text), .phone(let text): text
        }
    }

    static func describe(_ error: any Error) -> String {
        let text = (error as? LocalizedError)?.errorDescription
            ?? (error as? URLError)?.localizedDescription
            ?? String(describing: error)
        let line = text.split(whereSeparator: \.isNewline).first.map(String.init) ?? "Unknown error"
        return line.count > 120 ? line.prefix(119) + "\u{2026}" : line
    }
}

extension Action {
    var statusLabel: String {
        switch self {
        case .tap, .tapPoint, .doubleTapPoint: "Tapping"
        case .longPressPoint: "Pressing"
        case .drag: "Dragging"
        case .type: "Typing"
        case .enter: "Entering"
        case .key: "Typing"
        case .swipe: "Scrolling"
        case .home: "Going Home"
        case .open(let app): "Opening \(app)"
        case .wait: "Waiting"
        case .confirm: "Confirming"
        case .say: "Answering"
        case .done: "Done"
        }
    }
}

extension AgentStatus {
    static let listening = AgentStatus(phase: .listening, label: "Listening")

    static func thinking(about heard: String) -> AgentStatus {
        AgentStatus(phase: .thinking, label: "Thinking", detail: heard)
    }

    static func acting(_ action: Action, detail: String) -> AgentStatus {
        AgentStatus(phase: .acting, label: action.statusLabel, detail: detail)
    }

    static func confirming(_ what: String, secondsLeft: Int) -> AgentStatus {
        AgentStatus(phase: .confirming, label: "Confirming", detail: what, countdown: Double(secondsLeft))
    }

    static func done(_ detail: String) -> AgentStatus {
        AgentStatus(phase: .done, label: "Done", detail: detail)
    }

    static func halted(_ label: String, detail: String) -> AgentStatus {
        AgentStatus(phase: .done, label: label, detail: detail)
    }

    static func failed(_ failure: TaskFailure) -> AgentStatus {
        AgentStatus(phase: .error, label: failure.label, detail: failure.detail)
    }
}
