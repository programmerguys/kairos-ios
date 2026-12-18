// Derived from cell-use / skydive-ios (Sources/.../CellUseTunnelController.swift @ ce85dbd4), Apache-2.0.
// Copyright 2026 Raynan Wuyep and cell-use contributors. See Licenses/cell-use-NOTICE.txt.
// Modified for Kairos (2026-12-19): added real-time stage reporting, bounded NetworkExtension
// preference timeouts, exact NSError/fetchLastDisconnectError propagation, and os.Logger tracing.

#if os(iOS)
import Foundation
@preconcurrency import NetworkExtension
import os

/// Host-app controller. Retain one instance per embedded provider identifier.
/// Starting the VPN does not establish pairing or a developer-service session.
@MainActor
public final class CellUseTunnelController {
    private static let logger = Logger(subsystem: "io.haipro.kairos", category: "Tunnel")

    public let providerBundleIdentifier: String
    public var onStageChange: (@MainActor (TunnelProgressStage) -> Void)?
    private var manager: NETunnelProviderManager?
    private var busy = false
    private var cancelled = false

    public init(providerBundleIdentifier: String) {
        self.providerBundleIdentifier = providerBundleIdentifier
    }

    public var status: NEVPNStatus { manager?.connection.status ?? .invalid }

    /// Saves the profile (iOS can ask for consent), starts it, and waits for connected.
    /// Every NetworkExtension call has a bounded timeout and surfaces exact NSError domain/code.
    public func connect(configuration: TunnelConfiguration = .standard,
                        displayName: String = "Kairos 本机回环") async throws {
        guard !busy else { throw TunnelError.operationInProgress }
        guard !providerBundleIdentifier.isEmpty else { throw TunnelError.invalidConfiguration }
        busy = true
        cancelled = false
        defer { busy = false }

        emit(.loadingPreferences)
        Self.logger.notice("connect: loadAllFromPreferences bundleID=\(self.providerBundleIdentifier, privacy: .public)")
        let savedBox: UncheckedSendable<[NETunnelProviderManager]> = try await runNE(
            stage: "loadAllFromPreferences",
            timeoutSeconds: 15
        ) { finish in
            NETunnelProviderManager.loadAllFromPreferences { managers, error in
                if let error {
                    finish(.failure(error))
                } else {
                    finish(.success(UncheckedSendable(managers ?? [])))
                }
            }
        }
        let saved = savedBox.value
        try checkCancellation()

        let matches = saved.filter {
            ($0.protocolConfiguration as? NETunnelProviderProtocol)?.providerBundleIdentifier
                == providerBundleIdentifier
        }
        Self.logger.notice("connect: loaded=\(saved.count, privacy: .public) matches=\(matches.count, privacy: .public)")
        if matches.count > 1 {
            Self.logger.warning("connect: found \(matches.count, privacy: .public) matching VPN profiles; reusing first")
        }
        let manager = matches.first ?? NETunnelProviderManager()
        self.manager = manager
        let existing = manager.protocolConfiguration as? NETunnelProviderProtocol
        let existingConfiguration = try? TunnelConfiguration(providerValues: existing?.providerConfiguration)

        // A previous connection can still be stopping when the host retries.
        // Wait for that same profile rather than asking the user to retry again.
        if manager.connection.status == .disconnecting {
            emit(.waitingDisconnect)
            let deadline = ContinuousClock.now.advanced(by: .seconds(15))
            while manager.connection.status == .disconnecting {
                try checkCancellation()
                guard ContinuousClock.now < deadline else { throw TunnelError.connectionTimedOut }
                try await Task.sleep(for: .milliseconds(150))
            }
        }
        let state = manager.connection.status
        Self.logger.notice("connect: existing status=\(state.rawValue, privacy: .public)")
        if state == .connected || state == .connecting || state == .reasserting {
            guard existingConfiguration == configuration else { throw TunnelError.configurationInUse }
            emit(.waitingForConnected)
            try await waitUntilConnected(manager)
            emit(.connected)
            return
        }
        guard state != .disconnecting else { throw TunnelError.operationInProgress }

        let tunnel = NETunnelProviderProtocol()
        tunnel.providerBundleIdentifier = providerBundleIdentifier
        tunnel.serverAddress = configuration.deviceAddress
        tunnel.providerConfiguration = configuration.providerValues
        tunnel.disconnectOnSleep = false
        manager.protocolConfiguration = tunnel
        manager.localizedDescription = displayName
        manager.isEnabled = true
        manager.isOnDemandEnabled = false

        emit(.savingPreferences)
        Self.logger.notice("connect: saveToPreferences displayName=\(displayName, privacy: .public)")
        // Allow 90s for user to interact with iOS VPN consent prompt + Face ID/passcode.
        let _: UncheckedSendable<Void> = try await runNE(stage: "saveToPreferences", timeoutSeconds: 90) { finish in
            manager.saveToPreferences { error in
                if let error {
                    finish(.failure(error))
                } else {
                    finish(.success(UncheckedSendable(())))
                }
            }
        }
        try checkCancellation()

        emit(.reloadingPreferences)
        Self.logger.notice("connect: loadFromPreferences")
        let _: UncheckedSendable<Void> = try await runNE(stage: "loadFromPreferences", timeoutSeconds: 15) { finish in
            manager.loadFromPreferences { error in
                if let error {
                    finish(.failure(error))
                } else {
                    finish(.success(UncheckedSendable(())))
                }
            }
        }
        try checkCancellation()

        emit(.startingTunnel)
        Self.logger.notice("connect: startVPNTunnel status=\(manager.connection.status.rawValue, privacy: .public)")
        do {
            try manager.connection.startVPNTunnel()
        } catch {
            let ns = error as NSError
            Self.logger.error("connect: startVPNTunnel threw \(ns.domain, privacy: .public) (\(ns.code, privacy: .public)): \(ns.localizedDescription, privacy: .public)")
            throw TunnelError.systemError(
                stage: "startVPNTunnel",
                domain: ns.domain,
                code: ns.code,
                description: ns.localizedDescription
            )
        }

        emit(.waitingForConnected)
        do {
            try await waitUntilConnected(manager)
            emit(.connected)
            Self.logger.notice("connect: tunnel connected")
        } catch {
            manager.connection.stopVPNTunnel()
            throw error
        }
    }

