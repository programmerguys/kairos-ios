// Derived from Stardive (github.com/DanielOu1208/stardive @ 815b8255), Apache-2.0. Copyright 2026 Daniel Ou.
// Modified for Kairos: see THIRD_PARTY_NOTICES.md for the list of changes.

import Foundation
import KairosBrain

/// One streamed model request that the loop can stop reading at any point.
struct ModelCall: Sendable {
    let events = ReplyEvents()
    private let reader: Task<Void, Never>

    init(model: any ActionModel, request: ModelRequest) {
        let events = events
        reader = Task {
            do {
                for try await event in model.actions(for: request) {
                    events.add(event)
                }
                events.end(.success(()))
            } catch {
                events.end(.failure(error))
            }
        }
    }

    func cancel() {
        reader.cancel()
    }
}

/// The events of one reply in the order they arrived, for a single reader that takes them one
/// at a time and can also see what has arrived already without waiting for it.
final class ReplyEvents: @unchecked Sendable {
    private let lock = NSLock()
    private var arrived: [ModelEvent] = []
    private var ending: Result<Void, Error>?
    private var waiter: CheckedContinuation<Void, Never>?
    private var readerCancelled = false

    func add(_ event: ModelEvent) {
        wake { arrived.append(event) }
    }

    func end(_ result: Result<Void, Error>) {
        wake { if ending == nil { ending = result } }
    }

    func next() async throws -> ModelEvent? {
        while true {
            let step: Result<ModelEvent?, Error>? = lock.withLock {
                if readerCancelled || Task.isCancelled { return .success(nil) }
                if !arrived.isEmpty { return .success(arrived.removeFirst()) }
                return ending.map { $0.map { nil } }
            }
            if let step { return try step.get() }
            await withTaskCancellationHandler {
                await withCheckedContinuation { (wake: CheckedContinuation<Void, Never>) in
                    let waits = lock.withLock {
                        if !arrived.isEmpty || ending != nil || readerCancelled { return false }
                        waiter = wake
                        return true
                    }
                    if !waits { wake.resume() }
                }
            } onCancel: {
                wake { readerCancelled = true }
            }
        }
    }

    func takeArrivedAction(where wanted: (Action) -> Bool) -> Action? {
        lock.withLock {
            guard case .action(let action)? = arrived.first, wanted(action) else { return nil }
            arrived.removeFirst()
            return action
        }
    }

    func waitForArrival(upTo seconds: TimeInterval) async {
        let deadline = Date().addingTimeInterval(seconds)
        while Date() < deadline, !Task.isCancelled {
            if lock.withLock({ !arrived.isEmpty || ending != nil }) { return }
            try? await Task.sleep(nanoseconds: 3_000_000)
        }
    }

    private func wake(after change: () -> Void) {
        let waiting: CheckedContinuation<Void, Never>? = lock.withLock {
            change()
            defer { waiter = nil }
            return waiter
        }
        waiting?.resume()
    }
}
