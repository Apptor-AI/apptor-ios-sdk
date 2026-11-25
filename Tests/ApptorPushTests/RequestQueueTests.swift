import Foundation
import Testing
@testable import ApptorPush
@testable import ApptorPushCore

@Suite struct RequestQueueTests {
    let dir = temporaryDirectory()
    var file: URL { dir.appendingPathComponent(RequestQueue.fileName) }
    let installationId = UUID()

    func register(seq: Int64, appVersion: String) -> QueuedRequest {
        .register(RegisterRequest(installationId: installationId, seq: seq, state: sampleState(appVersion: appVersion)))
    }

    func event(_ n: Int) -> QueuedRequest {
        .event(PushEvent(
            installationId: installationId,
            type: .received,
            deliveryId: UUID(uuidString: String(format: "00000000-0000-0000-0000-%012d", n))!,
            at: Date(timeIntervalSince1970: 1_700_000_000 + Double(n))
        ))
    }

    @Test func aCorruptQueueFileIsLoggedWithoutItsContents() async throws {
        try Data(#"[{"id":"x","request":{"register":{"token":"secretpushtoken0123""#.utf8).write(to: file)
        let logs = LogCapture()
        let queue = RequestQueue(fileURL: file, log: { ApptorLogger(level: .debug, sink: logs.sink) })
        #expect(await queue.pending.isEmpty)
        #expect(logs.messages(.error).count == 1)
        #expect(!logs.all.contains { $0.contains("secretpushtoken") })

        let silent = LogCapture()
        _ = RequestQueue(fileURL: file, log: { ApptorLogger(level: .none, sink: silent.sink) })
        #expect(silent.all.isEmpty)
    }

    @Test func registersCollapseToTheNewest() async throws {
        let queue = RequestQueue(fileURL: file)
        await queue.enqueue(register(seq: 2, appVersion: "2"))
        await queue.enqueue(register(seq: 3, appVersion: "3"))
        await queue.enqueue(register(seq: 1, appVersion: "1"))
        #expect(await queue.pending.count == 1)

        let sender = FakeSender()
        let result = await queue.flush(using: sender)
        let posts = await sender.posts
        #expect(posts.count == 1)
        #expect(posts[0].path == "devices")
        #expect(posts[0].json["seq"] as? Int == 3)
        #expect(posts[0].json["appVersion"] as? String == "3")
        #expect(result.sent == 1)
        #expect(await queue.pending.isEmpty)
    }

    @Test func registerBodyMatchesTheContract() async throws {
        let queue = RequestQueue(fileURL: file)
        await queue.enqueue(register(seq: 7, appVersion: "1.2.3"))
        let sender = FakeSender()
        _ = await queue.flush(using: sender, identity: { _ in "jwt-token" })
        let post = try #require(await sender.posts.first)
        #expect(post.identity == "jwt-token")
        #expect(post.json as NSDictionary == [
            "installationId": installationId.uuidString.lowercased(),
            "seq": 7,
            "platform": "ios",
            "token": "ab01",
            "tokenType": "apns",
            "apnsEnvironment": "sandbox",
            "customerId": "cust-1",
            "pushConsent": true,
            "osPushAllowed": true,
            "appVersion": "1.2.3",
            "sdkVersion": "0.1.0",
            "osVersion": "17.0",
            "locale": "en-US",
            "timezone": "Europe/Paris",
        ] as NSDictionary)
    }

    @Test func registerWithoutCustomerOmitsIt() async throws {
        let queue = RequestQueue(fileURL: file)
        await queue.enqueue(.register(RegisterRequest(installationId: installationId, seq: 1, state: sampleState(customerId: nil))))
        let sender = FakeSender()
        _ = await queue.flush(using: sender)
        let post = try #require(await sender.posts.first)
        #expect(post.json["customerId"] == nil)
        #expect(post.identity == nil)
    }

    /// The backend requires token, tokenType and (iOS) apnsEnvironment; a
    /// register without one is a guaranteed 400, so it is never queued.
    @Test func incompleteRegistersAreRefused() async throws {
        let queue = RequestQueue(fileURL: file)
        let incomplete = [
            sampleState(token: nil), sampleState(token: ""),
            sampleState(tokenType: nil), sampleState(tokenType: "fcm_token"),
            sampleState(apnsEnvironment: nil), sampleState(apnsEnvironment: "staging"),
            sampleState(token: String(repeating: "a", count: 4097)),
        ]
        for (n, state) in incomplete.enumerated() {
            let accepted = await queue.enqueue(.register(RegisterRequest(installationId: installationId, seq: Int64(n + 1), state: state)))
            #expect(accepted == false, "state \(n)")
        }
        #expect(await queue.pending.isEmpty)
        #expect(await queue.enqueue(register(seq: 20, appVersion: "1")))
        #expect(await queue.pending.count == 1)
    }

    /// `customerId` is at most 255 (backend Length(1, 255), after trimming);
    /// longer is refused rather than cut, which would name another customer.
    @Test func overLongCustomerIdIsRefused() async throws {
        let queue = RequestQueue(fileURL: file)
        let long = String(repeating: "c", count: 256)
        #expect(await queue.enqueue(.register(RegisterRequest(installationId: installationId, seq: 1, state: sampleState(customerId: long)))) == false)
        #expect(await queue.pending.isEmpty)
        let max = String(repeating: "c", count: 255)
        #expect(await queue.enqueue(.register(RegisterRequest(installationId: installationId, seq: 2, state: sampleState(customerId: "  \(max)  ")))))
        let sender = FakeSender()
        _ = await queue.flush(using: sender)
        #expect(try #require(await sender.posts.first).json["customerId"] as? String == max)
    }

    /// An incomplete register already on disk (an older SDK wrote it) is
    /// dropped at flush instead of being sent.
    @Test func incompleteRegisterOnDiskIsDroppedNotSent() async throws {
        let entry: [[String: Any]] = [[
            "id": UUID().uuidString,
            "request": ["register": ["_0": [
                "installationId": installationId.uuidString, "seq": 1,
                "state": ["pushConsent": true, "osPushAllowed": true, "appVersion": "1",
                          "sdkVersion": "0.1.0", "osVersion": "17.0", "locale": "en", "timezone": "UTC"],
            ]]],
        ]]
        try JSONSerialization.data(withJSONObject: entry).write(to: file)
        let queue = RequestQueue(fileURL: file)
        #expect(await queue.pending.count == 1)
        let sender = FakeSender()
        let result = await queue.flush(using: sender)
        #expect(await sender.posts.isEmpty)
        #expect(result.dropped == 1)
        #expect(await queue.pending.isEmpty)
    }

    /// Clamped to the DTO maxima (`MaxLength` counts UTF-16 units, and a
    /// clamp never splits a character).
    @Test func registerFieldsAreClampedToTheBackendMaxima() async throws {
        let queue = RequestQueue(fileURL: file)
        let state = sampleState(
            appVersion: String(repeating: "1", count: 40),
            sdkVersion: String(repeating: "s", count: 40),
            osVersion: String(repeating: "9", count: 40),
            locale: String(repeating: "l", count: 50),
            timezone: String(repeating: "😀", count: 40) // 80 UTF-16 units
        )
        await queue.enqueue(.register(RegisterRequest(installationId: installationId, seq: 1, state: state)))
        let sender = FakeSender()
        _ = await queue.flush(using: sender)
        let json = try #require(await sender.posts.first).json
        #expect((json["appVersion"] as? String)?.utf16.count == 32)
        #expect((json["sdkVersion"] as? String)?.utf16.count == 32)
        #expect((json["osVersion"] as? String)?.utf16.count == 32)
        #expect((json["locale"] as? String)?.utf16.count == 35)
        #expect(json["timezone"] as? String == String(repeating: "😀", count: 32))
    }

    @Test func logoutAndEventsUseTheirPaths() async throws {
        let queue = RequestQueue(fileURL: file)
        await queue.enqueue(.logout(LogoutRequest(installationId: installationId, seq: 4)))
        await queue.enqueue(event(1))
        let sender = FakeSender()
        _ = await queue.flush(using: sender)
        let posts = await sender.posts
        #expect(posts.map(\.path) == ["devices/\(installationId.uuidString.lowercased())/logout", "events"])
        #expect(posts[0].json as NSDictionary == ["seq": 4] as NSDictionary)
        let events = try #require(posts[1].json["events"] as? [[String: Any]])
        #expect(events.count == 1)
        #expect(events[0]["type"] as? String == "received")
        #expect(events[0]["installationId"] as? String == installationId.uuidString.lowercased())
        #expect(events[0]["deliveryId"] as? String == "00000000-0000-0000-0000-000000000001")
        #expect(events[0]["at"] as? String == "2023-11-14T22:13:21.000Z")
    }

    @Test func retryKeepsTheRequest() async throws {
        let queue = RequestQueue(fileURL: file)
        await queue.enqueue(register(seq: 1, appVersion: "1"))
        let result = await queue.flush(using: FakeSender(answers: [.retry]))
        #expect(result.retryLater)
        #expect(await queue.pending.count == 1)
        // and it is still there after a restart
        #expect(await RequestQueue(fileURL: file).pending.count == 1)
    }

    @Test func dropRemovesTheRequest() async throws {
        let queue = RequestQueue(fileURL: file)
        await queue.enqueue(register(seq: 1, appVersion: "1"))
        let result = await queue.flush(using: FakeSender(answers: [.drop]))
        #expect(result.dropped == 1)
        #expect(result.retryLater == false)
        #expect(await queue.pending.isEmpty)
        #expect(await RequestQueue(fileURL: file).pending.isEmpty)
    }

    @Test func retryStopsTheFlushAndKeepsWhatFollows() async throws {
        let queue = RequestQueue(fileURL: file)
        await queue.enqueue(register(seq: 1, appVersion: "1"))
        await queue.enqueue(event(1))
        let sender = FakeSender(answers: [.retry])
        _ = await queue.flush(using: sender)
        #expect(await sender.posts.count == 1)
        #expect(await queue.pending.count == 2)
    }

    @Test func eventsKeepTheNewest500InOrder() async throws {
        let queue = RequestQueue(fileURL: file)
        for n in 0..<600 { await queue.enqueue(event(n)) }
        let pending = await queue.pending
        #expect(pending.count == 500)
        #expect(pending.first == event(100))
        #expect(pending.last == event(599))

        let sender = FakeSender()
        let result = await queue.flush(using: sender)
        let posts = await sender.posts
        #expect(posts.count == 10)
        #expect(posts.allSatisfy { ($0.json["events"] as? [Any])?.count == 50 })
        let firstIds = (posts[0].json["events"] as? [[String: Any]])?.first?["deliveryId"] as? String
        #expect(firstIds == "00000000-0000-0000-0000-000000000100")
        #expect(result.sent == 500)
    }

    @Test func registerAnswerIsReturned() async throws {
        let queue = RequestQueue(fileURL: file)
        await queue.enqueue(register(seq: 5, appVersion: "1"))
        let answer = Data(#"{"identity":"verified","seq":9}"#.utf8)
        let result = await queue.flush(using: FakeSender(answers: [.ok(answer)]))
        #expect(result.registerResponse == RegisterResponse(identity: "verified", seq: 9))
    }

    @Test func queueFileIsPersistedAndExcludedFromBackup() async throws {
        let queue = RequestQueue(fileURL: file)
        await queue.enqueue(register(seq: 1, appVersion: "1"))
        await queue.enqueue(event(1))
        let values = try file.resourceValues(forKeys: [.isExcludedFromBackupKey])
        #expect(values.isExcludedFromBackup == true)
        #expect(await RequestQueue(fileURL: file).pending == [register(seq: 1, appVersion: "1"), event(1)])
    }

    @Test func enqueueFlushesWhenASenderIsAttached() async throws {
        let sender = FakeSender()
        let queue = RequestQueue(fileURL: file, sender: sender)
        await queue.enqueue(register(seq: 1, appVersion: "1"))
        await queue.waitForIdle()
        #expect(await sender.posts.count == 1)
        #expect(await queue.pending.isEmpty)
    }

    @Test func autoFlushRetriesWithBackoff() async throws {
        let sender = FakeSender(answers: [.retry, .retry])
        let delays = DelayRecorder()
        let queue = RequestQueue(fileURL: file, sender: sender, backoff: { attempt in
            delays.record(attempt)
            return 0.01
        })
        await queue.enqueue(register(seq: 1, appVersion: "1"))
        for _ in 0..<200 where await !queue.pending.isEmpty {
            try await Task.sleep(nanoseconds: 10_000_000)
        }
        #expect(await sender.posts.count == 3)
        #expect(await queue.pending.isEmpty)
        #expect(delays.attempts == [1, 2])
    }

    @Test func aRateLimitedAnswerKeepsEverythingAndHoldsFlushesUntilRetryAfter() async throws {
        let now = Box(Date(timeIntervalSince1970: 1_700_000_000))
        let queue = RequestQueue(fileURL: file, now: { now.value })
        await queue.enqueue(register(seq: 1, appVersion: "1"))
        await queue.enqueue(event(1))

        let limited = FakeSender(answers: [.retryAfter(120)])
        let first = await queue.flush(using: limited)
        #expect(first.retryLater)
        #expect(first.dropped == 0)
        #expect(first.retryAfter == 120)
        #expect(await limited.posts.count == 1)
        #expect(await queue.pending.count == 2)

        now.value = now.value.addingTimeInterval(60)
        let early = FakeSender()
        let second = await queue.flush(using: early)
        #expect(second.retryLater)
        #expect(second.retryAfter == 60)
        #expect(await early.posts.isEmpty)

        now.value = now.value.addingTimeInterval(60)
        let later = FakeSender()
        let third = await queue.flush(using: later)
        #expect(!third.retryLater)
        #expect(await later.posts.count == 2)
        #expect(await queue.pending.isEmpty)
    }

    @Test func aClockMovedBackNeverHoldsTheQueueLongerThanTheCap() async throws {
        let now = Box(Date(timeIntervalSince1970: 1_700_000_000))
        let queue = RequestQueue(fileURL: file, now: { now.value })
        await queue.enqueue(event(1))
        _ = await queue.flush(using: FakeSender(answers: [.retryAfter(60)]))
        now.value = now.value.addingTimeInterval(-7200)
        let sender = FakeSender()
        #expect(await !queue.flush(using: sender).retryLater)
        #expect(await sender.posts.count == 1)
    }

    @Test func autoFlushWaitsOutRetryAfterEvenWhenMoreIsQueued() async throws {
        let sender = FakeSender(answers: [.retryAfter(0.6)])
        let queue = RequestQueue(fileURL: file, sender: sender, backoff: { _ in 0.01 })
        await queue.enqueue(register(seq: 1, appVersion: "1"))
        try await Task.sleep(nanoseconds: 150_000_000)
        await queue.enqueue(event(1)) // would flush at once without the wait
        try await Task.sleep(nanoseconds: 150_000_000)
        #expect(await sender.posts.count == 1, "the 10 ms backoff must not override Retry-After")
        #expect(await queue.pending.count == 2)
        for _ in 0..<300 where await !queue.pending.isEmpty {
            try await Task.sleep(nanoseconds: 10_000_000)
        }
        #expect(await queue.pending.isEmpty)
        #expect(await sender.posts.count == 3) // the limited register, then the register and the event
    }

    @Test func defaultBackoffStartsAt30sAndIsCapped() {
        #expect(RequestQueue.defaultBackoff(1) == 30)
        #expect(RequestQueue.defaultBackoff(2) == 60)
        #expect(RequestQueue.defaultBackoff(30) == 3600)
    }
}

