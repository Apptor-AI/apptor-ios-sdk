import Foundation
import Testing
@testable import ApptorPush
@testable import ApptorPushCore

@Suite struct SharedStoreTests {
    @Test func writesWhatTheExtensionReads() throws {
        let suite = TemporaryDefaults()
        let store = SharedStore(defaults: suite.defaults)
        #expect(store.read() == nil)
        let id = UUID()
        let base = URL(string: "https://push.example.invalid/push/v1")!
        store.write(appKey: "pk.dev.cerule.abc", baseURL: base, installationId: id)
        #expect(SharedStore(defaults: suite.defaults).read() == SharedConfig(appKey: "pk.dev.cerule.abc", baseURL: base, installationId: id))
    }

    @Test func noAppGroupMeansNoStore() {
        #expect(SharedStore(appGroup: nil) == nil)
    }
}
