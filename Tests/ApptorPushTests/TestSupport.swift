import Foundation
@testable import ApptorPush
@testable import ApptorPushCore

/// In-memory stand-in for the keychain. `locked` simulates the keychain
/// before the first unlock after a reboot (errSecInteractionNotAllowed).
final class InMemorySecureStore: SecureStore {
    private var items: [String: Data] = [:]
    private let lock = NSLock()
    private var isLocked = false

    var locked: Bool {
        get { lock.lock(); defer { lock.unlock() }; return isLocked }
        set { lock.lock(); isLocked = newValue; lock.unlock() }
    }

    func data(for key: String) throws -> Data? {
        lock.lock(); defer { lock.unlock() }
        if isLocked { throw SecureStoreError.unavailable }
        return items[key]
    }

    func set(_ data: Data, for key: String) throws {
        lock.lock(); defer { lock.unlock() }
        if isLocked { throw SecureStoreError.unavailable }
        items[key] = data
    }

    func remove(_ key: String) throws {
        lock.lock(); defer { lock.unlock() }
        if isLocked { throw SecureStoreError.unavailable }
        items[key] = nil
    }

    /// Reads past the lock, for assertions.
    func peek(_ key: String) -> Data? {
        lock.lock(); defer { lock.unlock() }
        return items[key]
    }
}

/// In-memory fresh-install marker.
final class InMemoryMarkerStore: MarkerStore, @unchecked Sendable {
    private let lock = NSLock()
    private var set = false
    private var creates = 0
    var isSet: Bool {
        get { lock.lock(); defer { lock.unlock() }; return set }
        set { lock.lock(); set = newValue; lock.unlock() }
    }
    var createCount: Int { lock.lock(); defer { lock.unlock() }; return creates }
    func exists() -> Bool { isSet }
    func create() throws { lock.lock(); set = true; creates += 1; lock.unlock() }
}

/// What the system says about protected data (nil = cannot tell).
final class ProtectedDataFlag: @unchecked Sendable {
    private let lock = NSLock()
    private var current: Bool?
    init(_ value: Bool? = true) { current = value }
    var value: Bool? {
        get { lock.lock(); defer { lock.unlock() }; return current }
        set { lock.lock(); current = newValue; lock.unlock() }
    }
}

/// A throwaway UserDefaults suite, removed when the test object goes away.
final class TemporaryDefaults {
    let name = "ai.apptor.push.tests.\(UUID().uuidString)"
    let defaults: UserDefaults

    init() { defaults = UserDefaults(suiteName: name)! }

    deinit { defaults.removePersistentDomain(forName: name) }
}

func temporaryDirectory() -> URL {
    let url = FileManager.default.temporaryDirectory
        .appendingPathComponent("apptor-push-tests-\(UUID().uuidString)", isDirectory: true)
    try? FileManager.default.createDirectory(at: url, withIntermediateDirectories: true)
    return url
}

func sampleState(
    token: String? = "ab01",
    tokenType: String? = "apns",
    apnsEnvironment: String? = "sandbox",
    customerId: String? = "cust-1",
    pushConsent: Bool = true,
    appVersion: String = "1.0.0",
    sdkVersion: String = "0.1.0",
    osVersion: String = "17.0",
    locale: String = "en-US",
    timezone: String = "Europe/Paris"
) -> RegistrationState {
    RegistrationState(
        token: token,
        tokenType: tokenType,
        apnsEnvironment: apnsEnvironment,
        customerId: customerId,
        pushConsent: pushConsent,
        osPushAllowed: true,
        appVersion: appVersion,
        sdkVersion: sdkVersion,
        osVersion: osVersion,
        locale: locale,
        timezone: timezone
    )
}

/// Records every post and answers from a script (default: 202 `{}`).
actor FakeSender: RequestSender {
    struct Post: Sendable {
        let path: String
        let body: Data
        let identity: String?

        var json: [String: Any] {
            (try? JSONSerialization.jsonObject(with: body)) as? [String: Any] ?? [:]
        }
    }

    private(set) var posts: [Post] = []
    private var answers: [APIResult]

    init(answers: [APIResult] = []) { self.answers = answers }

    func setAnswers(_ answers: [APIResult]) { self.answers = answers }

    func post(_ path: String, body: Data, identity: String?) async -> APIResult {
        posts.append(Post(path: path, body: body, identity: identity))
        return answers.isEmpty ? .ok(Data("{}".utf8)) : answers.removeFirst()
    }
}
