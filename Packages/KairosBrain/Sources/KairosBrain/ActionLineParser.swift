// Derived from Stardive (github.com/DanielOu1208/stardive @ 815b8255), Apache-2.0. Copyright 2026 Daniel Ou.
// Modified for Kairos: see THIRD_PARTY_NOTICES.md for the list of changes.

import Foundation

/// Turns streamed model text into actions as soon as each line is complete.
///
/// Adapted from Stardive (Apache-2.0). Feed text deltas in order; lines ending in
/// `"\n"`, `"\r\n"`, or `"\r"` are parsed immediately. Supports run-together actions
/// after a number (`"tap 38tap_xy 376 905"`) and comma/semicolon-separated actions
/// (`"tap 37, tap 40"`), while keeping text-bearing actions (`type`, `say`, `open`,
/// `confirm`, `done`) intact.
public struct ActionLineParser: Sendable {
    private var pending = ""

    public init() {}

    /// Adds a text delta and returns the actions on the lines it completed, in order.
    public mutating func feed(_ delta: String) -> [Action] {
        pending += delta
        var actions: [Action] = []
        while let newline = pending.firstIndex(where: \.isNewline) {
            actions += Self.actions(onLine: pending[..<newline])
            pending.removeSubrange(...newline)
        }
        return actions
    }

    /// Parses the final line, which the stream ended without terminating, and clears it.
    public mutating func finish() -> [Action] {
        defer { pending = "" }
        return Self.actions(onLine: pending[...])
    }

    private static let keywords = ["tap", "point", "type", "enter", "swipe", "home", "open", "wait", "confirm", "say", "done"]

    private static func actions(onLine line: Substring) -> [Action] {
        let whole = ActionLine.parse(String(line))
        if let whole, carriesText(whole) { return [whole] }
        let pieces = split(line)
        if pieces.count > 1 {
            let actions = pieces.compactMap { ActionLine.parse(String($0)) }
            if actions.count == pieces.count { return actions }
        }
        return whole.map { [$0] } ?? []
    }

    private static func split(_ line: Substring) -> [Substring] {
        var pieces: [Substring] = []
        var start = line.startIndex
        var index = line.startIndex
        while index < line.endIndex {
            var next = line.index(after: index)
            if line[index] == "," || line[index] == ";" {
                next = line[next...].firstIndex { !$0.isWhitespace } ?? line.endIndex
            } else if !line[index].isNumber {
                index = next
                continue
            }
            if next < line.endIndex, startsWithKeyword(line[next...]) {
                pieces.append(line[start..<next])
                start = next
            }
            index = next
        }
        pieces.append(line[start...])
        return pieces
    }

    private static func carriesText(_ action: Action) -> Bool {
        switch action {
        case .type, .say, .open, .confirm, .done: true
        default: false
        }
    }

    private static func startsWithKeyword(_ text: Substring) -> Bool {
        let word = text.prefix { $0.isLetter }.lowercased()
        return keywords.contains(word)
    }
}
