import Foundation
import Testing
@testable import ApptorPush
@testable import ApptorPushCore

final class RecordingOpener: URLOpener, @unchecked Sendable {
    let opened = Box<[URL]>([])
    func open(_ url: URL) { opened.mutate { $0.append(url) } }
}

/// Taps (`handleNotificationResponse`) and the App Group events the
/// extension could not send.
@Suite struct NotificationResponseTests {
    func client(
        _ h: Harness, opener: RecordingOpener, pending: PendingEventsStore? = nil,
        urlHandler: (@Sendable (URL) -> Bool)? = nil
    ) async -> ApptorClient {
        var deps = h.dependencies()
        deps.urlOpener = opener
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
        let opener = RecordingOpener()
        let client = await client(h, opener: opener)
        #expect(client.handleNotificationResponse(userInfo: PushPayloadTests.apptor()))
        await client.idle()
        let events = events(h)
        #expect(events.count == 1)
        let event = try #require(events.first)
        #expect(event["type"] as? String == "opened")
        #expect(event["deliveryId"] as? String == PushPayloadTests.did)
        #expect(event["installationId"] as? String == (try installationId(h)))
        #expect(event["at"] as? String == "2027-01-15T08:00:00.000Z")
        #expect(opener.opened.value.isEmpty) // no link
    }

    @Test func notOursReturnsFalseAndDoesNothing() async {
        let h = Harness()
        let opener = RecordingOpener()
        let asked = Box<[URL]>([])
        let client = await client(h, opener: opener, urlHandler: { url in asked.mutate { $0.append(url) }; return false })
        #expect(!client.handleNotificationResponse(userInfo: PushPayloadTests.sfmc))
        #expect(!client.handleNotificationResponse(userInfo: PushPayloadTests.apptor(v: 2, link: "https://x.example.com")))
        await client.idle()
        #expect(events(h).isEmpty)
        #expect(asked.value.isEmpty)
        #expect(opener.opened.value.isEmpty)
    }

    @Test func theURLHandlerIsAskedFirst() async {
        let h = Harness()
        let opener = RecordingOpener()
        let asked = Box<[URL]>([])
        let client = await client(h, opener: opener, urlHandler: { url in asked.mutate { $0.append(url) }; return true })
        #expect(client.handleNotificationResponse(userInfo: PushPayloadTests.apptor(link: "https://shop.example.com/p/1")))
        #expect(asked.value == [URL(string: "https://shop.example.com/p/1")!])
        #expect(opener.opened.value.isEmpty)
    }

    @Test func aHandlerReturningFalseLetsTheSDKOpenTheLink() async {
        let h = Harness()
        let opener = RecordingOpener()
        let client = await client(h, opener: opener, urlHandler: { _ in false })
        #expect(client.handleNotificationResponse(userInfo: PushPayloadTests.apptor(link: "https://shop.example.com/p/1")))
        #expect(opener.opened.value == [URL(string: "https://shop.example.com/p/1")!])
    }

    @Test func withoutAHandlerHTTPLinksAreOpened() async {
        let h = Harness()
        let opener = RecordingOpener()
        let client = await client(h, opener: opener)
        #expect(client.handleNotificationResponse(userInfo: PushPayloadTests.apptor(link: "http://shop.example.com/p/1")))
        #expect(client.handleNotificationResponse(userInfo: PushPayloadTests.apptor(link: "HTTPS://shop.example.com/p/2")))
        #expect(opener.opened.value.map(\.absoluteString) == ["http://shop.example.com/p/1", "HTTPS://shop.example.com/p/2"])
    }

    @Test(arguments: ["myapp://product/1", "javascript:alert(1)", "tel:+15551234567", "file:///etc/passwd"])
    func otherSchemesAreOnlyGivenToTheHandler(link: String) async {
        let h = Harness()
        let opener = RecordingOpener()
        let asked = Box<[URL]>([])
        let client = await client(h, opener: opener, urlHandler: { url in asked.mutate { $0.append(url) }; return false })
        #expect(client.handleNotificationResponse(userInfo: PushPayloadTests.apptor(link: link)))
        #expect(asked.value.count == 1)
        #expect(opener.opened.value.isEmpty)
    }

    @Test func aTapBeforeInitializeIsStillHandled() async {
        let h = Harness()
        let opener = RecordingOpener()
        var deps = h.dependencies()
        deps.urlOpener = opener
        let client = ApptorClient(dependencies: deps)
        #expect(client.handleNotificationResponse(userInfo: PushPayloadTests.apptor(link: "https://shop.example.com/p/1")))
        await client.idle()
        #expect(opener.opened.value.count == 1)
        #expect(h.server.requests.isEmpty)
        #expect(h.logs.messages(.warning).count == 1)
    }

    @Test func aDeliveryIdThatIsNotAUUIDOpensButIsNotReported() async {
        let h = Harness()
        let opener = RecordingOpener()
        let client = await client(h, opener: opener)
        #expect(client.handleNotificationResponse(userInfo: PushPayloadTests.apptor(did: "d", link: "https://shop.example.com")))
        await client.idle()
        #expect(events(h).isEmpty)
        #expect(opener.opened.value.count == 1)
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
        let client = await client(h, opener: RecordingOpener(), pending: store)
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
        let client = await client(h, opener: RecordingOpener(), pending: store)
        #expect(events(h).isEmpty)
        store.add(PushEvent(installationId: UUID(), type: .received, deliveryId: UUID(), at: Date(timeIntervalSince1970: 1)))
        h.foreground.fire()
        await client.idle()
        #expect(events(h).count == 1)
        #expect(store.load().isEmpty)
    }
}
