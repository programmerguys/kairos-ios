// Derived from cell-use / skydive-ios (Examples/CellUseDemo/GlideCommands.swift @ ce85dbd4), Apache-2.0.
// Copyright 2026 Raynan Wuyep and cell-use contributors. See Licenses/cell-use-NOTICE.txt.
// Modified for Kairos (2026-12-18): see THIRD_PARTY_NOTICES.md for the list of changes.

import CoreGraphics
import Foundation

public struct GlideError: Error, Equatable, Sendable, CustomStringConvertible {
    public let description: String
    public init(_ description: String) { self.description = description }
}

/// Decodes desktop-style `computer.*` commands (pixel coordinates on the
/// current screenshot) into bounded `PhoneAction`s / raw touch contacts.
///
/// Kairos changes from the upstream demo:
/// - `resize(width:height:)` follows rotation: the cursor and any held contact
///   are rescaled to the new geometry instead of the session being torn down.
/// - `verticalBounds` defaults to the full screen. Upstream hard-rejected the
///   top 5.5% / bottom 5% (status bar, home indicator); that is now opt-in via
///   `.upstreamAppArea`, so Control Center / Home-bar gestures remain possible.
public struct GlideCursor: Sendable {
    public private(set) var width: Int
    public private(set) var height: Int
    public var x: Double?
    public var y: Double?
    public var verticalBounds: ClosedRange<Double>
    public private(set) var dragStart: CGPoint?

    public static let fullScreen: ClosedRange<Double> = 0...1
    public static let upstreamAppArea: ClosedRange<Double> = 0.055...0.95

    public init(width: Int, height: Int, verticalBounds: ClosedRange<Double> = GlideCursor.fullScreen) {
        self.width = width; self.height = height; self.verticalBounds = verticalBounds
    }

    /// Rescales the cursor (and a held contact) proportionally to a new
    /// screenshot geometry, e.g. after the phone rotates.
    public mutating func resize(width newWidth: Int, height newHeight: Int) {
        guard newWidth > 0, newHeight > 0, newWidth != width || newHeight != height else { return }
        let sx = Double(newWidth) / Double(width), sy = Double(newHeight) / Double(height)
        func clamp(_ v: Double, _ limit: Int) -> Double { min(max(0, v), Double(limit) - 1) }
        if let x { self.x = clamp(x * sx, newWidth) }
        if let y { self.y = clamp(y * sy, newHeight) }
        if let start = dragStart {
            dragStart = CGPoint(x: clamp(start.x * sx, newWidth), y: clamp(start.y * sy, newHeight))
        }
        width = newWidth; height = newHeight
    }

    // The listening surface has no remote tap targets. Only a navigation
    // request may leave it. Keep all text and touch input outside the app.
    public static func permitsCommand(_ command: [String:Any], outsideApp: Bool) -> Bool {
        if outsideApp || requestsHome(command) { return true }
        switch command["type"] as? String {
        case "computer.inspect", "computer.wait", "computer.sleep": return true
        default: return false
        }
    }

    public static func requestsHome(_ command: [String:Any]) -> Bool {
        guard command["modifiers"] == nil || (command["modifiers"] as? [Any])?.isEmpty == true else { return false }
        switch command["type"] as? String {
        case "computer.press": return (command["key"] as? String)?.lowercased() == "home"
        case "computer.hotkey":
            let keys = command["keys"] as? [String]
            guard keys == nil || keys?.count == 1 else { return false }
            let name = (command["name"] as? String ?? keys?.first ?? "").lowercased()
            return name == "home" || name == "show_desktop"
        default: return false
        }
    }

    // A desktop drag can span several server messages, including a long hold
    // without movement. Keep a physical contact down across those messages.
    public mutating func contact(_ command: [String:Any]) throws -> [PhoneInputEvent]? {
        let kind = command["type"] as? String
        let invalid = GlideError("Invalid touch sequence.")
        func point(_ x: Double?, _ y: Double?) throws -> CGPoint {
            guard let x, let y, (0...1).contains(x/Double(width)),
                  verticalBounds.contains(y/Double(height)) else { throw invalid }
            return CGPoint(x:x/Double(width),y:y/Double(height))
        }
        if dragStart == nil {
            if kind == "computer.release" { throw invalid }
            guard kind == "computer.drag" || kind == "computer.hold",
                  command["to"] == nil, command["x"] == nil, command["y"] == nil else { return nil }
            _ = try decode(command)
            let p = try point(x,y)
            return [.touch(x:p.x,y:p.y,phase:.began)]
        }
        switch kind {
        case "computer.move":
            let a = try point(x,y)
            _ = try decode(command)
            let b = try point(x,y)
            let count = min(12,max(1,Int(ceil(hypot(b.x-a.x,b.y-a.y)*22))))
            return (1...count).map { i in
                let f = Double(i)/Double(count)
                return .touch(x:a.x+(b.x-a.x)*f,y:a.y+(b.y-a.y)*f,phase:.moved)
            }
        case "computer.release":
            let p = try point(x,y)
            dragStart = nil
            return [.touch(x:p.x,y:p.y,phase:.ended)]
        case "computer.wait","computer.sleep","computer.inspect": return nil
        default: throw invalid
        }
    }

    private func swipe(_ from: CGPoint, _ to: CGPoint) throws -> PhoneAction {
        let action = PhoneAction.swipe(fromX:from.x/Double(width),fromY:from.y/Double(height),
            toX:to.x/Double(width),toY:to.y/Double(height),duration:0.35)
        guard action.inputValidationError == nil,
              min(from.y,to.y) >= Double(height)*verticalBounds.lowerBound,
              max(from.y,to.y) <= Double(height)*verticalBounds.upperBound else {
            throw GlideError("Swipe outside app area.")
        }
        return action
    }

