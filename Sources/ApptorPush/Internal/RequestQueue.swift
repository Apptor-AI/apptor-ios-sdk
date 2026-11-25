#if SWIFT_PACKAGE
import ApptorPushCore // under CocoaPods the shared files compile into this module
#endif
import Foundation
#if canImport(UIKit)
import UIKit
#endif

struct RegisterRequest: Codable, Equatable, Sendable {
    var installationId: UUID
    var seq: Int64
    var state: RegistrationState
    /// Sent again after a stale answer; such a request is never resent again.
    var isResync: Bool? = nil
}

struct LogoutRequest: Codable, Equatable, Sendable {
    var installationId: UUID
    var seq: Int64
    /// Sent again after a stale answer; such a request is never resent again.
    var isResync: Bool? = nil
}

enum QueuedRequest: Codable, Equatable, Sendable {
    case register(RegisterRequest)
    case logout(LogoutRequest)
    case event(PushEvent)
}

/// The register answer: `seq` is the device's stored seq after the call.
struct RegisterResponse: Codable, Equatable, Sendable {
    var identity: String
    var seq: Int64
}

/// A device-write answer: register `{ identity, seq }`, logout `{ seq }`.
/// `seq` is the device's stored seq after the call.
struct DeviceAnswer: Codable, Equatable, Sendable {
    var identity: String?
    var seq: Int64
}

struct FlushResult: Equatable, Sendable {
    var sent = 0
    var dropped = 0
    /// A request answered Retry; it and everything after it are still queued.
    var retryLater = false
    /// Set while a `Retry-After` wait runs: seconds until the queue sends again.
    var retryAfter: TimeInterval?
    /// The answer to the last register that went through.
    var registerResponse: RegisterResponse?
}

