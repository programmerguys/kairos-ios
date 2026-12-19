import ActivityKit
import Foundation
import KairosBrain

/// Owns the one Kairos Live Activity: starts it with the session, mirrors every phase change
/// (including each second of the 3-second high-risk countdown) into the Dynamic Island, and ends it
/// with the session. The island's Stop / Cancel buttons post `.kairosStopRequested` /
/// `.kairosCancelRequested` from `Shared/KairosIntents.swift`; the coordinator observes those.
@MainActor
final class KairosLiveActivityController {
    private var activity: Activity<KairosActivityAttributes>?
    private var lastState: KairosActivityAttributes.ContentState?

    var isAvailable: Bool { ActivityAuthorizationInfo().areActivitiesEnabled }

    func start(_ state: KairosActivityAttributes.ContentState) {
        guard activity == nil, isAvailable else { return update(state) }
        do {
            activity = try Activity.request(attributes: KairosActivityAttributes(),
                                            content: .init(state: state, staleDate: nil),
                                            pushType: nil)
            lastState = state
        } catch {
            activity = nil // Live Activities off or unsupported: the in-app UI still shows everything.
        }
    }

    func update(
        _ state: KairosActivityAttributes.ContentState,
        alert: AlertConfiguration? = nil,
        relevanceScore: Double = 60
    ) {
        guard let activity else { return }
        if alert == nil && state == lastState { return }
        lastState = state
        let id = activity.id
        let content = ActivityContent(state: state, staleDate: nil, relevanceScore: relevanceScore)
        Task.detached {
            await Self.live(id)?.update(content, alertConfiguration: alert)
        }
    }

    /// Pushes a screen-text annotation (`computer.label`, `computer.label.updated`, `computer.ink`)
    /// to the Dynamic Island, attaching an `AlertConfiguration` top banner for replies/done/help
    /// so the user receives complete feedback even while inside a third-party app.
    func pushAnnotation(
        text: String,
        kind: LiveAnnotationKind,
        phase: KairosSessionPhase,
        brainName: String
    ) {
        let clipped = Self.clipUTF8(text, maxBytes: 240)
        guard !clipped.isEmpty else { return }
        var state = Self.contentState(for: phase, brainName: brainName, heard: clipped)
        let alert: AlertConfiguration?
        let score: Double
        switch kind {
        case .label:
            state.label = Self.clipUTF8(clipped, maxBytes: 48)
            alert = nil
            score = 60
        case .reply:
            state.label = "Kairos 回复"
            alert = AlertConfiguration(title: "Kairos", body: "\(clipped)", sound: .default)
            score = 100
        case .done:
            state.label = "Kairos 已完成"
            alert = AlertConfiguration(title: "Kairos · 已完成", body: "\(clipped)", sound: .default)
            score = 100
        case .help:
            state.label = "Kairos 需要协助"
            alert = AlertConfiguration(title: "Kairos 需要协助", body: "\(clipped)", sound: .default)
            score = 100
        }
        if activity == nil {
            start(state)
        }
        update(state, alert: alert, relevanceScore: score)
    }

    private static func clipUTF8(_ value: String, maxBytes: Int) -> String {
        let compact = value.split(whereSeparator: { $0.isWhitespace }).joined(separator: " ")
        guard compact.utf8.count > maxBytes else { return compact }
        var result = ""
        for ch in compact {
            if result.utf8.count + ch.utf8.count > maxBytes - 3 { break }
            result.append(ch)
        }
        return result + "…"
    }

    func end(_ final: KairosActivityAttributes.ContentState? = nil) {
        self.activity = nil
        lastState = nil
        let content = final.map { ActivityContent(state: $0, staleDate: nil) }
        Task.detached {
            for active in Activity<KairosActivityAttributes>.activities {
                await active.end(content, dismissalPolicy: .immediate)
            }
        }
    }

    /// Cleans up any Live Activities left behind by a prior force-quit or crash.
    func endAllStaleActivities() {
        activity = nil
        lastState = nil
        Task.detached {
            for active in Activity<KairosActivityAttributes>.activities {
                await active.end(nil, dismissalPolicy: .immediate)
            }
        }
    }

    /// Synchronously (with bounded timeout) ends every active Live Activity during
    /// `applicationWillTerminate` so the Dynamic Island never lingers after the user swipes Kairos away.
    func endAllImmediatelyForTermination(maxWaitSeconds: TimeInterval = 0.8) {
        activity = nil
        lastState = nil
        let activeCount = Activity<KairosActivityAttributes>.activities.count
        guard activeCount > 0 else { return }
        let semaphore = DispatchSemaphore(value: 0)
        Task.detached(priority: .userInitiated) {
            for active in Activity<KairosActivityAttributes>.activities {
                await active.end(nil, dismissalPolicy: .immediate)
            }
            semaphore.signal()
        }
        _ = semaphore.wait(timeout: .now() + maxWaitSeconds)
    }

    /// `Activity` is not Sendable; look it up again on the task that awaits it.
    private nonisolated static func live(_ id: String) -> Activity<KairosActivityAttributes>? {
        Activity<KairosActivityAttributes>.activities.first { $0.id == id }
    }

    /// Maps the app's session phase onto the island's compact state.
    static func contentState(for phase: KairosSessionPhase, brainName: String, heard: String) -> KairosActivityAttributes.ContentState {
        switch phase {
        case .idle: .init(phase: .done, brainName: brainName, label: "已结束", heard: heard)
        case .listening: .init(phase: .listening, brainName: brainName, label: "聆听中", heard: heard)
        case .thinking: .init(phase: .thinking, brainName: brainName, label: "思考中", heard: heard)
        case .acting(let summary): .init(phase: .acting, brainName: brainName, label: summary.isEmpty ? "执行中" : summary, heard: heard)
        case .confirming(let summary, let countdown):
            .init(phase: .confirming, brainName: brainName, label: "即将执行高危操作", heard: summary, countdown: countdown)
        case .paused: .init(phase: .paused, brainName: brainName, label: "已暂停", heard: heard)
        case .error(let message): .init(phase: .error, brainName: brainName, label: "出错了", heard: message)
        }
    }
}
