import Foundation

struct SharedConfig: Codable, Equatable {
    var appKey: String
    var baseURL: URL
    var installationId: UUID
}

/// What the app writes to its App Group so the notification service
/// extension can report receipts: the app key, the base URL and the
/// installation id. None of them is a secret the device may not hold (the
/// app key ships inside the app), so App Group `UserDefaults` is enough.
final class SharedStore {
    static let key = "ai.apptor.push.shared"

    private let defaults: UserDefaults

    /// Nil when no App Group is configured or it cannot be opened.
    convenience init?(appGroup: String?) {
        guard let appGroup, let defaults = UserDefaults(suiteName: appGroup) else { return nil }
        self.init(defaults: defaults)
    }

    init(defaults: UserDefaults) {
        self.defaults = defaults
    }

    func write(appKey: String, baseURL: URL, installationId: UUID) {
        let config = SharedConfig(appKey: appKey, baseURL: baseURL, installationId: installationId)
        guard let data = try? JSONEncoder().encode(config) else { return }
        defaults.set(data, forKey: Self.key)
    }

    func read() -> SharedConfig? {
        guard let data = defaults.data(forKey: Self.key) else { return nil }
        return try? JSONDecoder().decode(SharedConfig.self, from: data)
    }
}