/// The offline queue of device writes and events, persisted as JSON so
/// nothing is lost when the app is killed or offline.
///
/// - A register replaces every queued register of the same installation, and
///   only the newest (highest `seq`) is kept. A logout likewise replaces older
///   device writes of its installation. The backend orders writes by `seq`
///   and ignores stale ones, so sending them would only waste requests.
/// - Events are kept in order, at most `maxEvents`; the oldest are dropped
///   first. They go out in batches of at most `eventsPerRequest`.
/// - A flush sends device writes (by `seq`) and then events. Ok and Drop
///   remove the request; Retry stops the flush and keeps the rest.
///
/// With a sender attached, every enqueue starts a flush, and a Retry
/// schedules another one after an exponential backoff from 30 s.
///
/// A RetryAfter (the gateway's 429 rate limit, or a 503) is a Retry that
/// also holds the queue: until its wait has passed, a flush sends nothing
/// and answers `retryLater`, and the automatic retry fires no earlier than
/// the wait's end, whatever is enqueued or the app does meanwhile. The wait
/// is kept in memory (a new launch starts without it) and capped at
/// `APIClient.maxRetryAfter`, also when the clock moves back.
actor RequestQueue {
    static let fileName = "apptor-queue.json"
    static let maxEvents = 500
    /// Backend `PUSH_SDK_MAX_EVENTS`.
    static let eventsPerRequest = 50

    typealias IdentityProvider = @Sendable (RegisterRequest) async -> String?
    /// Told about every device write that went through, with its answer
    /// (nil when the body is empty or has no usable seq).
    typealias AnswerHandler = @Sendable (QueuedRequest, DeviceAnswer?) async -> Void
    /// Told about every device write the server refused for good (Drop).
    typealias DropHandler = @Sendable (QueuedRequest) async -> Void

    private struct Entry: Codable, Equatable {
        var id: UUID
        var request: QueuedRequest
    }

    /// The SDK's logger: silent at `.none`, never given a token.
    private let log: @Sendable () -> ApptorLogger

    private let fileURL: URL
    private let sender: RequestSender?
    private let identity: IdentityProvider
    private let backoff: @Sendable (Int) -> TimeInterval
    private let onAnswer: AnswerHandler?
    private let onDropped: DropHandler?
    private let willFlush: (@Sendable () async -> Void)?
    private let read: @Sendable (URL) throws -> Data?
    private let now: @Sendable () -> Date
    /// Nothing is sent before this (the last `Retry-After`).
    private var notBefore: Date?
    /// When the armed retry fires.
    private var retryAt: Date?
    /// False while the queue file exists but cannot be read (before the first
    /// unlock after a reboot). The file is then never written and nothing is
    /// sent; what is enqueued meanwhile is kept in memory and merged into the
    /// file's entries once it can be read.
    private var loaded = false

    private var entries: [Entry]
    private var flushing = false
    private var waiters: [CheckedContinuation<Void, Never>] = []
    private var autoTask: Task<Void, Never>?
    private var flushRequested = false
    private var retryTask: Task<Void, Never>?
    private var retryAttempt = 0
    private var foregroundObserver: NSObjectProtocol?

    /// `Application Support/apptor-queue.json`.
    static func defaultFileURL() throws -> URL {
        let dir = try FileManager.default.url(
            for: .applicationSupportDirectory, in: .userDomainMask, appropriateFor: nil, create: true
        )
        return dir.appendingPathComponent(fileName)
    }

    /// 30 s, doubling, at most an hour. `attempt` starts at 1.
    static func defaultBackoff(_ attempt: Int) -> TimeInterval {
        min(30 * pow(2, Double(max(attempt, 1) - 1)), 3600)
    }

    init(
        fileURL: URL,
        sender: RequestSender? = nil,
        identity: @escaping IdentityProvider = { _ in nil },
        backoff: @escaping @Sendable (Int) -> TimeInterval = { RequestQueue.defaultBackoff($0) },
        onAnswer: AnswerHandler? = nil,
        onDropped: DropHandler? = nil,
        willFlush: (@Sendable () async -> Void)? = nil,
        read: @escaping @Sendable (URL) throws -> Data? = { try RequestQueue.readFile($0) },
        log: @escaping @Sendable () -> ApptorLogger = { .shared },
        now: @escaping @Sendable () -> Date = { Date() }
    ) {
        self.now = now
        self.fileURL = fileURL
        self.sender = sender
        self.identity = identity
        self.backoff = backoff
        self.onAnswer = onAnswer
        self.onDropped = onDropped
        self.willFlush = willFlush
        self.read = read
        self.log = log
        self.entries = []
        if let stored = try? Self.load(fileURL, read: read, log: log()) {
            entries = stored
            loaded = true
        } else {
            log().error("push queue file cannot be read yet (device locked since restart); keeping it as it is")
        }
    }

    /// The file's bytes, nil when there is no file. Throws when it exists but
    /// cannot be read.
    static func readFile(_ url: URL) throws -> Data? {
        guard FileManager.default.fileExists(atPath: url.path) else { return nil }
        return try Data(contentsOf: url)
    }

    var pending: [QueuedRequest] { entries.map(\.request) }

    /// Returns false when the request was not queued: an incomplete register
    /// (see `registerBody`), or one older than a queued device write.
    @discardableResult
    func enqueue(_ request: QueuedRequest) -> Bool {
        _ = ensureLoaded()
        guard insert(request) else { return false }
        persist()
        scheduleFlush()
        return true
    }

    /// Applies the collapse rules to `entries`; false when not queued.
    private func insert(_ request: QueuedRequest) -> Bool {
        switch request {
        case let .register(new):
            guard Self.registerBody(new) != nil else {
                log().error("push register not queued: it needs a token (at most 4096), tokenType apns, apnsEnvironment sandbox|production, and a customerId of at most 255")
                return false
            }
            if entries.contains(where: { Self.deviceWrite($0.request, of: new.installationId).map { $0 >= new.seq } ?? false }) {
                return false // a newer device write is already queued
            }
            entries.removeAll { Self.isRegister($0.request, of: new.installationId) }
        case let .logout(new):
            if entries.contains(where: { Self.isLogout($0.request, of: new.installationId, seqAtLeast: new.seq) }) {
                return false
            }
            entries.removeAll { Self.deviceWrite($0.request, of: new.installationId).map { $0 < new.seq } ?? false }
        case .event:
            break
        }
        entries.append(Entry(id: UUID(), request: request))
        trimEvents()
        return true
    }

    /// Reads the file if it was unreadable so far, and merges what was
    /// enqueued meanwhile into it (newer than anything in the file).
    private func ensureLoaded() -> Bool {
        guard !loaded else { return true }
        guard let stored = try? Self.load(fileURL, read: read, log: log()) else { return false }
        let meanwhile = entries
        entries = stored
        loaded = true
        for entry in meanwhile { _ = insert(entry.request) }
        persist()
        return true
    }

    /// Sends what is queued, in order, until done or a Retry.
    func flush(using sender: RequestSender, identity: IdentityProvider? = nil) async -> FlushResult {
        await acquire()
        defer { release() }
        let identity = identity ?? self.identity
        var result = FlushResult()
        if let left = waitLeft() {
            result.retryLater = true
            result.retryAfter = left
            return result
        }
        guard ensureLoaded() else {
            // Sending now could only be followed by older writes from the file.
            result.retryLater = true
            return result
        }
        await willFlush?()

        let deviceWrites = entries
            .filter { if case .event = $0.request { return false } else { return true } }
            .sorted { Self.seq($0.request) < Self.seq($1.request) }
        for entry in deviceWrites where entries.contains(where: { $0.id == entry.id }) {
            let (path, body, token): (String, Data, String?)
            switch entry.request {
            case let .register(request):
                guard let registerBody = Self.registerBody(request) else {
                    // Queued by an older build; the backend would answer 400.
                    _ = record(.drop, for: [entry.id], into: &result)
                    await onDropped?(entry.request)
                    continue
                }
                (path, body, token) = ("devices", registerBody, await identity(request))
            case let .logout(request):
                (path, body, token) = ("devices/\(request.installationId.uuidString.lowercased())/logout", Self.logoutBody(request), nil)
            case .event:
                continue
            }
            let answer = await sender.post(path, body: body, identity: token)
            if case let .ok(data) = answer, case .register = entry.request {
                result.registerResponse = try? JSONDecoder().decode(RegisterResponse.self, from: data)
            }
            guard record(answer, for: [entry.id], into: &result) else { return result }
            switch answer {
            case let .ok(data): await onAnswer?(entry.request, try? JSONDecoder().decode(DeviceAnswer.self, from: data))
            case .drop: await onDropped?(entry.request)
            case .retry, .retryAfter: break
            }
        }

        while true {
            let batch = Array(entries.filter { if case .event = $0.request { return true } else { return false } }
                .prefix(Self.eventsPerRequest))
            guard !batch.isEmpty else { break }
            let events = batch.compactMap { entry -> PushEvent? in
                if case let .event(event) = entry.request { return event } else { return nil }
            }
            let answer = await sender.post("events", body: Self.eventsBody(events), identity: nil)
            guard record(answer, for: batch.map(\.id), into: &result, count: events.count) else { return result }
        }
        return result
    }

    /// Starts a flush of whatever an earlier launch left queued.
    func flushPending() {
        scheduleFlush()
    }

    /// Waits until no automatic flush is running (tests).
    func waitForIdle() async {
        while let task = autoTask { await task.value }
    }

    // MARK: - Automatic flushing

    private func scheduleFlush() {
        guard sender != nil, !entries.isEmpty else { return }
        guard autoTask == nil else { flushRequested = true; return }
        autoTask = Task { await self.autoFlush() }
    }

    private func autoFlush() async {
        guard let sender else { return }
        repeat {
            flushRequested = false
            let result = await flush(using: sender)
            if result.retryLater {
                scheduleRetry()
                break
            }
            retryAttempt = 0
        } while flushRequested && !entries.isEmpty
        autoTask = nil
    }

    /// Arms the retry after the backoff, or at the end of a running
    /// `Retry-After` wait if that is later. An armed retry is only ever moved
    /// later (by a new wait), never earlier.
    private func scheduleRetry() {
        let current = now()
        let wait = waitLeft().map { current.addingTimeInterval($0) }
        if retryTask != nil {
            guard let wait, wait > (retryAt ?? .distantPast) else { return }
            retryTask?.cancel()
        } else {
            retryAttempt += 1
        }
        var at = current.addingTimeInterval(backoff(retryAttempt))
        if let wait, wait > at { at = wait }
        retryAt = at
        let delay = at.timeIntervalSince(current)
        retryTask = Task {
            try? await Task.sleep(nanoseconds: UInt64(max(delay, 0) * 1_000_000_000))
            guard !Task.isCancelled else { return }
            self.retryFired()
        }
    }

    private func retryFired() {
        retryTask = nil
        retryAt = nil
        scheduleFlush()
    }

    /// Seconds left of the `Retry-After` wait, or nil when none runs (or it
    /// is past the cap, after the clock moved back).
    private func waitLeft() -> TimeInterval? {
        guard let notBefore else { return nil }
        let left = notBefore.timeIntervalSince(now())
        guard left > 0, left <= APIClient.maxRetryAfter else {
            self.notBefore = nil
            return nil
        }
        return left
    }

    #if canImport(UIKit)
    /// Flushes whenever the app comes to the foreground.
    func flushOnForeground() {
        guard foregroundObserver == nil else { return }
        foregroundObserver = NotificationCenter.default.addObserver(
            forName: UIApplication.willEnterForegroundNotification, object: nil, queue: nil
        ) { [weak self] _ in
            Task { await self?.scheduleFlush() }
        }
    }
    #endif

    // MARK: - Flush bookkeeping

    private func acquire() async {
        while flushing {
            await withCheckedContinuation { waiters.append($0) }
        }
        flushing = true
    }

    private func release() {
        flushing = false
        let pending = waiters
        waiters = []
        pending.forEach { $0.resume() }
    }

    /// Applies one answer. Returns false when the flush must stop.
    private func record(_ answer: APIResult, for ids: [UUID], into result: inout FlushResult, count: Int = 1) -> Bool {
        switch answer {
        case .ok:
            result.sent += count
        case .drop:
            result.dropped += count
            log().error("push request dropped by the server (400/401/413)")
        case .retry:
            result.retryLater = true
            return false
        case let .retryAfter(seconds):
            result.retryLater = true
            result.retryAfter = seconds
            notBefore = now().addingTimeInterval(seconds)
            log().warning("push API rate limited; sending again in \(Int(seconds.rounded(.up))) s")
            return false
        }
        let done = Set(ids)
        entries.removeAll { done.contains($0.id) }
        persist()
        return true
    }

    private func trimEvents() {
        var excess = entries.filter { if case .event = $0.request { return true } else { return false } }.count - Self.maxEvents
        guard excess > 0 else { return }
        entries.removeAll { entry in
            guard excess > 0, case .event = entry.request else { return false }
            excess -= 1
            return true
        }
    }

    // MARK: - Matching

    /// The seq of a register or logout of `installationId`, else nil.
    private static func deviceWrite(_ request: QueuedRequest, of installationId: UUID) -> Int64? {
        switch request {
        case let .register(r) where r.installationId == installationId: return r.seq
        case let .logout(l) where l.installationId == installationId: return l.seq
        default: return nil
        }
    }

    private static func isRegister(_ request: QueuedRequest, of installationId: UUID) -> Bool {
        if case let .register(r) = request { return r.installationId == installationId }
        return false
    }

    private static func isLogout(_ request: QueuedRequest, of installationId: UUID, seqAtLeast seq: Int64) -> Bool {
        if case let .logout(l) = request { return l.installationId == installationId && l.seq >= seq }
        return false
    }

    private static func seq(_ request: QueuedRequest) -> Int64 {
        switch request {
        case let .register(r): return r.seq
        case let .logout(l): return l.seq
        case .event: return .max
        }
    }

    // MARK: - Bodies (exactly the backend DTOs; an unknown field is a 400)

    private struct RegisterBody: Encodable {
        let installationId: String
        let seq: Int64
        let platform = "ios"
        let token: String
        let tokenType: String
        let apnsEnvironment: String
        let customerId: String?
        let osPushAllowed: Bool
        let pushConsent: Bool
        let appVersion: String
        let sdkVersion: String
        let osVersion: String
        let locale: String
        let timezone: String
    }

    private struct LogoutBody: Encodable { let seq: Int64 }

    /// Backend `RegisterDeviceDto` limits (class-validator counts UTF-16 units).
    enum Limits {
        static let token = 4096
        static let appVersion = 32
        static let sdkVersion = 32
        static let osVersion = 32
        static let locale = 35
        static let timezone = 64
        static let customerId = 255
        static let tokenType = "apns"
        static let apnsEnvironments: Set<String> = ["sandbox", "production"]
    }

    /// The register body, or nil when the backend would refuse it whatever
    /// happens: no token (or one over 4096), a token type other than `apns`,
    /// no valid `apnsEnvironment` (required on iOS), or a `customerId` over
    /// 255 after trimming (never cut: that would name another customer). The version, locale
    /// and timezone fields are clamped to the DTO maxima.
    static func registerBody(_ request: RegisterRequest) -> Data? {
        let s = request.state
        guard let token = s.token, !token.isEmpty, token.utf16.count <= Limits.token,
              let tokenType = s.tokenType, tokenType == Limits.tokenType,
              let apnsEnvironment = s.apnsEnvironment, Limits.apnsEnvironments.contains(apnsEnvironment)
        else { return nil }
        let customer = s.customerId?.trimmingCharacters(in: .whitespacesAndNewlines)
        if let customer, customer.utf16.count > Limits.customerId { return nil }
        return encode(RegisterBody(
            installationId: request.installationId.uuidString.lowercased(),
            seq: request.seq,
            token: token,
            tokenType: tokenType,
            apnsEnvironment: apnsEnvironment,
            customerId: customer?.isEmpty == false ? customer : nil,
            osPushAllowed: s.osPushAllowed,
            pushConsent: s.pushConsent,
            appVersion: clamp(s.appVersion, Limits.appVersion),
            sdkVersion: clamp(s.sdkVersion, Limits.sdkVersion),
            osVersion: clamp(s.osVersion, Limits.osVersion),
            locale: clamp(s.locale, Limits.locale),
            timezone: clamp(s.timezone, Limits.timezone)
        ))
    }

    /// At most `max` UTF-16 units, cut between characters.
    static func clamp(_ value: String, _ max: Int) -> String {
        guard value.utf16.count > max else { return value }
        var out = ""
        var units = 0
        for character in value {
            let size = character.utf16.count
            if units + size > max { break }
            out.append(character)
            units += size
        }
        return out
    }

    static func logoutBody(_ request: LogoutRequest) -> Data {
        encode(LogoutBody(seq: request.seq))
    }

    static func eventsBody(_ events: [PushEvent]) -> Data {
        PushEvent.eventsBody(events)
    }

    private static func encode<T: Encodable>(_ value: T) -> Data {
        let encoder = JSONEncoder()
        encoder.dateEncodingStrategy = .custom { date, encoder in
            let formatter = ISO8601DateFormatter()
            formatter.formatOptions = [.withInternetDateTime, .withFractionalSeconds]
            var container = encoder.singleValueContainer()
            try container.encode(formatter.string(from: date))
        }
        // These types always encode; a failure here is a programming error.
        return (try? encoder.encode(value)) ?? Data("{}".utf8)
    }

    // MARK: - Persistence

    /// Throws only when the file exists but cannot be read; a corrupt file
    /// starts empty.
    private static func load(_ url: URL, read: (URL) throws -> Data?, log: ApptorLogger) throws -> [Entry] {
        guard let data = try read(url) else { return [] }
        do {
            return try JSONDecoder().decode([Entry].self, from: data)
        } catch {
            log.error("push queue file unreadable, starting empty: \(ApptorLogger.describe(error))")
            return []
        }
    }

    private func persist() {
        guard loaded else { return } // never overwrite a file not read yet
        do {
            try FileManager.default.createDirectory(
                at: fileURL.deletingLastPathComponent(), withIntermediateDirectories: true
            )
            try JSONEncoder().encode(entries).write(to: fileURL, options: .atomic)
            // An atomic write replaces the file, so set this after every write.
            var values = URLResourceValues()
            values.isExcludedFromBackup = true
            var url = fileURL
            try url.setResourceValues(values)
        } catch {
            log().error("push queue not saved: \(ApptorLogger.describe(error))")
        }
    }
}
