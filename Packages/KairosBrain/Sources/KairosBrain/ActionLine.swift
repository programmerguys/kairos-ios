// Derived from Stardive (github.com/DanielOu1208/stardive @ 815b8255), Apache-2.0. Copyright 2026 Daniel Ou.
// Modified for Kairos: see THIRD_PARTY_NOTICES.md for the list of changes.

import Foundation

/// Reads and writes one action in the line format documented on `Action`.
///
/// Adapted from Stardive (Apache-2.0) and extended with `point: [x, y]` compatibility
/// for Qwen-Omni / Qwen-VL 0-1000 normalized coordinate outputs.
public enum ActionLine {
    /// Parses one line of model output, or returns nil when the line is not an action.
    public static func parse(_ line: String) -> Action? {
        var text = stripDecorations(Substring(line))
        let keyword = text.prefix { $0.isASCII && ($0.isLetter || $0 == "_" || $0 == "-") }
        text = text.dropFirst(keyword.count)
        guard !keyword.isEmpty, startsWithSeparator(text) else { return nil }
        var argument = text.drop { $0.isWhitespace }
        if argument.first == ":" { argument = argument.dropFirst().drop { $0.isWhitespace } }
        argument = unwrapParentheses(argument)

        switch keyword.lowercased() {
        case "tap": return tap(argument)
        case "tap_xy", "tap-xy", "tapxy", "point":
            return point(argument).map { .tapPoint(x: $0.x, y: $0.y) }
        case "type": return quoted(argument).map { .type(text: $0) }
        case "enter": return isNote(argument) ? .enter : nil
        case "home": return isNote(argument) ? .home : nil
        case "swipe": return swipe(argument)
        case "open": return textArgument(argument).flatMap { $0.isEmpty ? nil : .open(app: $0) }
        case "wait": return wait(argument)
        case "confirm": return textArgument(argument).map { .confirm(what: $0) }
        case "say": return textArgument(argument).flatMap { $0.isEmpty ? nil : .say(text: $0) }
        case "done": return textArgument(argument).map { .done(summary: $0) }
        default: return nil
        }
    }

    /// Writes `action` the way the prompt teaches it. `parse` reads the result back unchanged.
    public static func format(_ action: Action) -> String {
        switch action {
        case .tap(let element): "tap \(element)"
        case .tapPoint(let x, let y): "tap_xy \(number(x)) \(number(y))"
        case .doubleTapPoint(let x, let y): "double_tap_xy \(number(x)) \(number(y))"
        case .longPressPoint(let x, let y, let duration): "long_press_xy \(number(x)) \(number(y)) \(number(duration))"
        case .drag(let fromX, let fromY, let toX, let toY, _): "drag \(number(fromX)) \(number(fromY)) \(number(toX)) \(number(toY))"
        case .type(let text): "type \(quote(text))"
        case .enter: "enter"
        case .key(let special): "key \(special.rawValue)"
        case .swipe(let direction): "swipe \(direction.rawValue)"
        case .home: "home"
        case .open(let app): "open \(quote(app))"
        case .wait(let seconds): "wait \(number(seconds))"
        case .confirm(let what): "confirm \(quote(what))"
        case .say(let text): "say \(quote(text))"
        case .done(let summary): summary.isEmpty ? "done" : "done \(quote(summary))"
        }
    }

    // MARK: - Arguments

    private static var elementPattern: Regex<(Substring, Substring, Substring)> {
        #/^[#\[<]?\s*(\d+)\s*[\]>]?(.*)$/#
    }
    private static var pointPattern: Regex<(Substring, Substring, Substring, Substring)> {
        #/^[\[\(]?\s*(?:x\s*[:=]\s*)?(-?\d+(?:\.\d+)?)\s*(?:,\s*|\s+)(?:y\s*[:=]\s*)?(-?\d+(?:\.\d+)?)\s*[\])]?(.*)$/#
            .ignoresCase()
    }
    private static var secondsPattern: Regex<(Substring, Substring, Substring)> {
        #/^(\d+(?:\.\d+)?)\s*(?:seconds|second|secs|sec|s)?(.*)$/#
            .ignoresCase()
    }

    private static func tap(_ argument: Substring) -> Action? {
        if let point = point(argument) { return .tapPoint(x: point.x, y: point.y) }
        guard let match = argument.wholeMatch(of: elementPattern), isNote(match.2),
              let element = Int(match.1), element >= 1 else { return nil }
        return .tap(element: element)
    }

    private static func point(_ argument: Substring) -> (x: Double, y: Double)? {
        guard let match = argument.wholeMatch(of: pointPattern), isNote(match.3),
              let x = Double(match.1), let y = Double(match.2) else { return nil }
        return (x, y)
    }