    /// Stops only the profile selected by this controller, including pending startup.
    public func disconnect() {
        cancelled = true
        manager?.connection.stopVPNTunnel()
    }

    private func emit(_ stage: TunnelProgressStage) {
        onStageChange?(stage)
    }

    private func checkCancellation() throws {
        try Task.checkCancellation()
        if cancelled { throw CancellationError() }
    }

    private func waitUntilConnected(_ manager: NETunnelProviderManager) async throws {
        let clock = ContinuousClock()
        let deadline = clock.now.advanced(by: .seconds(15))
        var sawStarting = false
        while clock.now < deadline {
            try checkCancellation()
            switch manager.connection.status {
            case .connected:
                return
            case .connecting, .reasserting:
                sawStarting = true
            case .invalid, .disconnecting:
                if let disconnectError = await fetchLastDisconnectError(manager) {
                    throw disconnectError
                }
                throw TunnelError.connectionStopped
            case .disconnected:
                if sawStarting {
                    if let disconnectError = await fetchLastDisconnectError(manager) {
                        throw disconnectError
                    }
                    throw TunnelError.connectionStopped
                }
            @unknown default:
                throw TunnelError.connectionStopped
            }
            try await Task.sleep(for: .milliseconds(150))
        }
        if let disconnectError = await fetchLastDisconnectError(manager) {
            throw disconnectError
        }
        throw TunnelError.connectionTimedOut
    }

    private func fetchLastDisconnectError(_ manager: NETunnelProviderManager) async -> TunnelError? {
        let box: UncheckedSendable<Error?>? = try? await runNE(
            stage: "fetchLastDisconnectError",
            timeoutSeconds: 2
        ) { finish in
            manager.connection.fetchLastDisconnectError { error in
                finish(.success(UncheckedSendable(error)))
            }
        }
        guard let error = box?.value else { return nil }
        let ns = error as NSError
        Self.logger.error("connect: lastDisconnectError \(ns.domain, privacy: .public) (\(ns.code, privacy: .public)): \(ns.localizedDescription, privacy: .public)")
        return TunnelError.systemError(
            stage: "tunnelDisconnect",
            domain: ns.domain,
            code: ns.code,
            description: ns.localizedDescription
        )
    }

    private func runNE<T: Sendable>(
        stage: String,
        timeoutSeconds: Double,
        operation: @escaping (@escaping @Sendable (Result<T, Error>) -> Void) -> Void
    ) async throws -> T {
        try await withCheckedThrowingContinuation { continuation in
            let gate = ContinuationGate(stage: stage, continuation: continuation)
            DispatchQueue.global(qos: .userInitiated).asyncAfter(deadline: .now() + timeoutSeconds) {
                gate.timeout()
            }
            operation { result in
                gate.finish(result)
            }
        }
    }
}

private struct UncheckedSendable<Value>: @unchecked Sendable {
    let value: Value
    init(_ value: Value) { self.value = value }
}

private final class ContinuationGate<T: Sendable>: @unchecked Sendable {
    private let lock = NSLock()
    private let stage: String
    private var continuation: CheckedContinuation<T, Error>?

    init(stage: String, continuation: CheckedContinuation<T, Error>) {
        self.stage = stage
        self.continuation = continuation
    }

    func finish(_ result: Result<T, Error>) {
        let cont: CheckedContinuation<T, Error>? = lock.withLock {
            let c = continuation
            continuation = nil
            return c
        }
        guard let cont else { return }
        switch result {
        case .success(let value):
            cont.resume(returning: value)
        case .failure(let error):
            if error is TunnelError || error is CancellationError {
                cont.resume(throwing: error)
            } else {
                let ns = error as NSError
                cont.resume(throwing: TunnelError.systemError(
                    stage: stage,
                    domain: ns.domain,
                    code: ns.code,
                    description: ns.localizedDescription
                ))
            }
        }
    }

    func timeout() {
        let cont: CheckedContinuation<T, Error>? = lock.withLock {
            let c = continuation
            continuation = nil
            return c
        }
        cont?.resume(throwing: TunnelError.stageTimedOut(stage: stage))
    }
}
#endif
