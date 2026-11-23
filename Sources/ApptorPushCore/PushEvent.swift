import Foundation

package enum PushEventType: String, Codable, Sendable {
    case received, opened, dismissed
}

/// One receipt or tap. `at` is the phone's clock.
package struct PushEvent: Codable, Equatable, Sendable {
    package var installationId: UUID
    package var type: PushEventType
    package var deliveryId: UUID
    package var at: Date

    package init(installationId: UUID, type: PushEventType, deliveryId: UUID, at: Date) {
        self.installationId = installationId
        self.type = type
        self.deliveryId = deliveryId
        self.at = at
    }

    /// The `POST events` body, exactly the backend `PushSdkEventsDto`:
    /// `{ events: [{ installationId, type, deliveryId, at }] }`, ids in lower
    /// case and `at` as ISO 8601 with milliseconds.
    package static func eventsBody(_ events: [PushEvent]) -> Data {
        let encoder = JSONEncoder()
        encoder.dateEncodingStrategy = .custom { date, encoder in
            let formatter = ISO8601DateFormatter()
            formatter.formatOptions = [.withInternetDateTime, .withFractionalSeconds]
            var container = encoder.singleValueContainer()
            try container.encode(formatter.string(from: date))
        }
        let body = EventsBody(events: events.map {
            EventBody(
                installationId: $0.installationId.uuidString.lowercased(),
                type: $0.type.rawValue,
                deliveryId: $0.deliveryId.uuidString.lowercased(),
                at: $0.at
            )
        })
        // These types always encode; a failure here is a programming error.
        return (try? encoder.encode(body)) ?? Data("{}".utf8)
    }

    private struct EventBody: Encodable {
        let installationId: String
        let type: String
        let deliveryId: String
        let at: Date
    }

    private struct EventsBody: Encodable { let events: [EventBody] }
}