final class DelayRecorder: @unchecked Sendable {
    private let lock = NSLock()
    private var values: [Int] = []
    func record(_ attempt: Int) { lock.lock(); values.append(attempt); lock.unlock() }
    var attempts: [Int] { lock.lock(); defer { lock.unlock() }; return values }
}

// MARK: - The queue file before the first unlock

final class LockableReader: @unchecked Sendable {
    let locked = Box(false)
    func read(_ url: URL) throws -> Data? {
        if locked.value { throw CocoaError(.fileReadNoPermission) }
        return try RequestQueue.readFile(url)
    }
}

@Suite struct RequestQueueLockedFileTests {
    let dir = temporaryDirectory()
    var url: URL { dir.appendingPathComponent("queue.json") }
    let installationId = UUID()

    func event(_ n: Int) -> QueuedRequest {
        .event(PushEvent(installationId: installationId, type: .received, deliveryId: UUID(), at: Date(timeIntervalSince1970: Double(n))))
    }

    @Test func anUnreadableQueueFileIsNeverOverwrittenNorSentAndIsMergedOnceReadable() async throws {
        let original = RequestQueue(fileURL: url)
        let register = QueuedRequest.register(RegisterRequest(installationId: installationId, seq: 3, state: sampleState()))
        await original.enqueue(register)
        await original.enqueue(event(1))
        let saved = try Data(contentsOf: url)

        let reader = LockableReader()
        reader.locked.value = true
        let queue = RequestQueue(fileURL: url, read: { try reader.read($0) })
        #expect(await queue.enqueue(event(2)))
        #expect(try Data(contentsOf: url) == saved) // not reset, not overwritten

        let sender = FakeSender()
        let locked = await queue.flush(using: sender)
        #expect(locked.retryLater)
        #expect(await sender.posts.isEmpty)
        #expect(try Data(contentsOf: url) == saved)

        reader.locked.value = false
        let result = await queue.flush(using: sender)
        #expect(!result.retryLater)
        let posts = await sender.posts
        #expect(posts.map(\.path) == ["devices", "events"])
        #expect((posts[1].json["events"] as? [Any])?.count == 2) // the saved event and the new one
        #expect(await queue.pending.isEmpty)
    }

    @Test func aQueuedWriteAcceptedWhileLockedFollowsTheCollapseRulesOnMerge() async throws {
        let original = RequestQueue(fileURL: url)
        await original.enqueue(.register(RegisterRequest(installationId: installationId, seq: 3, state: sampleState())))

        let reader = LockableReader()
        reader.locked.value = true
        let queue = RequestQueue(fileURL: url, read: { try reader.read($0) })
        await queue.enqueue(.register(RegisterRequest(installationId: installationId, seq: 5, state: sampleState(pushConsent: false))))
        reader.locked.value = false
        await queue.enqueue(event(1)) // loads and merges
        let registers = await queue.pending.compactMap { request -> Int64? in
            if case let .register(r) = request { return r.seq } else { return nil }
        }
        #expect(registers == [5])
        let reread = RequestQueue(fileURL: url)
        #expect(await reread.pending.count == 2)
    }
}
