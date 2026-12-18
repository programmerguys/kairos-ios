// Derived from Stardive (github.com/DanielOu1208/stardive @ 815b8255), Apache-2.0. Copyright 2026 Daniel Ou.
// Modified for Kairos: see THIRD_PARTY_NOTICES.md for the list of changes.

import Foundation

/// Multilingual (Chinese + English) transcript comparison and early-start detection.
/// Zero hardcoded command keywords: only counts Chinese characters / English words
/// and checks prefix/extension relationships for streaming ASR partials.
public enum Transcript {
    /// Counts CJK Unified Ideographs in `text`.
    public static func chineseCharacterCount(_ text: String) -> Int {
        text.unicodeScalars.reduce(into: 0) { count, scalar in
            if isCJK(scalar) { count += 1 }
        }
    }

    /// Splits non-CJK alphanumeric words (e.g. English words) in lowercase.
    public static func englishWords(_ text: String) -> [String] {
        var words: [String] = []
        var current = ""
        for scalar in text.unicodeScalars {
            if scalar == "'" || scalar == "\u{2019}" { continue }
            if !isCJK(scalar) && (CharacterSet.letters.contains(scalar) || CharacterSet.decimalDigits.contains(scalar)) {
                current.unicodeScalars.append(scalar)
            } else if !current.isEmpty {
                words.append(current.lowercased())
                current = ""
            }
        }
        if !current.isEmpty {
            words.append(current.lowercased())
        }
        return words
    }

    /// Early-start trigger for `startsWhileSpeaking`:
    /// triggers when Chinese character count >= 4 OR English word count >= 2.
    public static func shouldStartEarly(_ text: String) -> Bool {
        chineseCharacterCount(text) >= 4 || englishWords(text).count >= 2
    }

    /// Normalized tokens for comparison (each CJK character is its own token; Latin words are grouped).
    public static func tokens(_ text: String) -> [String] {
        var result: [String] = []
        var latin = ""
        for scalar in text.unicodeScalars {
            if scalar == "'" || scalar == "\u{2019}" { continue }
            if isCJK(scalar) {
                if !latin.isEmpty {
                    result.append(latin.lowercased())
                    latin = ""
                }
                result.append(String(scalar))
            } else if CharacterSet.letters.contains(scalar) || CharacterSet.decimalDigits.contains(scalar) {
                latin.unicodeScalars.append(scalar)
            } else if !latin.isEmpty {
                result.append(latin.lowercased())
                latin = ""
            }
        }
        if !latin.isEmpty {
            result.append(latin.lowercased())
        }
        return result
    }

    public static func sameWords(_ one: String, _ other: String) -> Bool {
        tokens(one) == tokens(other)
    }

    /// Whether `later` says everything `earlier` did and possibly more.
    public static func extends(_ later: String, _ earlier: String) -> Bool {
        let earlierTokens = tokens(earlier)
        let laterTokens = tokens(later)
        guard let cutOff = earlierTokens.last else { return true }
        guard laterTokens.count >= earlierTokens.count,
              laterTokens[earlierTokens.count - 1].hasPrefix(cutOff)
        else { return false }
        return Array(laterTokens.prefix(earlierTokens.count - 1)) == Array(earlierTokens.dropLast())
    }

    /// Whether the end of `transcript` could still be part of `name` (e.g. "open Google" inside "Google Translate").
    public static func endsInside(_ transcript: String, name: String) -> Bool {
        guard let last = tokens(transcript).last else { return false }
        return tokens(name).contains { $0.hasPrefix(last) || last.hasPrefix($0) }
    }

    private static func isCJK(_ scalar: Unicode.Scalar) -> Bool {
        switch scalar.value {
        case 0x4E00...0x9FFF,   // CJK Unified Ideographs
             0x3400...0x4DBF,   // CJK Extension A
             0x20000...0x2A6DF, // CJK Extension B
             0xF900...0xFAFF:   // CJK Compatibility Ideographs
            true
        default:
            false
        }
    }
}