    public mutating func decode(_ command: [String:Any]) throws -> PhoneAction? {
        let invalid = GlideError("Unsupported control request")
        func axis(_ value: Any?, _ previous: Double?, _ limit: Int) throws -> Double? {
            guard let value else { return previous }
            let axis = value as? [String:Any]
            var n = value as? Double ?? axis?["absolute"] as? Double
            if let delta = axis?["relative"] as? Double, let previous { n = previous + delta }
            guard let n, n.isFinite, n >= 0, n < Double(limit) else { throw invalid }
            return n
        }
        guard (command["modifiers"] as? [Any] ?? []).isEmpty else { throw invalid }
        switch command["type"] as? String {
        case "computer.move","computer.click":
            let a = try axis(command["x"],x,width)
            let b = try axis(command["y"],y,height)
            x = a; y = b
            if command["type"] as? String == "computer.move" { return nil }
            guard let a, let b, (command["button"] as? String ?? "left") == "left",
                  ((command["count"] ?? command["clicks"]) as? Int ?? 1) == 1,
                  verticalBounds.contains(b/Double(height)) else { throw invalid }
            return .tap(x:a/Double(width),y:b/Double(height))
        case "computer.drag","computer.hold":
            let button = (command["button"] ?? command["key"]) as? String
            guard button == "left" || (button == nil && command["type"] as? String == "computer.drag") else { throw invalid }
            let from = command["from"] as? [String:Any]
            guard let a = try axis(from?["x"],x,width), let b = try axis(from?["y"],y,height) else { throw invalid }
            let start = CGPoint(x:a,y:b)
            let end = command["to"] as? [String:Any] ?? command
            if end["x"] == nil && end["y"] == nil {
                dragStart = start; x = a; y = b
                return nil
            }
            dragStart = nil
            guard let c = try axis(end["x"],a,width), let d = try axis(end["y"],b,height) else { throw invalid }
            let action = try swipe(start,CGPoint(x:c,y:d))
            x = c; y = d
            return action
        case "computer.scroll":
            let dx = (command["dx"] ?? command["delta_x"]) as? Double ?? 0
            let vertical = (command["dy"] ?? command["delta_y"] ?? command["y"]) as? Double ?? 0
            if abs(dx) > abs(vertical) {
                let start = dx < 0 ? 0.8 : 0.2
                return .swipe(fromX:start,fromY:0.5,toX:1-start,toY:0.5,duration:0.35)
            }
            guard let dy = (command["dy"] ?? command["delta_y"] ?? command["y"]) as? Double, dy != 0 else { throw invalid }
            let start = dy < 0 ? 0.7 : 0.3
            return .swipe(fromX:0.5,fromY:start,toX:0.5,toY:1-start,duration:0.35)
        case "computer.hotkey":
            guard command["name"] as? String == "spotlight" else { throw invalid }
            // Spotlight gesture on the Home Screen.
            return .swipe(fromX:0.5,fromY:0.3,toX:0.5,toY:0.77,duration:0.3)
        case "computer.press":
            guard let value = command["character"] as? String, value.count == 1,
                  PhoneAction.typeText(value).inputValidationError == nil else { throw invalid }
            return .typeText(value)
        case "computer.text":
            let action = PhoneAction.typeText(command["text"] as? String ?? "")
            guard action.inputValidationError == nil else { throw invalid }
            return action
        case "computer.release":
            defer { dragStart = nil }
            guard let start = dragStart, let x, let y else { return nil }
            return try swipe(start,CGPoint(x:x,y:y))
        default: throw invalid
        }
    }
}

// Keep the session alive while the target app changes orientation, the
// input service reattaches, or the display waits for a fresh frame.
public enum GlideControlState: Equatable, Sendable {
    case disconnected, paused, ready

    public static func evaluate(sameDevice: Bool, channelOpen: Bool, background: Bool,
                         inputReady: Bool, freshFrame: Bool) -> Self {
        guard sameDevice, channelOpen else { return .disconnected }
        return background && inputReady && freshFrame ? .ready : .paused
    }
}

// A screenshot can still be in flight when a swipe ends. Require the prior
// capture to have arrived after lift, and allow the page animation to settle.
// Reject commands already queued against the old view, even in the same batch.
//
// Kairos: a rotation is fenced exactly like a navigation. Call
// `screenChanged(at:)` when the frame geometry changes; queued commands are
// rejected until a frame captured after the change has been published.
public struct NavigationFeedback: Sendable {
    public private(set) var pending: Date?
    private var publishedAt = -Double.infinity
    /// Increments for every navigation or geometry change.
    public private(set) var generation = 0

    public init() {}

    public mutating func began(at lift: Date) { pending = lift; generation += 1 }

    public mutating func screenChanged(at time: Date) { began(at: time) }

    public func ready(previous: Date, frame: Date) -> Bool {
        guard let pending else { return true }
        return previous > pending && frame > previous && frame.timeIntervalSince(pending) >= 0.35
    }

    public mutating func published(at time: Double) {
        guard pending != nil else { return }
        pending = nil
        publishedAt = time
    }

    public func accepts(arrival: Double, kind: String?) -> Bool {
        switch kind {
        case "computer.inspect", "computer.sleep", "computer.wait": return true
        default: return pending == nil && arrival >= publishedAt
        }
    }
}
