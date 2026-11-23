import Foundation
import Testing
@testable import ApptorPush

@Suite struct InstallationTests {
    let store = InMemorySecureStore()
    let defaults = TemporaryDefaults()
    let protectedData = ProtectedDataFlag(true)

    func installation() -> Installation {
        let flag = protectedData
        return Installation(store: store, defaults: defaults.defaults, protectedDataAvailable: { flag.value })
    }

    @Test func idIsStableAcrossCallsAndRestarts() throws {
        let first = try installation().id()
        #expect(try installation().id() == first)
        let again = installation()
        #expect(try again.id() == first)
        #expect(try again.id() == first)
    }

    @Test func idIsNewAfterTheKeychainItemIsDeleted() throws {
        let first = try installation().id()
        try store.remove(Installation.keychainKey)
        #expect(try installation().id() != first)
    }

    @Test func seqCountsUpAcrossRestarts() throws {
        #expect(try installation().nextSeq() == 1)
        #expect(try installation().nextSeq() == 2)
        #expect(try installation().nextSeq() == 3)
    }

    @Test func seqAndIdSurviveTogether() throws {
        let one = installation()
        let id = try one.id()
        _ = try one.nextSeq()
        _ = try one.nextSeq()
        let restarted = installation()
        #expect(try restarted.id() == id)
        #expect(try restarted.nextSeq() == 3)
    }

    /// iOS keeps keychain items across a reinstall; the missing UserDefaults
    /// marker is how the SDK tells a fresh install apart.
    @Test func freshInstallMarkerMissingReplacesIdAndResetsSeq() throws {
        let one = installation()
        let oldId = try one.id()
        _ = try one.nextSeq()
        _ = try one.nextSeq()

        defaults.defaults.removeObject(forKey: Installation.markerKey)

        let reinstalled = installation()
        let newId = try reinstalled.id()
        #expect(newId != oldId)
        #expect(try reinstalled.nextSeq() == 1)
        #expect(try installation().id() == newId)
    }

    /// Background launch before the first unlock after a reboot: the keychain
    /// answers "locked". The id must be kept, never regenerated.
    @Test func lockedKeychainThrowsAndKeepsTheId() throws {
        let id = try installation().id()
        _ = try installation().nextSeq()
        let before = store.peek(Installation.keychainKey)

        store.locked = true
        let locked = installation()
        #expect(throws: SecureStoreError.unavailable) { try locked.id() }
        #expect(throws: SecureStoreError.unavailable) { try locked.nextSeq() }
        #expect(store.peek(Installation.keychainKey) == before)

        store.locked = false
        #expect(try installation().id() == id)
        #expect(try installation().nextSeq() == 2)
    }

    /// Before the first unlock UserDefaults can read as empty too, so the
    /// marker looks unset. With protected data unavailable that is not a
    /// fresh install: throw, write nothing.
    @Test func unreadableDefaultsWhileProtectedDataIsUnavailableKeepsTheId() throws {
        let id = try installation().id()
        _ = try installation().nextSeq()
        let before = store.peek(Installation.keychainKey)

        protectedData.value = false
        defaults.defaults.removeObject(forKey: Installation.markerKey) // reads as unset
        let early = installation()
        #expect(throws: SecureStoreError.unavailable) { try early.id() }
        #expect(throws: SecureStoreError.unavailable) { try early.nextSeq() }
        #expect(store.peek(Installation.keychainKey) == before)
        #expect(defaults.defaults.object(forKey: Installation.markerKey) == nil)

        // After unlock the real defaults come back with the marker.
        protectedData.value = true
        defaults.defaults.set(true, forKey: Installation.markerKey)
        #expect(try installation().id() == id)
        #expect(try installation().nextSeq() == 2)
    }

    /// After unlock, with the keychain readable, an item present and the
    /// marker unset is a reinstall: new id, seq from 1.
    @Test func itemPresentAndMarkerUnsetAfterUnlockIsAFreshInstall() throws {
        let id = try installation().id()
        _ = try installation().nextSeq()
        store.locked = true
        #expect(throws: SecureStoreError.unavailable) { try installation().id() }
        store.locked = false
        defaults.defaults.removeObject(forKey: Installation.markerKey)

        let reinstalled = installation()
        #expect(try reinstalled.id() != id)
        #expect(try reinstalled.nextSeq() == 1)
    }

    /// Off the main thread the SDK cannot ask UIKit; a readable keychain
    /// then decides (it shares the after-first-unlock class with defaults).
    @Test func unknownProtectedDataStateFollowsTheKeychain() throws {
        protectedData.value = nil
        let id = try installation().id()
        #expect(try installation().id() == id)
    }

    @Test func concurrentSeqsAreUnique() async throws {
        let one = installation()
        let seqs = try await withThrowingTaskGroup(of: Int64.self) { group in
            for _ in 0..<50 { group.addTask { try one.nextSeq() } }
            return try await group.reduce(into: [Int64]()) { $0.append($1) }
        }
        #expect(Set(seqs) == Set(1...50))
    }
}

/// The real keychain. On a Mac without the keychain entitlement the
/// data-protection keychain answers errSecMissingEntitlement, so this is
/// skipped there and runs on a simulator or device.
@Suite struct KeychainStoreTests {
    @Test(.enabled(if: KeychainStore.isUsable(), "data-protection keychain not usable here"))
    func roundTrip() throws {
        let store = KeychainStore(service: "ai.apptor.push.tests.\(UUID().uuidString)", accessGroup: nil)
        #expect(try store.data(for: "k") == nil)
        try store.set(Data("one".utf8), for: "k")
        try store.set(Data("two".utf8), for: "k")
        #expect(try store.data(for: "k") == Data("two".utf8))
        try store.remove("k")
        #expect(try store.data(for: "k") == nil)
        try store.remove("k")
    }
}
