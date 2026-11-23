import Foundation
@testable import ApptorPush

/// In-memory stand-in for the keychain.
final class InMemorySecureStore: SecureStore {
    private var items: [String: Data] = [:]
    private let lock = NSLock()

    func data(for key: String) throws -> Data? {
        lock.lock(); defer { lock.unlock() }
        return items[key]
    }

    func set(_ data: Data, for key: String) throws {
        lock.lock(); defer { lock.unlock() }
        items[key] = data
    }

    func remove(_ key: String) throws {
        lock.lock(); defer { lock.unlock() }
        items[key] = nil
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
    customerId: String? = "cust-1",
    pushConsent: Bool = true,
    appVersion: String = "1.0.0"
) -> RegistrationState {
    RegistrationState(
        token: token,
        tokenType: "apns",
        apnsEnvironment: "sandbox",
        customerId: customerId,
        pushConsent: pushConsent,
        osPushAllowed: true,
        appVersion: appVersion,
        sdkVersion: "0.1.0",
        osVersion: "17.0",
        locale: "en-US",
        timezone: "Europe/Paris"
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
