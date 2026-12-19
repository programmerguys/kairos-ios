// Derived from Stardive (github.com/DanielOu1208/stardive @ 815b8255), Apache-2.0. Copyright 2026 Daniel Ou.
// Modified for Kairos: see THIRD_PARTY_NOTICES.md for the list of changes.

import Foundation

/// The space in which a model is shown positions and writes `tap_xy` / `point: [x, y]` coordinates.
public enum ModelCoordinates: Sendable, Equatable {
    /// Screen points, origin top left, the space `Action.tapPoint` uses.
    case points
    /// 0 to 1000 across the screen's width and down its height.
    case normalized1000

    /// A point in screen points, expressed in this space for a screen of `width` by `height`.
    public func fromScreen(x: Double, y: Double, width: Double, height: Double) -> (x: Double, y: Double) {
        switch self {
        case .points: (x, y)
        case .normalized1000: (width > 0 ? x * 1000 / width : 0, height > 0 ? y * 1000 / height : 0)
        }
    }

    /// Converts a point from this coordinate space into screen points.
    public func toScreen(x: Double, y: Double, width: Double, height: Double) -> (x: Double, y: Double) {
        switch self {
        case .points: (x, y)
        case .normalized1000: ((x * width / 1000).rounded(), (y * height / 1000).rounded())
        }
    }

    /// `action` with point coordinates written in this space converted to screen points.
    public func toScreen(_ action: Action, width: Double, height: Double) -> Action {
        guard self == .normalized1000 else { return action }
        switch action {
        case .tapPoint(let x, let y):
            let p = toScreen(x: x, y: y, width: width, height: height)
            return .tapPoint(x: p.x, y: p.y)
        case .doubleTapPoint(let x, let y):
            let p = toScreen(x: x, y: y, width: width, height: height)
            return .doubleTapPoint(x: p.x, y: p.y)
        case .longPressPoint(let x, let y, let duration):
            let p = toScreen(x: x, y: y, width: width, height: height)
            return .longPressPoint(x: p.x, y: p.y, duration: duration)
        case .drag(let fromX, let fromY, let toX, let toY, let duration):
            let start = toScreen(x: fromX, y: fromY, width: width, height: height)
            let end = toScreen(x: toX, y: toY, width: width, height: height)
            return .drag(fromX: start.x, fromY: start.y, toX: end.x, toY: end.y, duration: duration)
        default:
            return action
        }
    }

    /// `action` with point coordinates in screen points converted to this space.
    public func fromScreen(_ action: Action, width: Double, height: Double) -> Action {
        guard self == .normalized1000 else { return action }
        switch action {
        case .tapPoint(let x, let y):
            let p = fromScreen(x: x, y: y, width: width, height: height)
            return .tapPoint(x: p.x.rounded(), y: p.y.rounded())
        case .doubleTapPoint(let x, let y):
            let p = fromScreen(x: x, y: y, width: width, height: height)
            return .doubleTapPoint(x: p.x.rounded(), y: p.y.rounded())
        case .longPressPoint(let x, let y, let duration):
            let p = fromScreen(x: x, y: y, width: width, height: height)
            return .longPressPoint(x: p.x.rounded(), y: p.y.rounded(), duration: duration)
        case .drag(let fromX, let fromY, let toX, let toY, let duration):
            let start = fromScreen(x: fromX, y: fromY, width: width, height: height)
            let end = fromScreen(x: toX, y: toY, width: width, height: height)
            return .drag(fromX: start.x.rounded(), fromY: start.y.rounded(), toX: end.x.rounded(), toY: end.y.rounded(), duration: duration)
        default:
            return action
        }
    }
}
