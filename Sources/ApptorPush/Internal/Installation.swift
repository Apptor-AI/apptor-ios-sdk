import Foundation

/// The installation id and the per-installation write counter `seq`, kept
/// together in one keychain item so they are always read and written as a
/// pair. The backend orders device writes by `seq` alone, so it must only
/// ever go up for a given id.
///
/// The keychain survives an app reinstall on iOS, but a reinstall must look
/// like a new installation. So the SDK also keeps a marker in the app's own
/// `UserDefaults` (deleted with the app): when the marker is missing, the
/// stored id is replaced with a new UUID and `seq` restarts at 0.
final class Installation {
    static let keychainKey = "installation"
    static let markerKey = "ai.apptor.push.installed"

    private struct Stored: Codable {
        var id: UUID
        var seq: Int64
    }

    /// One lock for every instance: they may share a store.
    private static let lock = NSLock()

    private let store: SecureStore
    private let defaults: UserDefaults

    init(store: SecureStore, defaults: UserDefaults = .standard) {
        self.store = store
        self.defaults = defaults
    }

    func id() throws -> UUID {
        Self.lock.lock(); defer { Self.lock.unlock() }
        return try load().id
    }

    /// Increments `seq`, persists it, and returns the new value (1 first).
    func nextSeq() throws -> Int64 {
        Self.lock.lock(); defer { Self.lock.unlock() }
        var stored = try load()
        stored.seq += 1
        try save(stored)
        return stored.seq
    }

    /// Caller holds the lock.
    private func load() throws -> Stored {
        if defaults.bool(forKey: Self.markerKey),
           let data = try store.data(for: Self.keychainKey),
           let stored = try? JSONDecoder().decode(Stored.self, from: data) {
            return stored
        }
        // Fresh install, or the keychain item is gone or unreadable.
        let fresh = Stored(id: UUID(), seq: 0)
        try save(fresh)
        defaults.set(true, forKey: Self.markerKey)
        return fresh
    }

    private func save(_ stored: Stored) throws {
        try store.set(JSONEncoder().encode(stored), for: Self.keychainKey)
    }
}
