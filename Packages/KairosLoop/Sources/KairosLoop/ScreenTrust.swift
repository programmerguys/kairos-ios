// Derived from Stardive (github.com/DanielOu1208/stardive @ 815b8255), Apache-2.0. Copyright 2026 Daniel Ou.
// Modified for Kairos: see THIRD_PARTY_NOTICES.md for the list of changes.

import Foundation
import KairosBrain

extension ScreenElement {
    var isKey: Bool { kind == "Key" }
    var isTextInput: Bool { ["TextField", "SecureTextField", "SearchField", "TextView"].contains(kind) }

    func contains(x pointX: Double, y pointY: Double) -> Bool {
        pointX >= x && pointX <= x + width && pointY >= y && pointY <= y + height
    }
}

extension Observation {
    func elements(atX x: Double, y: Double) -> [ScreenElement] {
        elements
            .filter { $0.contains(x: x, y: y) }
            .sorted { $0.width * $0.height < $1.width * $1.height }
    }

    func element(atX x: Double, y: Double) -> ScreenElement? {
        elements(atX: x, y: y).first
    }

    func target(of action: Action) -> ScreenElement? {
        switch action {
        case .tap(let index): element(index)
        case .tapPoint(let x, let y), .doubleTapPoint(let x, let y), .longPressPoint(let x, let y, _):
            element(atX: x, y: y)
        default: nil
        }
    }

    func isOnKeypad(x: Double, y: Double) -> Bool {
        let keys = elements.filter(\.isKey)
        guard let first = keys.first else { return false }
        var left = first.x, top = first.y, right = first.x + first.width, bottom = first.y + first.height
        for key in keys.dropFirst() {
            left = min(left, key.x)
            top = min(top, key.y)
            right = max(right, key.x + key.width)
            bottom = max(bottom, key.y + key.height)
        }
        guard x >= left, x <= right, y >= top, y <= bottom else { return false }
        guard let hit = element(atX: x, y: y), !hit.isKey else { return true }
        let hitIsInsideKeypad = hit.x >= left && hit.y >= top && hit.x + hit.width <= right && hit.y + hit.height <= bottom
        return !hitIsInsideKeypad
    }

    func problem(with action: Action) -> String? {
        switch action {
        case .tap(let index) where element(index) == nil:
            "there is no element \(index) on the screen"
        case .tapPoint(let x, let y) where x < 0 || y < 0 || x > width || y > height:
            "the point is off the screen"
        case .doubleTapPoint(let x, let y) where x < 0 || y < 0 || x > width || y > height:
            "the point is off the screen"
        case .longPressPoint(let x, let y, _) where x < 0 || y < 0 || x > width || y > height:
            "the point is off the screen"
        case .drag(let fromX, let fromY, let toX, let toY, _)
            where fromX < 0 || fromY < 0 || fromX > width || fromY > height
                || toX < 0 || toY < 0 || toX > width || toY > height:
            "the drag endpoint is off the screen"
        default:
            nil
        }
    }
}

enum ScreenTrust: Equatable {
    case asObserved
    case focusOnly
    case unknown

    func permits(_ action: Action) -> Bool {
        switch (self, action) {
        case (.asObserved, _): true
        case (.focusOnly, .type), (.focusOnly, .enter), (.focusOnly, .key): true
        default: false
        }
    }

    func after(_ action: Action, decidedFrom observation: Observation) -> ScreenTrust {
        switch action {
        case .wait, .confirm, .say, .done:
            return self
        case .type, .key:
            return .focusOnly
        case .enter, .swipe, .drag, .longPressPoint, .doubleTapPoint, .home, .open:
            return .unknown
        case .tap(let index):
            guard let element = observation.element(index) else { return .unknown }
            if element.isKey { return self }
            return element.isTextInput ? .focusOnly : .unknown
        case .tapPoint(let x, let y):
            if observation.isOnKeypad(x: x, y: y) { return self }
            return observation.element(atX: x, y: y)?.isTextInput == true ? .focusOnly : .unknown
        }
    }
}
