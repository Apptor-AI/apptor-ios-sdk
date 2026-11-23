import Foundation
import Testing
@testable import ApptorPush
@testable import ApptorPushCore

@Suite struct PushPayloadTests {
    static let sid = "7c1f4104-0000-4000-8000-000000000001"
    static let did = "5a6a6e4a-0000-4000-8000-000000000002"

    /// The APNs payload `buildPushPayload` sends (messaging-service push-payload.ts).
    static func apptor(
        v: Any = 1, sid: Any? = PushPayloadTests.sid, did: Any? = PushPayloadTests.did,
        image: String? = nil, link: String? = nil, data: [String: Any]? = nil
    ) -> [AnyHashable: Any] {
        var apptor: [String: Any] = ["v": v]
        apptor["sid"] = sid
        apptor["did"] = did
        apptor["image"] = image
        apptor["link"] = link
        apptor["data"] = data
        return [
            "aps": ["alert": ["title": "Hi", "body": "There"], "mutable-content": 1, "sound": "default"],
            "apptor": apptor,
        ]
    }

    /// Salesforce Marketing Cloud shape.
    static let sfmc: [AnyHashable: Any] = [
        "aps": ["alert": "Hello", "mutable-content": 1], "_sid": "SFMC", "_m": "MTIzOjExNDow", "_r": "abc", "_mt": "1",
        "_mediaUrl": "https://example.com/a.png",
    ]

    @Test func readsTheFullPayload() throws {
        let payload = try #require(PushPayload(userInfo: Self.apptor(
            image: "https://cdn.example.com/a.png", link: "https://shop.example.com/p/1",
            data: ["k": "v", "n": 3]
        )))
        #expect(payload.sendId == Self.sid)
        #expect(payload.deliveryId == Self.did)
        #expect(payload.deliveryUUID == UUID(uuidString: Self.did))
        #expect(payload.image == URL(string: "https://cdn.example.com/a.png"))
        #expect(payload.link == URL(string: "https://shop.example.com/p/1"))
        #expect(payload.data == ["k": "v"]) // only string values
    }

    @Test func optionalFieldsMayBeAbsent() throws {
        let payload = try #require(PushPayload(userInfo: Self.apptor()))
        #expect(payload.image == nil)
        #expect(payload.link == nil)
        #expect(payload.data.isEmpty)
    }

    @Test func nilUnlessVersionOneWithSidAndDid() {
        #expect(PushPayload(userInfo: Self.sfmc) == nil)
        #expect(PushPayload(userInfo: [:]) == nil)
        #expect(PushPayload(userInfo: Self.apptor(v: 2)) == nil)
        #expect(PushPayload(userInfo: Self.apptor(v: "1")) == nil)
        #expect(PushPayload(userInfo: Self.apptor(v: true)) == nil) // JSON true bridges to NSNumber 1
        #expect(PushPayload(userInfo: Self.apptor(v: 1.5)) == nil)
        #expect(PushPayload(userInfo: Self.apptor(sid: nil)) == nil)
        #expect(PushPayload(userInfo: Self.apptor(did: nil)) == nil)
        #expect(PushPayload(userInfo: Self.apptor(sid: "")) == nil)
        #expect(PushPayload(userInfo: Self.apptor(did: "")) == nil)
        #expect(PushPayload(userInfo: Self.apptor(did: 5)) == nil)
        #expect(PushPayload(userInfo: ["apptor": "nope"]) == nil)
    }

    @Test func aDeliveryIdThatIsNotAUUIDIsStillOursButNotReportable() throws {
        let payload = try #require(PushPayload(userInfo: Self.apptor(did: "d")))
        #expect(payload.deliveryUUID == nil)
    }

    @Test func theFacadeAgreesWithThePayload() {
        #expect(Apptor.isApptorNotification(Self.apptor()))
        #expect(!Apptor.isApptorNotification(Self.sfmc))
        #expect(!Apptor.isApptorNotification(Self.apptor(v: true)))
    }
}
