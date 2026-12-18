import Foundation
import KairosBrain
import KairosSpeech
import Security

/// The one place Kairos keeps provider credentials: the iOS Keychain, this device only,
/// readable after first unlock (so a locked phone can still finish a running task).
/// Nothing is hardcoded and nothing is mirrored into UserDefaults, logs or diagnostics.
final class KeychainSecretStore: KeychainSecretProvider, SpeechSecretProvider, @unchecked Sendable {
    /// A credential slot shown in the drawer. `account` is the Keychain account name.
    struct Slot: Sendable {
        let id: String
        let providerName: String
        let placeholder: String
        let account: String
    }

    static let fishAudioAccount = "kairos.speech.fish_audio.api_key"

    /// ChatGPT Skydive has no slot: it signs in with a ChatGPT account (OAuth, see ChatGPTAccount).
    static let slots: [Slot] = [
        Slot(id: "dashscope", providerName: "阿里云 DashScope (Qwen3.8-Omni)", placeholder: "sk-...",
             account: KairosSecretKey.dashscopeAPIKey.rawValue),
        Slot(id: "gemini", providerName: "Google Gemini Live", placeholder: "AIza...",
             account: KairosSecretKey.geminiAPIKey.rawValue),
        Slot(id: "local_qwen", providerName: "Mac mini 本地推理（可选）", placeholder: "可留空",
             account: KairosSecretKey.localQwenVLAPIKey.rawValue),
        Slot(id: "fish_audio", providerName: "Fish Audio TTS", placeholder: "fa-...",
             account: fishAudioAccount),
    ]

    private let service: String

    init(service: String = "io.haipro.kairos.secrets") {
        self.service = service
    }

    // MARK: Provider conformances

    func secret(for key: KairosSecretKey) throws -> String? { try read(account: key.rawValue) }
    func fishAudioAPIKey() throws -> String? { try read(account: Self.fishAudioAccount) }

    // MARK: Slot API used by the coordinator

    func value(forSlot id: String) -> String? {
        guard let slot = Self.slots.first(where: { $0.id == id }) else { return nil }
        return try? read(account: slot.account)
    }

    func save(_ value: String, forSlot id: String) throws {
        guard let slot = Self.slots.first(where: { $0.id == id }) else { throw KeychainError.unknownSlot(id) }
        try write(value, account: slot.account)
    }

    func delete(slot id: String) throws {
        guard let slot = Self.slots.first(where: { $0.id == id }) else { throw KeychainError.unknownSlot(id) }
        let status = SecItemDelete(baseQuery(account: slot.account) as CFDictionary)
        guard status == errSecSuccess || status == errSecItemNotFound else { throw KeychainError.status(status) }
    }

    /// "sk-a••••••9F" style preview. Never more than 4 + 3 characters of the secret.
    static func mask(_ value: String) -> String {
        guard value.count > 8 else { return String(repeating: "•", count: 6) }
        return "\(value.prefix(4))••••••\(value.suffix(3))"
    }

    // MARK: Keychain plumbing

    enum KeychainError: Error, LocalizedError {
        case status(OSStatus)
        case unknownSlot(String)
        var errorDescription: String? {
            switch self {
            case .status(let s): "Keychain 错误 \(s)"
            case .unknownSlot(let id): "未知密钥槽 \(id)"
            }
        }
    }

    private func baseQuery(account: String) -> [String: Any] {
        [kSecClass as String: kSecClassGenericPassword,
         kSecAttrService as String: service,
         kSecAttrAccount as String: account]
    }

    private func read(account: String) throws -> String? {
        var query = baseQuery(account: account)
        query[kSecReturnData as String] = true
        query[kSecMatchLimit as String] = kSecMatchLimitOne
        var item: CFTypeRef?
        let status = SecItemCopyMatching(query as CFDictionary, &item)
        if status == errSecItemNotFound { return nil }
        guard status == errSecSuccess, let data = item as? Data else { throw KeychainError.status(status) }
        let value = String(data: data, encoding: .utf8)
        return value?.isEmpty == false ? value : nil
    }

    private func write(_ value: String, account: String) throws {
        let data = Data(value.utf8)
        let attributes: [String: Any] = [
            kSecValueData as String: data,
            kSecAttrAccessible as String: kSecAttrAccessibleAfterFirstUnlockThisDeviceOnly,
        ]
        var status = SecItemUpdate(baseQuery(account: account) as CFDictionary, attributes as CFDictionary)
        if status == errSecItemNotFound {
            var add = baseQuery(account: account)
            add.merge(attributes) { _, new in new }
            status = SecItemAdd(add as CFDictionary, nil)
        }
        guard status == errSecSuccess else { throw KeychainError.status(status) }
    }
}
