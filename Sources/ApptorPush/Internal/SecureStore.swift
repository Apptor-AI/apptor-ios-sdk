import Foundation
import Security

/// Small key/value storage for secrets that must never be backed up.
/// The keychain in the app; an in-memory store in tests.
protocol SecureStore: AnyObject {
    func data(for key: String) throws -> Data?
    func set(_ data: Data, for key: String) throws
    func remove(_ key: String) throws
}

enum SecureStoreError: Error, Equatable {
    /// The store cannot be read right now (the keychain before the first
    /// unlock after a reboot). Try again later; never treat it as empty.
    case unavailable
}

struct KeychainError: Error, Equatable {
    let status: OSStatus
}

/// Generic-password items, `kSecAttrAccessibleAfterFirstUnlockThisDeviceOnly`
/// (readable in the background after the first unlock, never copied to a
/// backup or another device). With an App Group configured the items live in
/// that keychain access group so the notification service extension can read
/// them too.
final class KeychainStore: SecureStore {
    static let defaultService = "ai.apptor.push"

    private let service: String
    private let accessGroup: String?

    init(service: String = KeychainStore.defaultService, accessGroup: String?) {
        self.service = service
        self.accessGroup = accessGroup
    }

    private func query(_ key: String) -> [String: Any] {
        var query: [String: Any] = [
            kSecClass as String: kSecClassGenericPassword,
            kSecAttrService as String: service,
            kSecAttrAccount as String: key,
            // iOS always uses it; on macOS it selects the same keychain
            // instead of the legacy file-based one.
            kSecUseDataProtectionKeychain as String: true,
        ]
        if let accessGroup { query[kSecAttrAccessGroup as String] = accessGroup }
        return query
    }

    func data(for key: String) throws -> Data? {
        var q = query(key)
        q[kSecReturnData as String] = true
        q[kSecMatchLimit as String] = kSecMatchLimitOne
        var result: CFTypeRef?
        let status = SecItemCopyMatching(q as CFDictionary, &result)
        switch status {
        case errSecSuccess: return result as? Data
        case errSecItemNotFound: return nil
        default: throw Self.error(status)
        }
    }

    func set(_ data: Data, for key: String) throws {
        let update: [String: Any] = [
            kSecValueData as String: data,
            kSecAttrAccessible as String: kSecAttrAccessibleAfterFirstUnlockThisDeviceOnly,
        ]
        let status = SecItemUpdate(query(key) as CFDictionary, update as CFDictionary)
        if status == errSecSuccess { return }
        guard status == errSecItemNotFound else { throw Self.error(status) }
        var add = query(key)
        add.merge(update) { $1 }
        let added = SecItemAdd(add as CFDictionary, nil)
        guard added == errSecSuccess else { throw Self.error(added) }
    }

    func remove(_ key: String) throws {
        let status = SecItemDelete(query(key) as CFDictionary)
        guard status == errSecSuccess || status == errSecItemNotFound else {
            throw Self.error(status)
        }
    }

    /// errSecInteractionNotAllowed is the keychain before the first unlock.
    private static func error(_ status: OSStatus) -> Error {
        status == errSecInteractionNotAllowed ? SecureStoreError.unavailable : KeychainError(status: status)
    }

    /// Whether this process can write the keychain at all. A Mac test run
    /// without the keychain entitlement gets errSecMissingEntitlement (-34018).
    static func isUsable() -> Bool {
        let probe = KeychainStore(service: "ai.apptor.push.probe.\(UUID().uuidString)", accessGroup: nil)
        do {
            try probe.set(Data([1]), for: "probe")
            defer { try? probe.remove("probe") }
            return try probe.data(for: "probe") == Data([1])
        } catch {
            return false
        }
    }
}
