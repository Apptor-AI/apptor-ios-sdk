import Foundation

package struct SharedConfig: Codable, Equatable, Sendable {
    package var appKey: String
    package var baseURL: URL
    package var installationId: UUID

    package init(appKey: String, baseURL: URL, installationId: UUID) {
        self.appKey = appKey
        self.baseURL = baseURL
        self.installationId = installationId
    }
}

/// What the app writes to its App Group so the notification service
/// extension can report receipts: the app key, the base URL and the
/// installation id. None of them is a secret the device may not hold (the
/// app key ships inside the app), so App Group `UserDefaults` is enough.
package final class SharedStore: @unchecked Sendable {
    package static let key = "ai.apptor.push.shared"

    private let defaults: UserDefaults

    /// Nil when no App Group is configured or it cannot be opened.
    package convenience init?(appGroup: String?) {
        guard let appGroup, let defaults = UserDefaults(suiteName: appGroup) else { return nil }
        self.init(defaults: defaults)
    }

    package init(defaults: UserDefaults) {
        self.defaults = defaults
    }

    package func write(appKey: String, baseURL: URL, installationId: UUID) {
        let config = SharedConfig(appKey: appKey, baseURL: baseURL, installationId: installationId)
        guard let data = try? JSONEncoder().encode(config) else { return }
        defaults.set(data, forKey: Self.key)
    }

    package func read() -> SharedConfig? {
        guard let data = defaults.data(forKey: Self.key) else { return nil }
        return try? JSONDecoder().decode(SharedConfig.self, from: data)
    }
}
