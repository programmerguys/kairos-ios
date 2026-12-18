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

    /// `action` with a point tap written in this space converted to screen points.
    public func toScreen(_ action: Action, width: Double, height: Double) -> Action {
        guard case .tapPoint(let x, let y) = action, self == .normalized1000 else { return action }
        let point = toScreen(x: x, y: y, width: width, height: height)
        return .tapPoint(x: point.x, y: point.y)
    }

    /// `action` with a point tap in screen points converted to this space.
    public func fromScreen(_ action: Action, width: Double, height: Double) -> Action {
        guard case .tapPoint(let x, let y) = action, self == .normalized1000 else { return action }
        let point = fromScreen(x: x, y: y, width: width, height: height)
        return .tapPoint(x: point.x.rounded(), y: point.y.rounded())
    }
}
