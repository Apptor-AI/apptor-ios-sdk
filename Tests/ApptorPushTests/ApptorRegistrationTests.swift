import Foundation
import Testing
import UserNotifications
@testable import ApptorPush
@testable import ApptorPushCore

// MARK: - A fake push API behind a URLProtocol stub

/// One fake push API per test, reached through its own random host, so tests
/// that run in parallel never see each other's requests.
final class StubServer: @unchecked Sendable {
    struct Request {
        let urlRequest: URLRequest
        let body: Data

        /// The path under the `push/v1` base, e.g. `devices`.
        var path: String {
            let full = urlRequest.url?.path ?? ""
            return full.hasPrefix("/push/v1/") ? String(full.dropFirst("/push/v1/".count)) : full
        }
        var json: [String: Any] {
            (try? JSONSerialization.jsonObject(with: body)) as? [String: Any] ?? [:]
        }
        var seq: Int64 { (json["seq"] as? NSNumber)?.int64Value ?? -1 }
        func header(_ name: String) -> String? { urlRequest.value(forHTTPHeaderField: name) }
    }

    /// The default answer echoes the sent seq: the write was applied.
    typealias Responder = @Sendable (Request, Int) -> (Int, Data)

    private static let lock = NSLock()
    nonisolated(unsafe) private static var servers: [String: StubServer] = [:]

    let host: String
    var baseURL: URL { URL(string: "https://\(host)/push/v1")! }

    private let lock = NSLock()
    private var recorded: [Request] = []
    private var respond: Responder?

    /// `host` defaults to a random one; pass the gateway's to catch requests sent without a `baseURL`.
    init(host: String? = nil, _ respond: Responder? = nil) {
        self.host = host ?? "\(UUID().uuidString.lowercased()).example.invalid"
        self.respond = respond
        Self.lock.lock(); Self.servers[self.host] = self; Self.lock.unlock()
    }

    static func server(for host: String?) -> StubServer? {
        guard let host else { return nil }
        lock.lock(); defer { lock.unlock() }
        return servers[host]
    }

    func setResponder(_ respond: @escaping Responder) {
        lock.lock(); self.respond = respond; lock.unlock()
    }

    var requests: [Request] { lock.lock(); defer { lock.unlock() }; return recorded }
    var registers: [Request] { requests.filter { $0.path == "devices" } }
    var logouts: [Request] { requests.filter { $0.path.hasSuffix("/logout") } }

    func handle(_ request: URLRequest, body: Data) -> (Int, Data) {
        let req = Request(urlRequest: request, body: body)
        lock.lock()
        recorded.append(req)
        let index = recorded.filter { $0.path == req.path }.count - 1
        let respond = self.respond
        lock.unlock()
        if let respond { return respond(req, index) }
        return Self.applied(req)
    }

    static func applied(_ req: Request, identity: String = "not_required") -> (Int, Data) {
        answer(req, seq: req.seq, identity: identity)
    }

