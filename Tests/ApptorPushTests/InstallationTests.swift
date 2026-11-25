import Foundation
import Testing
@testable import ApptorPush

@Suite struct InstallationTests {
    let store = InMemorySecureStore()
    let defaults = TemporaryDefaults()
    let protectedData = ProtectedDataFlag(true)
    let marker = InMemoryMarkerStore()

    func installation() -> Installation {
        let flag = protectedData
        return Installation(
            store: store, marker: marker, legacyDefaults: defaults.defaults,
            protectedDataAvailable: { flag.value }
        )
    }

    @Test func idIsStableAcrossCallsAndRestarts() throws {
        let first = try installation().id()
        #expect(try installation().id() == first)
        let again = installation()
        #expect(try again.id() == first)
        #expect(try again.id() == first)
    }

    @Test func resyncOnlyWhileTheAnsweredWriteIsTheNewest() throws {
        let installation = installation()
        #expect(try installation.nextSeq() == 1)
        // Stale (answered above): max(local, answered) + 1.
        #expect(try installation.resyncSeq(answered: 10, ifNewestIs: 1) == 11)
        // Below the window: answered + 1, lower than before.
        #expect(try installation.resyncSeq(answered: 4, ifNewestIs: 11) == 5)
        // An answer to an older write once a newer one exists: untouched.
        #expect(try installation.nextSeq() == 6)
        #expect(try installation.resyncSeq(answered: 40, ifNewestIs: 5) == nil)
        #expect(try installation.resyncSeq(answered: 0, ifNewestIs: 5) == nil)
        // An equal answer is the applied write.
        #expect(try installation.resyncSeq(answered: 6, ifNewestIs: 6) == nil)
        #expect(try self.installation().nextSeq() == 7)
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

        marker.isSet = false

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

    /// With protected data unavailable nothing is decided, even when the
    /// marker reads as missing: throw, write nothing.
    @Test func protectedDataUnavailableKeepsTheIdWhateverTheMarkerSays() throws {
        let id = try installation().id()
        _ = try installation().nextSeq()
        let before = store.peek(Installation.keychainKey)

        protectedData.value = false
        marker.isSet = false // reads as missing
        let early = installation()
        #expect(throws: SecureStoreError.unavailable) { try early.id() }
        #expect(throws: SecureStoreError.unavailable) { try early.nextSeq() }
        #expect(store.peek(Installation.keychainKey) == before)
        #expect(marker.isSet == false)
        #expect(marker.createCount == 1)

        protectedData.value = true
        marker.isSet = true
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
        marker.isSet = false

        let reinstalled = installation()
        #expect(try reinstalled.id() != id)
        #expect(try reinstalled.nextSeq() == 1)
    }

    /// Off the main thread the SDK cannot ask UIKit; a readable keychain
    /// then decides.
    @Test func unknownProtectedDataStateFollowsTheKeychain() throws {
        protectedData.value = nil
        let id = try installation().id()
        #expect(try installation().id() == id)
    }

    /// Installs from this pre-release carry the old UserDefaults marker:
    /// that counts as present (same id), and is moved to the marker file.
    @Test func legacyDefaultsMarkerCountsAsPresent() throws {
        let id = UUID()
        try store.set(Data(#"{"id":"\#(id.uuidString)","seq":4}"#.utf8), for: Installation.keychainKey)
        defaults.defaults.set(true, forKey: Installation.legacyMarkerKey)

        #expect(try installation().id() == id)
        #expect(try installation().nextSeq() == 5)
        #expect(marker.isSet)
        #expect(defaults.defaults.object(forKey: Installation.legacyMarkerKey) == nil)
        #expect(try installation().id() == id)
    }

    /// The marker file can always be read (it is unprotected), but the
    /// reinstall check still waits for a successful keychain read.
    @Test func missingMarkerIsNotActedOnWhileTheKeychainIsLocked() throws {
        let id = try installation().id()
        store.locked = true
        marker.isSet = false
        #expect(throws: SecureStoreError.unavailable) { try installation().id() }
        #expect(marker.isSet == false)
        store.locked = false
        marker.isSet = true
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

@Suite struct FileMarkerStoreTests {
    @Test func createsAnUnprotectedFileExcludedFromBackup() throws {
        let url = temporaryDirectory().appendingPathComponent("sub/\(FileMarkerStore.fileName)")
        let marker = FileMarkerStore(url: url)
        #expect(marker.exists() == false)
        try marker.create()
        #expect(marker.exists())
        #expect(FileMarkerStore(url: url).exists())
        let values = try url.resourceValues(forKeys: [.isExcludedFromBackupKey])
        #expect(values.isExcludedFromBackup == true)
        // The simulator does not implement data protection, so only a device can check it.
        #if os(iOS) && !targetEnvironment(simulator)
        let protection = try FileManager.default.attributesOfItem(atPath: url.path)[.protectionKey] as? FileProtectionType
        #expect(protection == FileProtectionType.none)
        #endif
        try marker.create() // idempotent
        #expect(marker.exists())
    }

    @Test func defaultLocationIsApplicationSupport() throws {
        let url = try FileMarkerStore.defaultURL()
        #expect(url.lastPathComponent == "apptor-installed.marker")
        #expect(url.deletingLastPathComponent().lastPathComponent == "Application Support")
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
