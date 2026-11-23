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
/// like a new installation. So the SDK also keeps a marker file
/// (`FileMarkerStore`, deleted with the app): when the marker is missing, the
/// stored id is replaced with a new UUID and `seq` restarts at 0. The file is
/// unprotected, so it reads correctly even before the first unlock.
///
/// The decision is still only made after a successful keychain read. When the
/// system says protected data is unavailable, or the keychain answers
/// "locked" (a background launch before the first unlock after a reboot),
/// `id()` and `nextSeq()` throw `SecureStoreError.unavailable` and write
/// nothing.
///
/// Installs from the 0.1.0 pre-release kept the marker in `UserDefaults`
/// (`legacyMarkerKey`); that one counts as present and is moved to the file.
final class Installation {
    static let keychainKey = "installation"
    static let legacyMarkerKey = "ai.apptor.push.installed"

    private struct Stored: Codable {
        var id: UUID
        var seq: Int64
    }

    /// One lock for every instance: they may share a store.
    private static let lock = NSLock()

    private static let log = Logger(subsystem: "ai.apptor.push", category: "installation")

    private let store: SecureStore
    private let marker: MarkerStore
    private let legacyDefaults: UserDefaults?
    private let protectedDataAvailable: () -> Bool?

    /// `protectedDataAvailable` answers nil when it cannot tell; the keychain
    /// read then decides.
    init(
        store: SecureStore,
        marker: MarkerStore,
        legacyDefaults: UserDefaults? = .standard,
        protectedDataAvailable: @escaping () -> Bool? = Installation.systemProtectedDataAvailable
    ) {
        self.store = store
        self.marker = marker
        self.legacyDefaults = legacyDefaults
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

    /// Resyncs to the backend's stored seq after a write `sent` whose answer
    /// did not match, but only while `sent` is still the newest seq issued:
    /// once a newer write exists, its own answer decides and this returns nil
    /// without touching the counter. Checked and set under the lock.
    ///
    /// - Answered above `sent` (stale): `max(local, answered) + 1`; never lower.
    /// - Answered below `sent` (an unverified seq beyond the backend's window
    ///   was refused): `answered + 1`, the one case where the counter goes down.
    func resyncSeq(answered: Int64, ifNewestIs sent: Int64) throws -> Int64? {
        Self.lock.lock(); defer { Self.lock.unlock() }
        var current = try load()
        guard current.seq == sent, answered != sent else { return nil }
        current.seq = answered > sent ? max(current.seq, answered) + 1 : max(answered, 0) + 1
        try save(current)
        return current.seq
    }

    /// Caller holds the lock.
    private func load() throws -> Stored {
        if protectedDataAvailable() == false { throw SecureStoreError.unavailable }
        // Throws while locked: nothing below runs, nothing is overwritten.
        let data = try store.data(for: Self.keychainKey)
        if markerPresent(), let data {
            if let stored = try? JSONDecoder().decode(Stored.self, from: data) { return stored }
            Self.log.error("installation keychain item unreadable, starting a new installation")
        }
        // Fresh install (no marker), or no item, or a corrupt item.
        let fresh = Stored(id: UUID(), seq: 0)
        try save(fresh)
        try marker.create()
        return fresh
    }

    /// The marker file, or the pre-release UserDefaults marker (moved to the
    /// file; if that fails it stays and still counts next time).
    private func markerPresent() -> Bool {
        if marker.exists() { return true }
        guard let legacyDefaults, legacyDefaults.bool(forKey: Self.legacyMarkerKey) else { return false }
        do {
            try marker.create()
            legacyDefaults.removeObject(forKey: Self.legacyMarkerKey)
        } catch {
            Self.log.error("installation marker not migrated: \(error.localizedDescription, privacy: .public)")
        }
        return true
    }

    private func save(_ stored: Stored) throws {
        try store.set(JSONEncoder().encode(stored), for: Self.keychainKey)
    }
}
