import Foundation

/// Events the notification service extension could not send, kept in a small
/// file in the App Group until the app's queue sends them (on its next
/// initialize or foreground). One entry per delivery id and type: the backend
/// counts only the first of each anyway.
///
/// The app and the extension are separate processes, so every
/// read-modify-write goes through `NSFileCoordinator`.
package final class PendingEventsStore: @unchecked Sendable {
    package static let fileName = "apptor-pending-events.json"
    /// The extension runs once per notification; far more than this unsent
    /// means the app has not run for a long time. The oldest go first.
    package static let maxEvents = 100

    package let fileURL: URL

    package init(fileURL: URL) {
        self.fileURL = fileURL
    }

    /// Nil when no App Group is configured or its container is unavailable.
    package convenience init?(appGroup: String?) {
        guard let appGroup,
              let container = FileManager.default.containerURL(forSecurityApplicationGroupIdentifier: appGroup)
        else { return nil }
        self.init(fileURL: container
            .appendingPathComponent("ApptorPush", isDirectory: true)
            .appendingPathComponent(Self.fileName))
    }

    /// False when an event of the same delivery and type is already kept.
    @discardableResult
    package func add(_ event: PushEvent) -> Bool {
        var added = false
        update { events in
            guard !events.contains(where: { $0.deliveryId == event.deliveryId && $0.type == event.type }) else { return }
            events.append(event)
            if events.count > Self.maxEvents { events.removeFirst(events.count - Self.maxEvents) }
            added = true
        }
        return added
    }

    package func load() -> [PushEvent] {
        var result: [PushEvent] = []
        coordinate(.reading) { result = Self.read($0) }
        return result
    }

    /// Removes `taken` (what an earlier `load` returned), keeping anything
    /// the extension added since.
    package func remove(_ taken: [PushEvent]) {
        guard !taken.isEmpty else { return }
        update { events in events.removeAll { taken.contains($0) } }
    }

    // MARK: - File

    private enum Access { case reading, writing }

    private func update(_ change: (inout [PushEvent]) -> Void) {
        coordinate(.writing) { url in
            var events = Self.read(url)
            let before = events
            change(&events)
            guard events != before else { return }
            Self.write(events, to: url)
        }
    }

    private func coordinate(_ access: Access, _ body: (URL) -> Void) {
        let coordinator = NSFileCoordinator(filePresenter: nil)
        var error: NSError?
        switch access {
        case .reading: coordinator.coordinate(readingItemAt: fileURL, options: [], error: &error, byAccessor: body)
        case .writing: coordinator.coordinate(writingItemAt: fileURL, options: [], error: &error, byAccessor: body)
        }
    }

    /// A missing or corrupt file reads as empty.
    private static func read(_ url: URL) -> [PushEvent] {
        guard let data = try? Data(contentsOf: url) else { return [] }
        return (try? JSONDecoder().decode([PushEvent].self, from: data)) ?? []
    }

    private static func write(_ events: [PushEvent], to url: URL) {
        try? FileManager.default.createDirectory(at: url.deletingLastPathComponent(), withIntermediateDirectories: true)
        guard let data = try? JSONEncoder().encode(events) else { return }
        try? data.write(to: url, options: .atomic)
    }
}