    static func answer(_ req: Request, seq: Int64, identity: String = "not_required") -> (Int, Data) {
        if req.path == "devices" {
            return (202, Data(#"{"identity":"\#(identity)","seq":\#(seq)}"#.utf8))
        }
        return (202, Data(#"{"seq":\#(seq)}"#.utf8))
    }

    /// Polls until at least `count` requests arrived (for retries, which run
    /// on a timer the idle wait does not cover).
    func waitFor(count: Int, timeout: TimeInterval = 3) async {
        let deadline = Date().addingTimeInterval(timeout)
        while requests.count < count, Date() < deadline {
            try? await Task.sleep(nanoseconds: 5_000_000)
        }
    }
}

final class RoutingStubProtocol: URLProtocol {
    override class func canInit(with request: URLRequest) -> Bool {
        StubServer.server(for: request.url?.host) != nil
    }
    override class func canonicalRequest(for request: URLRequest) -> URLRequest { request }

    override func startLoading() {
        guard let server = StubServer.server(for: request.url?.host) else {
            client?.urlProtocol(self, didFailWithError: URLError(.cannotFindHost)); return
        }
        let body = request.httpBody ?? request.httpBodyStream.map(Self.read) ?? Data()
        let (status, data) = server.handle(request, body: body)
        let response = HTTPURLResponse(url: request.url!, statusCode: status, httpVersion: nil, headerFields: nil)!
        client?.urlProtocol(self, didReceive: response, cacheStoragePolicy: .notAllowed)
        client?.urlProtocol(self, didLoad: data)
        client?.urlProtocolDidFinishLoading(self)
    }

    override func stopLoading() {}

    private static func read(_ stream: InputStream) -> Data {
        stream.open(); defer { stream.close() }
        var data = Data()
        var buffer = [UInt8](repeating: 0, count: 4096)
        while stream.hasBytesAvailable {
            let n = stream.read(&buffer, maxLength: buffer.count)
            if n <= 0 { break }
            data.append(buffer, count: n)
        }
        return data
    }
}

// MARK: - Test doubles

final class Box<T>: @unchecked Sendable {
    private let lock = NSLock()
    private var current: T
    init(_ value: T) { current = value }
    var value: T {
        get { lock.lock(); defer { lock.unlock() }; return current }
        set { lock.lock(); current = newValue; lock.unlock() }
    }
    func mutate(_ change: (inout T) -> Void) { lock.lock(); change(&current); lock.unlock() }
}

final class LogCapture: @unchecked Sendable {
    private let lock = NSLock()
    private var entries: [(ApptorLogLevel, String)] = []

    var sink: ApptorLogger.Sink {
        { [self] level, message in lock.lock(); entries.append((level, message)); lock.unlock() }
    }
    func messages(_ level: ApptorLogLevel) -> [String] {
        lock.lock(); defer { lock.unlock() }
        return entries.filter { $0.0 == level }.map(\.1)
    }
    var all: [String] { lock.lock(); defer { lock.unlock() }; return entries.map(\.1) }
}

final class ManualForeground: ForegroundTrigger, @unchecked Sendable {
    private let handler = Box<(@Sendable () -> Void)?>(nil)
    private let activeHandler = Box<(@Sendable () -> Void)?>(nil)
    func start(_ onForeground: @escaping @Sendable () -> Void) { handler.value = onForeground }
    func startActive(_ onActive: @escaping @Sendable () -> Void) { activeHandler.value = onActive }
    func fire() { handler.value?() }
    /// The app became active (e.g. the permission dialog was dismissed).
    func fireActive() { activeHandler.value?() }
}

struct FixedNotificationSettings: NotificationSettingsProvider {
    let allowed: Box<Bool>
    func pushAllowed() async -> Bool { allowed.value }
}

final class InMemoryPendingLogoutStore: PendingLogoutStore, @unchecked Sendable {
    let stored = Box<PendingLogout?>(nil)
    /// When set, how many more writes succeed; every later one fails (a full disk).
    let writesLeft = Box<Int?>(nil)
    func load() -> PendingLogout? { stored.value }
    func save(_ pending: PendingLogout) { if write() { stored.value = pending } }
    func clear() { if write() { stored.value = nil } }
    private func write() -> Bool {
        var ok = true
        writesLeft.mutate { left in
            guard let n = left else { return }
            ok = n > 0
            left = max(n - 1, 0)
        }
        return ok
    }
}

final class InMemoryInputsStore: InputsStore, @unchecked Sendable {
    let stored = Box(StoredInputs())
    /// Simulates the file before the first unlock after a reboot.
    let locked = Box(false)
    func load() throws -> StoredInputs {
        if locked.value { throw CocoaError(.fileReadNoPermission) }
        return stored.value
    }
    func save(_ inputs: StoredInputs) {
        if !locked.value { stored.value = inputs }
    }
}

/// Everything one test's SDK runs against. A second `client()` from the
/// same harness is the same app after a restart.
final class Harness: @unchecked Sendable {
    let server: StubServer
    let secure = InMemorySecureStore()
    let marker = InMemoryMarkerStore()
    let inputs = InMemoryInputsStore()
    let pendingLogout = InMemoryPendingLogoutStore()
    let clock = Box(Date(timeIntervalSince1970: 1_800_000_000))
    let allowed = Box(true)
    let apnsEnvironment = Box("sandbox")
    let authTimeout = Box<TimeInterval>(10)
    let foreground = ManualForeground()
    let logs = LogCapture()
    let dir = temporaryDirectory()

    init(_ respond: StubServer.Responder? = nil) { server = StubServer(respond) }

    func dependencies() -> ApptorDependencies {
        let (secure, marker, dir, clock, allowed, env) = (secure, marker, dir, clock, allowed, apnsEnvironment)
        return ApptorDependencies(
            makeInstallation: { _ in
                Installation(store: secure, marker: marker, legacyDefaults: nil, protectedDataAvailable: { true })
            },
            queueFileURL: { dir.appendingPathComponent("queue.json") },
            sessionConfiguration: {
                let config = APIClient.sessionConfiguration()
                config.protocolClasses = [RoutingStubProtocol.self]
                return config
            },
            inputs: inputs,
            pendingLogout: pendingLogout,
            notificationSettings: FixedNotificationSettings(allowed: allowed),
            apnsEnvironment: { env.value },
            foreground: foreground,
            clock: { clock.value },
            deviceInfo: { DeviceInfo(appVersion: "1.2.3", osVersion: "17.4", locale: "en-US", timezone: "Europe/Paris") },
            logSink: logs.sink,
            backoff: { _ in 0.01 },
            authTimeout: authTimeout.value,
            sharedStore: { _ in nil }
        )
    }

    func client() -> ApptorClient { ApptorClient(dependencies: dependencies()) }

    func options(
        baseURL: URL?? = .none,
        authHandler: (@Sendable (String) async -> String?)? = nil,
        logLevel: ApptorLogLevel = .debug
    ) -> ApptorOptions {
        ApptorOptions(
            environment: .production,
            baseURL: baseURL ?? server.baseURL,
            authHandler: authHandler,
            logLevel: logLevel
        )
    }

    /// An initialized client with a device token.
    func started(authHandler: (@Sendable (String) async -> String?)? = nil) async -> ApptorClient {
        let client = client()
        client.initialize(appKey: "pk.dev.demo.abc", options: options(authHandler: authHandler))
        client.setDeviceToken(Data([0xAB, 0x01]))
        await client.idle()
        return client
    }
}

// MARK: - Registration

@Suite struct ApptorRegistrationTests {
    @Test func customerWithAnAuthHandlerSendsTheIdentityHeader() async throws {
        let h = Harness()
        let asked = Box<[String]>([])
        let client = await h.started(authHandler: { id in asked.mutate { $0.append(id) }; return "jwt" })
        client.setCustomer("C1")
        await client.idle()

        let last = try #require(h.server.registers.last)
        #expect(last.header("X-Apptor-Identity") == "jwt")
        #expect(last.header("Authorization") == nil)
        #expect(last.header("X-Apptor-App-Key") == "pk.dev.demo.abc")
        #expect(last.json["customerId"] as? String == "C1")
        #expect(asked.value == ["C1"])
    }

    @Test func withoutAHandlerThereIsNoIdentityHeader() async throws {
        let h = Harness()
        let client = await h.started()
        client.setCustomer("C1")
        await client.idle()
        let last = try #require(h.server.registers.last)
        #expect(last.json["customerId"] as? String == "C1")
        #expect(last.header("X-Apptor-Identity") == nil)
    }

    @Test func theHandlerIsOnlyCalledWhenACustomerIsSet() async throws {
        let h = Harness()
        let asked = Box(0)
        _ = await h.started(authHandler: { _ in asked.mutate { $0 += 1 }; return "jwt" })
        #expect(h.server.registers.count == 1)
        #expect(h.server.registers[0].header("X-Apptor-Identity") == nil)
        #expect(asked.value == 0)
    }

    @Test func theFirstRegisterSendsConsentOffUntilItIsSet() async throws {
        let h = Harness()
        _ = await h.started()
        let first = try #require(h.server.registers.first)
        #expect(first.json["pushConsent"] as? Bool == false)
    }

    @Test func consentOffAfterOnIsSentWithAHigherSeq() async throws {
        let h = Harness()
        let client = await h.started()
        client.setPushConsent(true)
        await client.idle()
        let on = try #require(h.server.registers.last)
        #expect(on.json["pushConsent"] as? Bool == true)
        client.setPushConsent(false)
        await client.idle()
        let off = try #require(h.server.registers.last)
        #expect(off.json["pushConsent"] as? Bool == false)
        #expect(off.seq > on.seq)
    }

    @Test func twoIdenticalTokensSendOneRequest() async throws {
        let h = Harness()
        let client = await h.started()
        client.setDeviceToken(Data([0xAB, 0x01]))
        await client.idle()
        #expect(h.server.registers.count == 1)
    }

    @Test func theTokenIsSentAsLowercaseHex() async throws {
        let h = Harness()
        _ = await h.started()
        let body = try #require(h.server.registers.first).json
        #expect(body["token"] as? String == "ab01")
        #expect(body["tokenType"] as? String == "apns")
        #expect(body["platform"] as? String == "ios")
        #expect(body["apnsEnvironment"] as? String == "sandbox")
        #expect(body["sdkVersion"] as? String == ApptorEngine.sdkVersion)
        #expect(body["appVersion"] as? String == "1.2.3")
        #expect(body["osVersion"] as? String == "17.4")
        #expect(body["locale"] as? String == "en-US")
        #expect(body["timezone"] as? String == "Europe/Paris")
    }

    @Test func nothingIsSentBeforeThereIsAToken() async throws {
        let h = Harness()
        let client = h.client()
        client.initialize(appKey: "pk.dev.demo.abc", options: h.options())
        client.setCustomer("C1")
        client.setPushConsent(true)
        await client.idle()
        #expect(h.server.requests.isEmpty)
        client.setDeviceToken(Data([0x01]))
        await client.idle()
        let body = try #require(h.server.registers.last).json
        #expect(body["customerId"] as? String == "C1")
        #expect(body["pushConsent"] as? Bool == true)
    }

    @Test func osPushAllowedComesFromTheNotificationSettings() async throws {
        let h = Harness()
        h.allowed.value = false
        _ = await h.started()
        #expect(try #require(h.server.registers.first).json["osPushAllowed"] as? Bool == false)
    }

    @Test func authorizedProvisionalAndEphemeralCountAsAllowed() {
        #expect(SystemNotificationSettings.allowed(.authorized))
        #expect(SystemNotificationSettings.allowed(.provisional))
        #expect(!SystemNotificationSettings.allowed(.denied))
        #expect(!SystemNotificationSettings.allowed(.notDetermined))
        #if os(iOS)
        #expect(SystemNotificationSettings.allowed(.ephemeral))
        #endif
    }

    // MARK: Identity

    @Test func anAnonymousAnswerWithACustomerSetLogsOneWarning() async throws {
        let h = Harness { req, _ in StubServer.applied(req, identity: "anonymous") }
        let client = h.client()
        client.initialize(appKey: "pk.dev.demo.abc", options: h.options())
        client.setCustomer("C1")
        client.setDeviceToken(Data([0xAB, 0x01]))
        await client.idle()
        #expect(h.server.registers.count == 1)
        let warnings = h.logs.messages(.warning).filter { $0.contains("anonymous") }
        #expect(warnings.count == 1)
    }

    @Test func anAnonymousAnswerWithoutACustomerLogsNothing() async throws {
        let h = Harness { req, _ in StubServer.applied(req, identity: "anonymous") }
        _ = await h.started()
        #expect(h.logs.messages(.warning).filter { $0.contains("anonymous") }.isEmpty)
    }

    @Test func theTokenIsFetchedWhenTheRegisterIsSentNotWhenItIsQueued() async throws {
        let token = Box("jwt-1")
        // The first attempt is answered 503; the token changes before the retry.
        let h = Harness { req, index in
            if req.path == "devices", index == 0 { token.value = "jwt-2"; return (503, Data()) }
            return StubServer.applied(req)
        }
        let client = h.client()
        client.initialize(appKey: "pk.dev.demo.abc", options: h.options(authHandler: { _ in token.value }))
        client.setCustomer("C1")
        client.setDeviceToken(Data([0xAB, 0x01]))
        await h.server.waitFor(count: 2)
        let registers = h.server.registers
        #expect(registers.count == 2)
        #expect(registers.first?.header("X-Apptor-Identity") == "jwt-1")
        #expect(registers.last?.header("X-Apptor-Identity") == "jwt-2")
        #expect(registers.first?.seq == registers.last?.seq)
    }

    @Test func aTokenRefreshWithACustomerSetCallsTheHandler() async throws {
        let h = Harness()
        let asked = Box(0)
        let client = await h.started(authHandler: { _ in asked.mutate { $0 += 1 }; return "jwt" })
        client.setCustomer("C1")
        await client.idle()
        let before = asked.value
        client.setDeviceToken(Data([0xCD]))
        await client.idle()
        #expect(asked.value == before + 1)
        let last = try #require(h.server.registers.last)
        #expect(last.json["token"] as? String == "cd")
        #expect(last.header("X-Apptor-Identity") == "jwt")
    }

    @Test func aHangingAuthHandlerTimesOutAndTheRegisterGoesWithoutIdentity() async throws {
        let h = Harness()
        h.authTimeout.value = 0.2
        let release = Box(false)
        // Ignores cancellation on purpose: it hangs until the test ends.
        let client = await h.started(authHandler: { _ in
            while !release.value { try? await Task.sleep(nanoseconds: 10_000_000) }
            return "late"
        })
        defer { release.value = true }
        let started = Date()
        client.setCustomer("C1")
        // Let the register reach the hanging handler, then queue a logout behind it.
        try await Task.sleep(nanoseconds: 50_000_000)
        client.logout()
        await client.idle()
        #expect(Date().timeIntervalSince(started) < 5)

        let withCustomer = try #require(h.server.registers.first { $0.json["customerId"] as? String == "C1" })
        #expect(withCustomer.header("X-Apptor-Identity") == nil)
        #expect(h.server.logouts.count == 1) // not blocked behind the handler
        #expect(h.logs.messages(.warning).contains { $0.contains("timed out") })
    }

    @Test func theIdentityTokenIsNeverLogged() async throws {
        let h = Harness { req, _ in StubServer.applied(req, identity: "anonymous") }
        let client = await h.started(authHandler: { _ in "secret-identity-token" })
        client.setCustomer("C1")
        client.logout()
        await client.idle()
        #expect(!h.logs.all.contains { $0.contains("secret-identity-token") })
    }

    // MARK: Logout

    @Test func logoutHitsTheLogoutPathWithTheNextSeqAndClearsTheCustomer() async throws {
        let h = Harness()
        let client = await h.started()
        client.setCustomer("C1")
        await client.idle()
        let register = try #require(h.server.registers.last)
        let installationId = try #require(register.json["installationId"] as? String)

        client.logout()
        await client.idle()
        let logout = try #require(h.server.logouts.last)
        #expect(logout.path == "devices/\(installationId)/logout")
        #expect(logout.seq == register.seq + 1)
        #expect(logout.json.keys.sorted() == ["seq"])
        // The device stays registered, without a customer.
        let after = try #require(h.server.registers.last)
        #expect(after.seq == register.seq + 2)
        #expect(after.json["customerId"] == nil)
    }

    // MARK: Seq resync

    @Test func aStaleRegisterIsResentOnceWithTheResyncedSeq() async throws {
        // Every register is answered as stale, the resend too: the stored seq
        // is always 39 above the one sent.
        let h = Harness { req, _ in StubServer.answer(req, seq: req.seq + 39) }
        let client = await h.started()
        let registers = h.server.registers
        #expect(registers.count == 2) // the original and one resend, never more
        #expect(registers[0].seq == 1)
        #expect(registers[1].seq == 41)
        #expect(registers[1].json["token"] as? String == "ab01")

        // The counter stays resynced for the next write.
        h.server.setResponder { req, _ in StubServer.applied(req) }
        client.setPushConsent(true)
        await client.idle()
        #expect(h.server.registers.last?.seq == 42)
    }

    @Test func aRegisterAnsweredBelowTheSentSeqIsResentOnceAboveTheStoredSeq() async throws {
        // The backend refused an unverified write beyond its window and
        // answered its lower stored seq (7). The resend is answered 7 again.
        let h = Harness { req, _ in StubServer.answer(req, seq: 7) }
        _ = try Installation(store: h.secure, marker: h.marker, legacyDefaults: nil, protectedDataAvailable: { true })
            .resyncSeq(answered: 1999, ifNewestIs: 0)
        let client = await h.started()
        let registers = h.server.registers
        #expect(registers.map(\.seq) == [2001, 8]) // once, never a loop
        #expect(registers[1].json["token"] as? String == "ab01")

        h.server.setResponder { req, _ in StubServer.applied(req) }
        client.setPushConsent(true)
        await client.idle()
        #expect(h.server.registers.last?.seq == 9)
    }

    @Test func aLogoutAnsweredBelowTheSentSeqIsResentOnce() async throws {
        let h = Harness()
        _ = try Installation(store: h.secure, marker: h.marker, legacyDefaults: nil, protectedDataAvailable: { true })
            .resyncSeq(answered: 1999, ifNewestIs: 0)
        let client = await h.started()
        client.setCustomer("C1")
        await client.idle()
        h.server.setResponder { req, _ in
            req.path == "devices" ? StubServer.applied(req) : StubServer.answer(req, seq: 3)
        }
        client.logout()
        await client.idle()
        #expect(h.server.logouts.map(\.seq) == [2003, 4])
    }

    /// A backend that orders writes by seq like the real one: a write
    /// applies only above the stored seq, and every answer is the stored seq.
    final class SeqBackend: @unchecked Sendable {
        let stored: Box<Int64>
        let applied = Box<[String: Any]>([:])
        init(stored: Int64) { self.stored = Box(stored) }
        func respond(_ req: StubServer.Request) -> (Int, Data) {
            var answer: Int64 = 0
            stored.mutate { current in
                if req.seq > current {
                    current = req.seq
                    if req.path == "devices" { applied.value = req.json } else { applied.value = [:] }
                }
                answer = current
            }
            return StubServer.answer(req, seq: answer)
        }
    }

    @Test func aLateStaleAnswerNeverLowersTheSeqBelowANewerWrite() async throws {
        // The backend is at 40. A (seq 1) is answered 40 and resent as R at 41.
        let backend = SeqBackend(stored: 40)
        let h = Harness { req, _ in backend.respond(req) }
        let client = await h.started()
        #expect(h.server.registers.map(\.seq) == [1, 41])
        let id = try #require(UUID(uuidString: h.server.registers[0].json["installationId"] as? String ?? ""))

        // A write in between: C goes out at 42 and is applied.
        client.setCustomer("C1")
        await client.idle()
        #expect(backend.stored.value == 42)

        // B (seq 2) was in flight alongside A; its answer (40) arrives late.
        let b = RegisterRequest(installationId: id, seq: 2, state: sampleState())
        client.deliver(DeviceAnswer(identity: "not_required", seq: 40), to: .register(b))
        await client.idle()
        #expect(h.server.registers.count == 3) // ignored: a newer write decides

        // The next change must really be applied.
        client.setPushConsent(true)
        await client.idle()
        let applied = backend.applied.value
        #expect(applied["pushConsent"] as? Bool == true)
        #expect(applied["customerId"] as? String == "C1")
        #expect(h.server.registers.last?.seq == 43)
        #expect(backend.stored.value == 43)
    }

    @Test func twoInFlightStaleRegistersAndAWriteBetweenStillEndApplied() async throws {
        let backend = SeqBackend(stored: 40)
        let h = Harness { req, _ in backend.respond(req) }
        let client = h.client()
        client.initialize(appKey: "pk.dev.demo.abc", options: h.options())
        // Three writes issued before any answer is handled: all are stale.
        client.setDeviceToken(Data([0xAB, 0x01]))
        client.setPushConsent(true)
        client.setCustomer("C1")
        await client.idle()
        let id = try #require(UUID(uuidString: h.server.registers[0].json["installationId"] as? String ?? ""))
        client.setCustomer("C2")
        await client.idle()
        // Both early registers' stale answers arrive late.
        for seq: Int64 in [1, 2] {
            client.deliver(DeviceAnswer(identity: "not_required", seq: 40),
                           to: .register(RegisterRequest(installationId: id, seq: seq, state: sampleState())))
        }
        await client.idle()
        client.setPushConsent(false)
        await client.idle()

        let applied = backend.applied.value
        #expect(applied["customerId"] as? String == "C2")
        #expect(applied["pushConsent"] as? Bool == false)
        #expect(applied["token"] as? String == "ab01")
        #expect(h.server.registers.last?.seq == backend.stored.value)
    }

    @Test func aBelowWindowAnswerToAnOlderWriteDoesNotLowerTheSeq() async throws {
        let backend = SeqBackend(stored: 0)
        let h = Harness { req, _ in backend.respond(req) }
        let client = await h.started()
        client.setPushConsent(true)
        await client.idle()
        let id = try #require(UUID(uuidString: h.server.registers[0].json["installationId"] as? String ?? ""))
        // A late "below" answer to seq 1, after seq 2 was issued: ignored.
        client.deliver(DeviceAnswer(identity: "not_required", seq: 0),
                       to: .register(RegisterRequest(installationId: id, seq: 1, state: sampleState())))
        await client.idle()
        #expect(h.server.registers.map(\.seq) == [1, 2])
        client.setCustomer("C1")
        await client.idle()
        #expect(h.server.registers.last?.seq == 3)
        #expect(backend.applied.value["customerId"] as? String == "C1")
    }

    @Test func anEqualAnsweredSeqIsTheAppliedWriteAndIsNotResent() async throws {
        let h = Harness()
        _ = await h.started()
        #expect(h.server.registers.count == 1)
    }

    @Test func aStaleLogoutIsResentOnceWithTheResyncedSeq() async throws {
        let h = Harness()
        let client = await h.started()
        client.setCustomer("C1")
        await client.idle()
        h.server.setResponder { req, _ in
            req.path == "devices" ? StubServer.applied(req) : StubServer.answer(req, seq: 90)
        }
        client.logout()
        await client.idle()
        let logouts = h.server.logouts
        #expect(logouts.count == 2)
        #expect(logouts[0].seq == 3)
        #expect(logouts[1].seq == 91)
        // The register that follows a logout is sent after it.
        #expect((h.server.registers.last?.seq ?? 0) > 91)
    }

    // MARK: Logout confirmed before anything follows it

    /// The paths in the order the server received them: `R` register, `L` logout.
    private func order(_ server: StubServer) -> String {
        server.requests.compactMap { $0.path == "devices" ? "R" : $0.path.hasSuffix("/logout") ? "L" : nil }.joined()
    }

    @Test func aLogoutAnsweredBelowWithACustomerSetIsResentBeforeTheRegister() async throws {
        // The server refuses every logout and answers a fixed lower seq (1).
        let h = Harness { req, _ in
            req.path == "devices" ? StubServer.applied(req) : StubServer.answer(req, seq: 1)
        }
        let client = await h.started()
        client.setCustomer("C1")
        await client.idle()
        client.logout()
        await client.idle()

        #expect(h.server.logouts.map(\.seq) == [3, 2]) // resent once with the resynced seq
        #expect(order(h.server) == "RRLLR")
        let after = try #require(h.server.registers.last)
        #expect(after.seq == 3)
        #expect(after.json["customerId"] == nil)
        #expect(h.pendingLogout.stored.value == nil)
    }

    @Test func aStaleLogoutWithACustomerSetIsResentBeforeTheRegister() async throws {
        let h = Harness { req, _ in
            req.path == "devices" ? StubServer.applied(req) : StubServer.answer(req, seq: 90)
        }
        let client = await h.started()
        client.setCustomer("C1")
        await client.idle()
        client.logout()
        await client.idle()

        #expect(h.server.logouts.map(\.seq) == [3, 91])
        #expect(order(h.server) == "RRLLR")
        #expect(h.server.registers.last?.seq == 92)
        #expect(h.server.registers.last?.json["customerId"] == nil)
    }

    @Test func aLogoutWithNoCustomerSetIsANoOp() async throws {
        let h = Harness()
        let client = await h.started()
        client.logout()
        await client.idle()
        client.logout()
        await client.idle()

        #expect(order(h.server) == "R")
        #expect(h.pendingLogout.stored.value == nil)
        #expect(h.logs.messages(.info).contains { $0.contains("no customer") })
    }

    @Test func aConfirmedLogoutAlwaysRegistersAgainEvenWhenTheStateIsUnchanged() async throws {
        let h = Harness()
        let client = await h.started()
        client.setCustomer("C1")
        await client.idle()
        // The logout is owed (keychain locked), and the same customer signs
        // in again before it goes out: the state equals the last register.
        h.secure.locked = true
        client.logout()
        client.setCustomer("C1")
        await client.idle()
        #expect(order(h.server) == "RR")

        h.secure.locked = false
        h.foreground.fire()
        await client.idle()
        // The server cleared the device on logout, so it is registered again.
        #expect(order(h.server) == "RRLR")
        #expect(h.server.registers.last?.json["customerId"] as? String == "C1")
        #expect(h.server.registers.last?.json["token"] as? String == "ab01")
    }

    @Test func aDroppedLogoutIsStillFollowedByARegister() async throws {
        let h = Harness { req, _ in req.path == "devices" ? StubServer.applied(req) : (400, Data()) }
        let client = await h.started()
        client.setCustomer("C1")
        await client.idle()
        client.logout()
        await client.idle()

        #expect(order(h.server) == "RRLR")
        #expect(h.server.registers.last?.json["customerId"] == nil)
        #expect(h.pendingLogout.stored.value == nil)
    }

    @Test func aLogoutAnsweredWithoutASeqIsConfirmed() async throws {
        let h = Harness { req, _ in req.path == "devices" ? StubServer.applied(req) : (202, Data()) }
        let client = await h.started()
        client.setCustomer("C1")
        await client.idle()
        client.logout()
        await client.idle()

        #expect(order(h.server) == "RRLR")
        #expect(h.server.registers.last?.json["customerId"] == nil)
        #expect(h.pendingLogout.stored.value == nil)
    }

    @Test func aLogoutWhoseAnswerWasLostIsSentAgainOnTheNextLaunch() async throws {
        let h = Harness()
        let first = await h.started()
        first.setCustomer("C1")
        await first.idle()
        // The previous process cleared the customer, sent logout 3 and died
        // before its answer was handled: in flight, but no longer queued.
        h.inputs.stored.mutate { $0.customerId = nil }
        h.pendingLogout.stored.value = PendingLogout(logoutInFlight: 3)
        _ = try Installation(store: h.secure, marker: h.marker, legacyDefaults: nil, protectedDataAvailable: { true })
            .nextSeq()
        let before = h.server.requests.count

        let second = h.client()
        second.initialize(appKey: "pk.dev.demo.abc", options: h.options())
        await second.idle()
        let sent = Array(h.server.requests.dropFirst(before))
        #expect(sent.map { $0.path == "devices" ? "R" : "L" } == ["L", "R"])
        #expect(sent.map(\.seq) == [4, 5])
        #expect(sent.last?.json["customerId"] == nil)
        #expect(h.pendingLogout.stored.value == nil)
    }

    @Test func aLogoutStillQueuedFromTheLastLaunchIsNotSentTwice() async throws {
        let h = Harness()
        let first = await h.started()
        first.setCustomer("C1")
        await first.idle()
        // Logout 3 is queued and recorded as in flight; the app died before
        // sending it.
        h.inputs.stored.mutate { $0.customerId = nil }
        h.pendingLogout.stored.value = PendingLogout(logoutInFlight: 3)
        let id = try Installation(store: h.secure, marker: h.marker, legacyDefaults: nil, protectedDataAvailable: { true })
        let queue = RequestQueue(fileURL: h.dir.appendingPathComponent("queue.json"))
        await queue.enqueue(.logout(LogoutRequest(installationId: try id.id(), seq: try id.nextSeq())))
        let before = h.server.requests.count

        let second = h.client()
        second.initialize(appKey: "pk.dev.demo.abc", options: h.options())
        await second.idle()
        let sent = Array(h.server.requests.dropFirst(before))
        #expect(sent.map { $0.path == "devices" ? "R" : "L" } == ["L", "R"])
        #expect(sent.map(\.seq) == [3, 4])
        #expect(h.pendingLogout.stored.value == nil)
    }

    @Test func aPendingLogoutThatCannotBeSavedIsSentOnceNotInALoop() async throws {
        let h = Harness()
        let client = await h.started()
        client.setCustomer("C1")
        await client.idle()
        // The logout is recorded, then the disk fills up: every later save fails.
        h.pendingLogout.writesLeft.value = 1
        client.logout()
        await client.idle()
        h.foreground.fire()
        await client.idle()

        #expect(order(h.server) == "RRLR")
        #expect(h.server.logouts.map(\.seq) == [3])
        let after = try #require(h.server.registers.last)
        #expect(after.seq == 4)
        #expect(after.json["customerId"] == nil)
    }

    // MARK: Permission changes

    @Test func aPermissionGrantIsRegisteredWhenTheAppBecomesActive() async throws {
        let h = Harness()
        h.allowed.value = false
        let client = await h.started()
        h.allowed.value = true // the user answered the permission dialog
        h.foreground.fireActive()
        await client.idle()
        #expect(h.server.registers.map { $0.json["osPushAllowed"] as? Bool } == [false, true])

        h.foreground.fireActive() // unchanged: nothing is sent
        await client.idle()
        #expect(h.server.registers.count == 2)
    }

    @Test func becomingActiveNeverTriggersThe24HourResend() async throws {
        let h = Harness()
        let client = await h.started()
        h.clock.value = h.clock.value.addingTimeInterval(25 * 3600)
        h.foreground.fireActive()
        await client.idle()
        #expect(h.server.registers.count == 1)
    }

    @Test func becomingActiveBeforeAnyRegisterSendsNothing() async throws {
        let h = Harness()
        let client = h.client()
        client.initialize(appKey: "pk.dev.demo.abc", options: h.options())
        h.foreground.fireActive()
        await client.idle()
        #expect(h.server.requests.isEmpty)
    }

    @Test func refreshPermissionRegistersOnlyAChange() async throws {
        let h = Harness()
        let client = await h.started()
        client.refreshPermission()
        await client.idle()
        #expect(h.server.registers.count == 1)

        h.allowed.value = false
        client.refreshPermission()
        await client.idle()
        #expect(h.server.registers.map { $0.json["osPushAllowed"] as? Bool } == [true, false])
    }

    // MARK: Logging

    @Test func theQueueLogsThroughTheSDKLogger() async throws {
        let h = Harness { req, _ in req.path == "devices" ? (400, Data()) : StubServer.applied(req) }
        _ = await h.started()
        #expect(h.logs.messages(.error).contains { $0.contains("dropped") })
    }

    @Test func logLevelNoneSilencesEverything() async throws {
        let h = Harness { req, _ in req.path == "devices" ? (400, Data()) : StubServer.applied(req) }
        let client = h.client()
        client.logout() // before initialize: would warn
        client.initialize(appKey: "pk.dev.demo.abc", options: h.options(logLevel: .none))
        client.setCustomer("")
        client.setDeviceToken(Data([0xAB, 0x01]))
        await client.idle()
        #expect(h.server.registers.count == 1)
        // Only the call made before initialize, at the default level.
        #expect(h.logs.all.count == 1)
    }

    @Test func aHugeStoredSeqIsNotResyncedPastTheBackendMaximum() async throws {
        let h = Harness { req, _ in StubServer.answer(req, seq: ApptorEngine.maxSeq) }
        _ = await h.started()
        #expect(h.server.registers.count == 1)
    }

    // MARK: 24 h re-send

    @Test func foregroundResendsAnUnchangedStateAtMostOnceIn24Hours() async throws {
        let h = Harness()
        let client = await h.started()
        #expect(h.server.registers.count == 1)

        h.clock.value = h.clock.value.addingTimeInterval(3600)
        h.foreground.fire()
        await client.idle()
        #expect(h.server.registers.count == 1)

        h.clock.value = h.clock.value.addingTimeInterval(24 * 3600)
        h.foreground.fire()
        await client.idle()
        #expect(h.server.registers.count == 2)
        #expect(h.server.registers[1].seq > h.server.registers[0].seq)

        h.foreground.fire()
        await client.idle()
        #expect(h.server.registers.count == 2)
    }

    @Test func foregroundResendsWhenThePermissionChanged() async throws {
        let h = Harness()
        let client = await h.started()
        h.allowed.value = false
        h.foreground.fire()
        await client.idle()
        #expect(h.server.registers.count == 2)
        #expect(h.server.registers.last?.json["osPushAllowed"] as? Bool == false)
    }

    @Test func initializeAfterARestartResendsOnlyAfter24Hours() async throws {
        let h = Harness()
        let first = await h.started()
        first.setPushConsent(true)
        await first.idle()
        #expect(h.server.registers.count == 2)

        h.clock.value = h.clock.value.addingTimeInterval(3600)
        let second = h.client()
        second.initialize(appKey: "pk.dev.demo.abc", options: h.options())
        await second.idle()
        #expect(h.server.registers.count == 2)

        h.clock.value = h.clock.value.addingTimeInterval(24 * 3600)
        let third = h.client()
        third.initialize(appKey: "pk.dev.demo.abc", options: h.options())
        await third.idle()
        #expect(h.server.registers.count == 3)
        // Token and consent were kept across the restarts.
        let last = try #require(h.server.registers.last).json
        #expect(last["token"] as? String == "ab01")
        #expect(last["pushConsent"] as? Bool == true)
    }

    @Test func initializeWithAnotherAppKeyRegistersAgainAtOnce() async throws {
        // A build moved from one environment's key to another's: that
        // environment has never seen this phone, so waiting 24 h loses it.
        let h = Harness()
        _ = await h.started()
        #expect(h.server.registers.count == 1)

        let second = h.client()
        second.initialize(appKey: "pk.staging.demo.xyz", options: h.options())
        await second.idle()
        #expect(h.server.registers.count == 2)
        let last = try #require(h.server.registers.last)
        #expect(last.header("X-Apptor-App-Key") == "pk.staging.demo.xyz")
        #expect(last.json["token"] as? String == "ab01")

        let third = h.client()
        third.initialize(appKey: "pk.staging.demo.xyz", options: h.options())
        await third.idle()
        #expect(h.server.registers.count == 2)
    }

    @Test func initializeWithAnotherBaseURLRegistersAgainAtOnce() async throws {
        let h = Harness()
        _ = await h.started()
        #expect(h.server.registers.count == 1)

        let second = h.client()
        second.initialize(
            appKey: "pk.dev.demo.abc",
            options: h.options(baseURL: h.server.baseURL.appendingPathComponent("proxy"))
        )
        await second.idle()
        #expect(h.server.requests.filter { $0.path == "proxy/devices" }.count == 1)
    }

    // MARK: Logout through a locked keychain

    @Test func aLogoutWhileTheKeychainIsLockedIsSentOnTheNextForeground() async throws {
        let h = Harness()
        let client = await h.started()
        client.setCustomer("C1")
        await client.idle()
        let before = h.server.requests.count

        h.secure.locked = true
        client.logout()
        await client.idle()
        #expect(h.server.requests.count == before)
        #expect(h.inputs.stored.value.customerId == nil) // cleared at once
        #expect(h.pendingLogout.stored.value?.sendLogout == true)

        h.secure.locked = false
        h.foreground.fire()
        await client.idle()
        let logout = try #require(h.server.logouts.last)
        let register = try #require(h.server.registers.last)
        #expect(logout.seq > h.server.registers[0].seq)
        #expect(register.seq > logout.seq)
        #expect(register.json["customerId"] == nil)
        #expect(h.pendingLogout.stored.value == nil)
        #expect(h.server.logouts.count == 1)
    }

    @Test func aPendingLogoutSurvivesARestartEvenWithTheStateFileLocked() async throws {
        let h = Harness()
        let first = await h.started()
        first.setCustomer("C1")
        await first.idle()

        // A launch before the first unlock: neither the keychain nor the
        // state file can be read.
        h.secure.locked = true
        h.inputs.locked.value = true
        let locked = h.client()
        locked.initialize(appKey: "pk.dev.demo.abc", options: h.options())
        locked.logout()
        await locked.idle()
        #expect(h.server.logouts.isEmpty)
        #expect(h.pendingLogout.stored.value == PendingLogout(sendLogout: true, clearCustomer: true))
        #expect(h.inputs.stored.value.customerId == "C1") // not readable, so not touched

        // Next launch, unlocked: the logout goes out and the customer is gone.
        h.secure.locked = false
        h.inputs.locked.value = false
        let second = h.client()
        second.initialize(appKey: "pk.dev.demo.abc", options: h.options())
        await second.idle()
        #expect(h.server.logouts.count == 1)
        #expect(h.inputs.stored.value.customerId == nil)
        #expect(h.server.registers.last?.json["customerId"] == nil)
        #expect(h.pendingLogout.stored.value == nil)
    }

    // MARK: Saved state

    @Test func unreadableSavedStateIsNeverOverwrittenAndIsReadOnceAvailable() async throws {
        let h = Harness()
        let first = await h.started()
        first.setCustomer("C1")
        first.setPushConsent(true)
        await first.idle()
        let sent = h.server.registers.count

        // A relaunch before the first unlock: the saved state cannot be read.
        h.inputs.locked.value = true
        let saved = h.inputs.stored.value
        let second = h.client()
        second.initialize(appKey: "pk.dev.demo.abc", options: h.options())
        second.setDeviceToken(Data([0xEE]))
        await second.idle()
        #expect(h.server.registers.count == sent)
        #expect(h.inputs.stored.value == saved)

        // After the unlock the saved customer and consent are still there.
        h.inputs.locked.value = false
        second.setDeviceToken(Data([0xEE]))
        await second.idle()
        let last = try #require(h.server.registers.last).json
        #expect(last["token"] as? String == "ee")
        #expect(last["customerId"] as? String == "C1")
        #expect(last["pushConsent"] as? Bool == true)
    }

    @Test func aCorruptStateFileIsLoggedWithoutItsContents() throws {
        let url = temporaryDirectory().appendingPathComponent(FileInputsStore.fileName)
        try Data(#"{"token":"secretpushtoken0123","pushConsent":"#.utf8).write(to: url)
        let logs = LogCapture()
        let store = FileInputsStore(url: { url }, log: { ApptorLogger(level: .debug, sink: logs.sink) })
        #expect(try store.load() == StoredInputs())
        #expect(logs.messages(.error).count == 1)
        #expect(!logs.all.contains { $0.contains("secretpushtoken") })

        let silent = LogCapture()
        let quiet = FileInputsStore(url: { url }, log: { ApptorLogger(level: .none, sink: silent.sink) })
        _ = try quiet.load()
        #expect(silent.all.isEmpty)
    }

    @Test func fileInputsStoreReadsWhatItSavedAndIsExcludedFromBackup() throws {
        let url = temporaryDirectory().appendingPathComponent(FileInputsStore.fileName)
        let store = FileInputsStore(url: { url })
        #expect(try store.load() == StoredInputs()) // no file yet
        var inputs = StoredInputs()
        inputs.token = "ab01"
        inputs.pushConsent = true
        store.save(inputs)
        #expect(try store.load() == inputs)
        #expect(try url.resourceValues(forKeys: [.isExcludedFromBackupKey]).isExcludedFromBackup == true)
        try Data("not json".utf8).write(to: url)
        #expect(try store.load() == StoredInputs()) // corrupt: start over
    }

    // MARK: Before initialize, and without a base URL

    @Test func callsBeforeInitializeSendNothingAndDoNotThrow() async throws {
        let h = Harness()
        let client = h.client()
        client.setCustomer("C1")
        client.setPushConsent(true)
        client.setDeviceToken(Data([0xAB, 0x01]))
        client.logout()
        await client.idle()
        #expect(h.server.requests.isEmpty)
        #expect(h.logs.messages(.warning).filter { $0.contains("before Apptor.initialize") }.count == 4)

        // The public facade, never initialized in tests, ignores them too.
        Apptor.setCustomer("C1")
        Apptor.setPushConsent(true)
        Apptor.setDeviceToken(Data([0x01]))
        Apptor.logout()
    }

    @Test func noBaseURLSendsToThePublicGateway() async throws {
        let gateway = StubServer(host: "apptor-apim.azure-api.net")
        let h = Harness()
        let client = h.client()
        client.initialize(appKey: "pk.dev.demo.abc", options: h.options(baseURL: .some(nil)))
        client.setDeviceToken(Data([0xAB, 0x01]))
        await client.idle()
        #expect(h.server.requests.isEmpty)
        let register = try #require(gateway.registers.first)
        #expect(register.urlRequest.url?.absoluteString == "https://apptor-apim.azure-api.net/push/v1/devices")
        #expect(h.logs.messages(.error).isEmpty)
    }
}

// MARK: - APNs environment

@Suite struct ProvisioningProfileTests {
    func profile(_ entitlement: String?) -> Data {
        let value = entitlement.map { "<key>aps-environment</key><string>\($0)</string>" } ?? ""
        let plist = """
        <?xml version="1.0" encoding="UTF-8"?>
        <!DOCTYPE plist PUBLIC "-//Apple//DTD PLIST 1.0//EN" "http://www.apple.com/DTDs/PropertyList-1.0.dtd">
        <plist version="1.0"><dict>
        <key>Name</key><string>Example</string>
        <key>Entitlements</key><dict>\(value)<key>get-task-allow</key><true/></dict>
        </dict></plist>
        """
        // PKCS7 framing around the plist, with bytes that are not UTF-8.
        return Data([0x30, 0x82, 0x1F, 0xFF, 0xFE, 0x00]) + Data(plist.utf8) + Data([0x00, 0xA0, 0xFF, 0x31])
    }

    @Test func developmentIsSandbox() {
        #expect(ProvisioningProfile.apsEnvironment(in: profile("development")) == "development")
        #expect(ProvisioningProfile.apnsEnvironment(profile: profile("development"), simulator: false) == "sandbox")
    }

    @Test func productionIsProduction() {
        #expect(ProvisioningProfile.apnsEnvironment(profile: profile("production"), simulator: false) == "production")
    }

    @Test func noProfileIsAnAppStoreBuildAndProduction() {
        #expect(ProvisioningProfile.apnsEnvironment(profile: nil, simulator: false) == "production")
    }

    @Test func aSimulatorIsAlwaysSandbox() {
        #expect(ProvisioningProfile.apnsEnvironment(profile: profile("production"), simulator: true) == "sandbox")
        #expect(ProvisioningProfile.apnsEnvironment(profile: nil, simulator: true) == "sandbox")
    }

    @Test func aProfileWithoutTheEntitlementOrUnreadableIsProduction() {
        #expect(ProvisioningProfile.apsEnvironment(in: profile(nil)) == nil)
        #expect(ProvisioningProfile.apnsEnvironment(profile: profile(nil), simulator: false) == "production")
        #expect(ProvisioningProfile.apnsEnvironment(profile: Data([0x30, 0x82, 0x00]), simulator: false) == "production")
    }
}

// MARK: - Notifications and hard rules

@Suite struct ApptorNotificationTests {
    let ours: [AnyHashable: Any] = [
        "aps": ["alert": ["title": "Hi", "body": "There"]],
        "apptor": ["v": 1, "sid": "7c1f4104-0000-4000-8000-000000000001", "did": "5a6a6e4a-0000-4000-8000-000000000002"],
    ]
    // Salesforce Marketing Cloud shape.
    let sfmc: [AnyHashable: Any] = [
        "aps": ["alert": "Hello"], "_sid": "SFMC", "_m": "MTIzOjExNDow", "_r": "abc", "_mt": "1",
    ]

    @Test func recognisesOnlyApptorPayloads() {
        #expect(Apptor.isApptorNotification(ours))
        #expect(!Apptor.isApptorNotification(sfmc))
        #expect(!Apptor.isApptorNotification(["apptor": ["v": 2, "sid": "s", "did": "d"]]))
        #expect(!Apptor.isApptorNotification(["apptor": ["v": 1, "sid": "s"]]))
        #expect(!Apptor.isApptorNotification([:]))
    }

    @Test func presentationOptionsAreBannerAndSoundForOursOnly() {
        #expect(Apptor.presentationOptions(userInfo: ours) == [.banner, .sound])
        #expect(Apptor.presentationOptions(userInfo: sfmc) == nil)
    }

    @Test func theSDKNeverRegistersSetsTheDelegateOrSwizzles() throws {
        let sources = URL(fileURLWithPath: #filePath)
            .deletingLastPathComponent().deletingLastPathComponent().deletingLastPathComponent()
            .appendingPathComponent("Sources")
        let files = try #require(FileManager.default.enumerator(at: sources, includingPropertiesForKeys: nil))
            .compactMap { $0 as? URL }.filter { $0.pathExtension == "swift" }
        #expect(!files.isEmpty)
        let forbidden = [
            "registerForRemoteNotifications(", ".delegate =", "method_exchangeImplementations",
            "method_setImplementation", "class_replaceMethod",
        ]
        for file in files {
            let text = try String(contentsOf: file, encoding: .utf8)
            for pattern in forbidden {
                #expect(!text.contains(pattern), "\(file.lastPathComponent) contains \(pattern)")
            }
        }
    }
}

// MARK: - installationId

@Suite struct InstallationIdTests {
    @Test func isNilBeforeInitializeAndCreatesNothing() async {
        let h = Harness()
        let client = h.client()
        await client.idle()
        #expect(client.installationId == nil)
        #expect(h.secure.peek(Installation.keychainKey) == nil)
    }

    @Test func isNilAfterAFailedInitialize() async {
        let h = Harness()
        let client = h.client()
        client.initialize(appKey: "  ", options: h.options())
        await client.idle()
        #expect(client.installationId == nil)
        #expect(h.secure.peek(Installation.keychainKey) == nil)
    }

    @Test func isTheLowerCaseIdTheRegisterSends() async throws {
        let h = Harness()
        let client = await h.started()
        let id = try #require(client.installationId)
        #expect(id == id.lowercased())
        #expect(UUID(uuidString: id) != nil)
        let register = try #require(h.server.registers.first)
        #expect(register.json["installationId"] as? String == id)
    }

    @Test func isStableAndMatchesTheRegisterMadeLater() async throws {
        let h = Harness()
        let client = h.client()
        client.initialize(appKey: "pk.dev.demo.abc", options: h.options())
        await client.idle()
        let beforeToken = try #require(client.installationId)
        client.setDeviceToken(Data([0xAB, 0x01]))
        await client.idle()
        #expect(client.installationId == beforeToken)
        #expect(h.server.registers.single?.json["installationId"] as? String == beforeToken)
    }

    @Test func isNilWhileTheKeychainIsLocked() async throws {
        let h = Harness()
        let client = await h.started()
        h.secure.locked = true
        #expect(client.installationId == nil)
        h.secure.locked = false
        #expect(client.installationId != nil)
    }

    @Test func isSafeToReadFromManyThreads() async throws {
        let h = Harness()
        let client = await h.started()
        let expected = try #require(client.installationId)
        let ids = await withTaskGroup(of: String?.self) { group in
            for _ in 0..<50 { group.addTask { client.installationId } }
            return await group.reduce(into: [String?]()) { $0.append($1) }
        }
        #expect(ids.allSatisfy { $0 == expected })
    }
}

private extension Array {
    var single: Element? { count == 1 ? first : nil }
}
