import Foundation

/// Logical secret identifiers injected through a Keychain-backed provider.
/// Never hardcode API keys or read credential files directly from packages.
public enum KairosSecretKey: String, Sendable, CaseIterable, Codable {
    case chatgptSkydiveToken = "kairos.brain.chatgpt_skydive.token"
    case dashscopeAPIKey = "kairos.brain.qwen_omni.api_key"
    case geminiAPIKey = "kairos.brain.gemini_live.api_key"
    case localQwenVLAPIKey = "kairos.brain.local_qwen_vl.api_key"
}

/// Protocol implemented by the host app's Keychain wrapper to supply credentials at runtime.
public protocol KeychainSecretProvider: Sendable {
    func secret(for key: KairosSecretKey) throws -> String?
}

/// Simple in-memory secret provider for unit tests and local previews.
public final class InMemorySecretProvider: KeychainSecretProvider, @unchecked Sendable {
    private let lock = NSLock()
    private var storage: [KairosSecretKey: String]

    public init(_ initial: [KairosSecretKey: String] = [:]) {
        self.storage = initial
    }

    public func set(_ value: String?, for key: KairosSecretKey) {
        lock.withLock {
            storage[key] = value
        }
    }

    public func secret(for key: KairosSecretKey) throws -> String? {
        lock.withLock { storage[key] }
    }
}
