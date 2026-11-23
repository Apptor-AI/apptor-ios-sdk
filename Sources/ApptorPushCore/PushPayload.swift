import Foundation

/// The `apptor` object of an Apptor push (messaging-service `buildPushPayload`):
/// `{ v, sid, did, image?, link?, data? }` next to `aps`.
package struct PushPayload: Equatable, Sendable {
    package static let version = 1

    package let sendId: String
    package let deliveryId: String
    package let image: URL?
    package let link: URL?
    /// The string values of `data`; anything else is left out.
    package let data: [String: String]

    /// The delivery id as the events API takes it; nil when it is not a UUID.
    package var deliveryUUID: UUID? { UUID(uuidString: deliveryId) }

    /// Nil unless `apptor.v` is the number 1 and `sid` and `did` are non-empty strings.
    package init?(userInfo: [AnyHashable: Any]) {
        guard let apptor = userInfo["apptor"] as? [String: Any],
              let v = apptor["v"] as? NSNumber,
              CFGetTypeID(v) != CFBooleanGetTypeID(), // JSON `true` bridges to NSNumber 1
              v.doubleValue == Double(Self.version),
              let sid = apptor["sid"] as? String, !sid.isEmpty,
              let did = apptor["did"] as? String, !did.isEmpty
        else { return nil }
        sendId = sid
        deliveryId = did
        image = (apptor["image"] as? String).flatMap(URL.init(string:))
        link = (apptor["link"] as? String).flatMap(URL.init(string:))
        data = (apptor["data"] as? [String: Any])?.compactMapValues { $0 as? String } ?? [:]
    }
}
