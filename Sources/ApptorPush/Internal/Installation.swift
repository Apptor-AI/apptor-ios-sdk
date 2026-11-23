import Foundation
import os
#if canImport(UIKit)
import UIKit
#endif

/// The installation id and the per-installation write counter `seq`, kept
/// together in one keychain item so they are always read and written as a
/// pair. The backend orders device writes by `seq` alone, so it must only
/// ever go up for a given id.
///
/// The keychain survives an app reinstall on iOS, but a reinstall must look
/// like a new installation. So the SDK also keeps a marker in the app's own
/// `UserDefaults` (deleted with the app): when the marker is missing, the
/// stored id is replaced with a new UUID and `seq` restarts at 0.
///
/// That decision is only made when it can be trusted. On a background launch
/// before the first unlock after a reboot, the keychain item and the
/// `UserDefaults` plist are both unreadable (both are "after first unlock"
/// data), so a missing marker means nothing then. So: when the system says
/// protected data is unavailable, or the keychain answers "locked", `id()`
/// and `nextSeq()` throw `SecureStoreError.unavailable` and write nothing.
/// Only after a successful keychain read is a missing marker a fresh install.
final class Installation {
    static let keychainKey = "installation"
    static let markerKey = "ai.apptor.push.installed"

    private struct Stored: Codable {
        var id: UUID
        var seq: Int64
    }

    /// One lock for every instance: they may share a store.
    private static let lock = NSLock()

    private static let log = Logger(subsystem: "ai.apptor.push", category: "installation")

    private let store: SecureStore
    private let defaults: UserDefaults
    private let protectedDataAvailable: () -> Bool?

    /// `protectedDataAvailable` answers nil when it cannot tell; the keychain
    /// read then decides.
    init(
        store: SecureStore,
        defaults: UserDefaults = .standard,
        protectedDataAvailable: @escaping () -> Bool? = Installation.systemProtectedDataAvailable
    ) {
        self.store = store
        self.defaults = defaults
        self.protectedDataAvailable = protectedDataAvailable
    }

    /// `UIApplication.isProtectedDataAvailable` on iOS, read on the main
    /// thread only (it is main-actor state); nil elsewhere.
    static func systemProtectedDataAvailable() -> Bool? {
        #if canImport(UIKit) && !os(watchOS)
        guard Thread.isMainThread else { return nil }
        return MainActor.assumeIsolated { UIApplication.shared.isProtectedDataAvailable }
        #else
        return nil
        #endif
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
        if protectedDataAvailable() == false { throw SecureStoreError.unavailable }
        // Throws while locked: nothing below runs, nothing is overwritten.
        let data = try store.data(for: Self.keychainKey)
        // The keychain was readable, so the defaults (same protection class)
        // are too, and the marker can be trusted.
        if defaults.bool(forKey: Self.markerKey), let data {
            if let stored = try? JSONDecoder().decode(Stored.self, from: data) { return stored }
            Self.log.error("installation keychain item unreadable, starting a new installation")
        }
        // Fresh install (marker never set), or no item, or a corrupt item.
        let fresh = Stored(id: UUID(), seq: 0)
        try save(fresh)
        defaults.set(true, forKey: Self.markerKey)
        return fresh
    }

    private func save(_ stored: Stored) throws {
        try store.set(JSONEncoder().encode(stored), for: Self.keychainKey)
    }
}
