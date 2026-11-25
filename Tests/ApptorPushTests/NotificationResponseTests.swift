import Foundation
import Testing
@testable import ApptorPush
@testable import ApptorPushCore

/// Taps (`handleNotificationResponse`) and the App Group events the
/// extension could not send.
@Suite struct NotificationResponseTests {
    func client(
        _ h: Harness, pending: PendingEventsStore? = nil,
        urlHandler: (@Sendable (URL) -> Bool)? = nil
    ) async -> ApptorClient {
        var deps = h.dependencies()
        deps.pendingEvents = { _ in pending }
        let client = ApptorClient(dependencies: deps)
        var options = h.options()
        options.urlHandler = urlHandler
        client.initialize(appKey: "pk.dev.cerule.abc", options: options)
        await client.idle()
        return client
    }

    func events(_ h: Harness) -> [[String: Any]] {
        h.server.requests.filter { $0.path == "events" }.flatMap { ($0.json["events"] as? [[String: Any]]) ?? [] }
    }

    func installationId(_ h: Harness) throws -> String {
        try Installation(store: h.secure, marker: h.marker, legacyDefaults: nil, protectedDataAvailable: { true })
            .id().uuidString.lowercased()
    }

    @Test func aTapQueuesOpened() async throws {
        let h = Harness()
        let client = await client(h)
        #expect(client.handleNotificationResponse(userInfo: PushPayloadTests.apptor()))
        await client.idle()
        let events = events(h)
        #expect(events.count == 1)
        let event = try #require(events.first)
        #expect(event["type"] as? String == "opened")
        #expect(event["deliveryId"] as? String == PushPayloadTests.did)
        #expect(event["installationId"] as? String == (try installationId(h)))
        #expect(event["at"] as? String == "2027-01-15T08:00:00.000Z")
    }

    @Test func notOursReturnsFalseAndDoesNothing() async {
        let h = Harness()
        let asked = Box<[URL]>([])
        let client = await client(h, urlHandler: { url in asked.mutate { $0.append(url) }; return false })
        #expect(!client.handleNotificationResponse(userInfo: PushPayloadTests.sfmc))
        #expect(!client.handleNotificationResponse(userInfo: PushPayloadTests.apptor(v: 2, link: "https://x.example.com")))
        await client.idle()
        #expect(events(h).isEmpty)
        #expect(asked.value.isEmpty)
    }

    @Test func theURLHandlerIsAskedFirst() async {
        let h = Harness()
        let asked = Box<[URL]>([])
        let client = await client(h, urlHandler: { url in asked.mutate { $0.append(url) }; return true })
        #expect(client.handleNotificationResponse(userInfo: PushPayloadTests.apptor(link: "https://shop.example.com/p/1")))
        #expect(asked.value == [URL(string: "https://shop.example.com/p/1")!])
    }

    @Test func aHandlerReturningFalseOpensNothing() async {
        let h = Harness()
        let client = await client(h, urlHandler: { _ in false })
        #expect(client.handleNotificationResponse(userInfo: PushPayloadTests.apptor(link: "https://shop.example.com/p/1")))
        await client.idle()
        #expect(events(h).map { $0["type"] as? String } == ["opened"])
    }

    @Test func withoutAHandlerNothingIsOpenedAndTheTapIsStillRecorded() async {
        let h = Harness()
        let client = await client(h)
        #expect(client.handleNotificationResponse(userInfo: PushPayloadTests.apptor(link: "http://shop.example.com/p/1")))
        #expect(client.handleNotificationResponse(userInfo: PushPayloadTests.apptor(link: "HTTPS://shop.example.com/p/2")))
        await client.idle()
        #expect(events(h).map { $0["type"] as? String } == ["opened", "opened"])
    }

    @Test(arguments: ["myapp://product/1", "javascript:alert(1)", "tel:+15551234567", "file:///etc/passwd"])
    func everySchemeIsGivenToTheHandlerAsIs(link: String) async {
        let h = Harness()
        let asked = Box<[URL]>([])
        let client = await client(h, urlHandler: { url in asked.mutate { $0.append(url) }; return false })
        #expect(client.handleNotificationResponse(userInfo: PushPayloadTests.apptor(link: link)))
        #expect(asked.value.map(\.absoluteString) == [link])
    }

    @Test func aTapBeforeInitializeIsStillHandled() async {
        let h = Harness()
        var deps = h.dependencies()
        let client = ApptorClient(dependencies: deps)
        #expect(client.handleNotificationResponse(userInfo: PushPayloadTests.apptor(link: "https://shop.example.com/p/1")))
        await client.idle()
        #expect(h.server.requests.isEmpty)
        #expect(h.logs.messages(.warning).count == 1)
    }

    @Test func aDeliveryIdThatIsNotAUUIDIsNotReportedButTheLinkStillGoesToTheHandler() async {
        let h = Harness()
        let asked = Box<[URL]>([])
        let client = await client(h, urlHandler: { url in asked.mutate { $0.append(url) }; return true })
        #expect(client.handleNotificationResponse(userInfo: PushPayloadTests.apptor(did: "d", link: "https://shop.example.com")))
        await client.idle()
        #expect(events(h).isEmpty)
        #expect(asked.value.count == 1)
    }

    /// The SDK has no way to open a link: no app source calls an open API,
    /// so a tap with no handler (or one returning false) opens nothing.
    @Test func theSDKSourcesNeverOpenAURL() throws {
        let sources = URL(fileURLWithPath: #filePath)
            .deletingLastPathComponent().deletingLastPathComponent().deletingLastPathComponent()
            .appendingPathComponent("Sources")
        let files = try #require(FileManager.default.enumerator(at: sources, includingPropertiesForKeys: nil))
            .compactMap { $0 as? URL }.filter { $0.pathExtension == "swift" }
        #expect(files.count > 5)
        for file in files {
            let text = try String(contentsOf: file, encoding: .utf8)
            for banned in [".open(", "openURL", "canOpenURL", "SFSafariViewController"] {
                #expect(!text.contains(banned), "\(file.lastPathComponent) contains \(banned)")
            }
        }
    }

    // MARK: Events the extension left in the App Group

    @Test func initializeSendsWhatTheExtensionSaved() async throws {
        let h = Harness()
        let store = PendingEventsStore(fileURL: h.dir.appendingPathComponent("pending-events.json"))
        let saved = PushEvent(
            installationId: UUID(), type: .received,
            deliveryId: UUID(uuidString: PushPayloadTests.did)!, at: Date(timeIntervalSince1970: 1_799_999_000)
        )
        store.add(saved)
        let client = await client(h, pending: store)
        await client.idle()
        let events = events(h)
        #expect(events.count == 1)
        #expect(events.first?["type"] as? String == "received")
        #expect(events.first?["installationId"] as? String == saved.installationId.uuidString.lowercased())
        #expect(store.load().isEmpty)
    }

    @Test func aForegroundSendsWhatTheExtensionSavedSince() async throws {
        let h = Harness()
        let store = PendingEventsStore(fileURL: h.dir.appendingPathComponent("pending-events.json"))
        let client = await client(h, pending: store)
        #expect(events(h).isEmpty)
        store.add(PushEvent(installationId: UUID(), type: .received, deliveryId: UUID(), at: Date(timeIntervalSince1970: 1)))
        h.foreground.fire()
        await client.idle()
        #expect(events(h).count == 1)
        #expect(store.load().isEmpty)
    }
}
