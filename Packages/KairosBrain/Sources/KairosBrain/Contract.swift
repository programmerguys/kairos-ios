// Derived from Stardive (github.com/DanielOu1208/stardive @ 815b8255), Apache-2.0. Copyright 2026 Daniel Ou.
// Modified for Kairos: see THIRD_PARTY_NOTICES.md for the list of changes.

import Foundation

// MARK: - What the agent sees

/// A control the user can see on screen.
public struct ScreenElement: Sendable, Equatable, Codable {
    /// 1-based position in the list shown to the model. `Action.tap(element:)` refers to it.
    public var index: Int
    /// The accessibility type, such as "Button", "Key", "TextField" or "Cell".
    public var kind: String
    public var label: String
    /// The accessibility identifier; empty when the element has none.
    public var identifier: String
    /// Frame in points, origin at the top left of the screen.
    public var x: Double
    public var y: Double
    public var width: Double
    public var height: Double

    public var centerX: Double { x + width / 2 }
    public var centerY: Double { y + height / 2 }

    public init(
        index: Int,
        kind: String,
        label: String,
        identifier: String = "",
        x: Double,
        y: Double,
        width: Double,
        height: Double
    ) {
        self.index = index
        self.kind = kind
        self.label = label
        self.identifier = identifier
        self.x = x
        self.y = y
        self.width = width
        self.height = height
    }
}

/// One look at the screen.
public struct Observation: Sendable, Equatable {
    /// A JPEG of the whole screen, or nil when no image was requested.
    public var jpeg: Data?
    /// Screen size in points. Tap coordinates use this space.
    public var width: Double
    public var height: Double
    /// Visible elements, numbered from 1 in list order.
    public var elements: [ScreenElement]
    /// Bundle identifier of the app in front; empty when unknown.
    public var appBundleID: String
    public var keyboardVisible: Bool
    public var capturedAt: Date

    public init(
        jpeg: Data?,
        width: Double,
        height: Double,
        elements: [ScreenElement],
        appBundleID: String = "",
        keyboardVisible: Bool = false,
        capturedAt: Date = Date()
    ) {
        self.jpeg = jpeg
        self.width = width
        self.height = height
        self.elements = elements
        self.appBundleID = appBundleID
        self.keyboardVisible = keyboardVisible
        self.capturedAt = capturedAt
    }

    public func element(_ index: Int) -> ScreenElement? {
        elements.first { $0.index == index }
    }
}

// MARK: - What the agent does

public enum SwipeDirection: String, Sendable, Codable, CaseIterable {
    case up, down, left, right
}

/// Non-printable editing and navigation keys mapped directly to USB HID usages (`NativeKeyboardMap`).
public enum SpecialKey: String, Sendable, Codable, CaseIterable {
    case backspace
    case delete
    case escape
    case tab
    case space
    case up
    case down
    case left
    case right
}

/// One step decided by a model.
public enum Action: Sendable, Equatable {
    case tap(element: Int)
    case tapPoint(x: Double, y: Double)
    case doubleTapPoint(x: Double, y: Double)
    case longPressPoint(x: Double, y: Double, duration: Double)
    case drag(fromX: Double, fromY: Double, toX: Double, toY: Double, duration: Double)
    case type(text: String)
    case enter
    case key(SpecialKey)
    case swipe(SwipeDirection)
    case home
    case open(app: String)
    case wait(seconds: Double)
    case confirm(what: String)
    case say(text: String)
    case done(summary: String)

    /// Whether a `PhoneControl` performs this action. `confirm`, `say` and `done` are handled by the loop.
    public var touchesPhone: Bool {
        switch self {
        case .confirm, .say, .done: false
        default: true
        }
    }

    /// Whether this is a tap on an element or at a point.
    public var isTap: Bool {
        switch self {
        case .tap, .tapPoint: true
        default: false
        }
    }
}

/// The phone's eyes and hands.
public protocol PhoneControl: Sendable {
    func observe(includeImage: Bool) async throws -> Observation
    func perform(_ action: Action, decidedFrom observation: Observation) async throws
    func perform(taps: [Action], decidedFrom observation: Observation) async throws
}

public extension PhoneControl {
    func perform(taps: [Action], decidedFrom observation: Observation) async throws {
        for tap in taps { try await perform(tap, decidedFrom: observation) }
    }
}

// MARK: - The model

/// An action already performed for the current instruction, and how it went.
public struct CompletedStep: Sendable, Equatable {
    public var action: Action
    public var target: String
    public var outcome: String

    public init(action: Action, target: String = "", outcome: String = "ok") {
        self.action = action
        self.target = target
        self.outcome = outcome
    }
}

public struct ModelRequest: Sendable {
    public var instruction: String
    public var observation: Observation
    public var history: [CompletedStep]
    public var sentenceUnfinished: Bool

    public init(
        instruction: String,
        observation: Observation,
        history: [CompletedStep] = [],
        sentenceUnfinished: Bool = false
    ) {
        self.instruction = instruction
        self.observation = observation
        self.history = history
        self.sentenceUnfinished = sentenceUnfinished
    }
}

public struct ModelTiming: Sendable, Equatable {
    public var firstTokenMs: Double
    public var firstActionMs: Double
    public var totalMs: Double
    public var promptTokens: Int
    public var completionTokens: Int

    public init(
        firstTokenMs: Double,
        firstActionMs: Double,
        totalMs: Double,
        promptTokens: Int = 0,
        completionTokens: Int = 0
    ) {
        self.firstTokenMs = firstTokenMs
        self.firstActionMs = firstActionMs
        self.totalMs = totalMs
        self.promptTokens = promptTokens
        self.completionTokens = completionTokens
    }
}

public enum ModelEvent: Sendable, Equatable {
    case action(Action)
    case finished(ModelTiming)
}

/// Recoverable action failure that should be reported back to the model without terminating the loop.
public struct RecoverableActionError: Error, LocalizedError, Sendable, Equatable {
    public let code: String
    public let message: String

    public init(code: String, message: String) {
        self.code = code
        self.message = message
    }

    public var errorDescription: String? { message }
}

/// A model that turns one look at the screen into the next actions.
public protocol ActionModel: Sendable {
    var name: String { get }
    func actions(for request: ModelRequest) -> AsyncThrowingStream<ModelEvent, Error>
    func recordActionOutcome(_ action: Action, succeeded: Bool, errorCode: String?) async
}

public extension ActionModel {
    func recordActionOutcome(_ action: Action, succeeded: Bool, errorCode: String?) async {}
}

// MARK: - Speech

public enum SpeechEvent: Sendable, Equatable {
    case partial(String)
    case utterance(String)
    case failed(String)
}

/// Streaming speech recognition fed with microphone audio.
public protocol SpeechRecognizing: AnyObject, Sendable {
    var events: AsyncStream<SpeechEvent> { get }
    func start(sampleRate: Double) async throws
    func append(pcm16 audio: Data)
    func stop() async
}

// MARK: - What the user is shown

public enum AgentPhase: String, Sendable, Codable {
    case listening, thinking, acting, confirming, done, error
}

/// What the Dynamic Island / live UI should show.
public struct AgentStatus: Sendable, Equatable {
    public var phase: AgentPhase
    public var label: String
    public var detail: String
    public var countdown: Double?

    public init(phase: AgentPhase, label: String, detail: String = "", countdown: Double? = nil) {
        self.phase = phase
        self.label = label
        self.detail = detail
        self.countdown = countdown
    }
}