    private static func swipe(_ argument: Substring) -> Action? {
        let word = argument.drop { isQuote($0) }.prefix { $0.isLetter }
        guard let direction = SwipeDirection(rawValue: word.lowercased()),
              isNote(argument.drop { isQuote($0) }.dropFirst(word.count).drop { isQuote($0) }) else { return nil }
        return .swipe(direction)
    }

    private static func wait(_ argument: Substring) -> Action? {
        if isNote(argument) { return .wait(seconds: 1) }
        guard let match = argument.wholeMatch(of: secondsPattern), isNote(match.2),
              let seconds = Double(match.1) else { return nil }
        return .wait(seconds: seconds)
    }

    private static func textArgument(_ argument: Substring) -> String? {
        if let first = argument.first, isQuote(first) { return quoted(argument) }
        return String(argument.trimmingTrailing { $0.isWhitespace || ".,;:!".contains($0) })
    }

    private static func quoted(_ argument: Substring) -> String? {
        guard let opening = argument.first, isQuote(opening) else { return nil }
        let closers = isDoubleQuote(opening) ? doubleQuotes : singleQuotes
        let body = argument.dropFirst()
        var end = body.endIndex
        var escaped = false
        for index in body.indices {
            if escaped { escaped = false; continue }
            if body[index] == "\\" { escaped = true } else if closers.contains(body[index]) { end = index }
        }
        if end == body.endIndex { end = body.lastIndex { !$0.isWhitespace }.map(body.index(after:)) ?? end }
        return unescape(body[..<end])
    }

    private static func unescape(_ text: Substring) -> String {
        var result = ""
        var escaped = false
        for character in text {
            guard escaped else {
                if character == "\\" { escaped = true } else { result.append(character) }
                continue
            }
            escaped = false
            switch character {
            case "n": result.append("\n")
            case "\\": result.append("\\")
            case _ where isQuote(character): result.append(character)
            default: result += "\\\(character)"
            }
        }
        if escaped { result.append("\\") }
        return result
    }

    // MARK: - Line shape

    private static let doubleQuotes: Set<Character> = ["\"", "\u{201C}", "\u{201D}", "\u{201E}"]
    private static let singleQuotes: Set<Character> = ["'", "\u{2018}", "\u{2019}"]
    private static func isDoubleQuote(_ character: Character) -> Bool { doubleQuotes.contains(character) }
    private static func isQuote(_ character: Character) -> Bool { doubleQuotes.contains(character) || singleQuotes.contains(character) }

    private static var bulletPattern: Regex<Substring> {
        #/^(?:[-*•‣◦·–—>]+|(?:step\s*)?\(?\d{1,3}\s*[.):]\)?)\s*/#.ignoresCase()
    }

    private static func stripDecorations(_ line: Substring) -> Substring {
        var text = line.trimmingCharacters(in: .whitespacesAndNewlines)[...]
        while true {
            let before = text.count
            if let bullet = text.prefixMatch(of: bulletPattern) { text = text[bullet.range.upperBound...] }
            text = text.drop { $0 == "`" || $0 == "*" || $0.isWhitespace }
            text = text.trimmingTrailing { $0 == "`" || $0 == "*" || $0.isWhitespace }
            if text.count == before { return text }
        }
    }

    private static func startsWithSeparator(_ text: Substring) -> Bool {
        guard let first = text.first else { return true }
        return !(first.isLetter || first.isNumber || first == "_")
    }

    private static func unwrapParentheses(_ argument: Substring) -> Substring {
        guard argument.first == "(", let close = argument.lastIndex(of: ")") else { return argument }
        return argument[argument.index(after: argument.startIndex)..<close].trimmingCharacters(in: .whitespaces)[...]
    }

    private static func isNote(_ rest: Substring) -> Bool {
        guard let first = rest.first(where: { !$0.isWhitespace }) else { return true }
        return !(first.isLetter || first.isNumber)
    }

    // MARK: - Formatting

    private static func number(_ value: Double) -> String {
        value == value.rounded() && abs(value) < 1e15 ? String(Int(value)) : String(value)
    }

    private static func quote(_ text: String) -> String {
        var escaped = ""
        for character in text {
            switch character {
            case "\\": escaped += "\\\\"
            case "\"": escaped += "\\\""
            case "\n": escaped += "\\n"
            default: escaped.append(character)
            }
        }
        return "\"\(escaped)\""
    }
}

private extension Substring {
    func trimmingTrailing(while predicate: (Character) -> Bool) -> Substring {
        var end = endIndex
        while end > startIndex, predicate(self[index(before: end)]) { end = index(before: end) }
        return self[..<end]
    }
}
