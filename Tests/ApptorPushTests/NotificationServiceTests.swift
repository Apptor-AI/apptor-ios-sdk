import Foundation
import Testing
import UserNotifications
@testable import ApptorPushCore
@testable import ApptorPushExtension

// MARK: - Doubles

/// Records every content handed to the content handler.
final class ContentProbe: @unchecked Sendable {
    private let lock = NSLock()
    private var received: [UNNotificationContent] = []

    var handler: (UNNotificationContent) -> Void {
        { [self] content in lock.lock(); received.append(content); lock.unlock() }
    }
    var contents: [UNNotificationContent] { lock.lock(); defer { lock.unlock() }; return received }

    func wait(count: Int = 1, timeout: TimeInterval = 3) async {
        let deadline = Date().addingTimeInterval(timeout)
        while contents.count < count, Date() < deadline {
            try? await Task.sleep(nanoseconds: 5_000_000)
        }
    }
}

final class FakeDownloader: ImageDownloading, @unchecked Sendable {
    enum Mode {
        case fail
        case file(Data, mimeType: String?)
        case hang
        /// Fails after `delay`: gives a fast post time to answer first.
        case failAfter(TimeInterval)
    }

    let mode: Mode
    let calls = Box<[URL]>([])
    let finishedAt = Box<Date?>(nil)
    init(_ mode: Mode) { self.mode = mode }

    func download(_ url: URL) async throws -> DownloadedImage {
        calls.mutate { $0.append(url) }
        switch mode {
        case .fail:
            throw URLError(.notConnectedToInternet)
        case let .file(data, mimeType):
            let file = temporaryDirectory().appendingPathComponent("download.tmp")
            try data.write(to: file)
            return DownloadedImage(fileURL: file, mimeType: mimeType)
        case .hang:
            try? await Task.sleep(nanoseconds: 60_000_000_000)
            throw URLError(.timedOut)
        case let .failAfter(delay):
            try? await Task.sleep(nanoseconds: UInt64(delay * 1_000_000_000))
            finishedAt.value = Date()
            throw URLError(.notConnectedToInternet)
        }
    }
}

/// A post that never answers within a test.
struct HangingSender: RequestSender {
    let started = Box(0)
    func post(_ path: String, body: Data, identity: String?) async -> APIResult {
        started.mutate { $0 += 1 }
        try? await Task.sleep(nanoseconds: 60_000_000_000)
        return .retry
    }
}

/// Answers `answer` after `delay`, and records when it answered.
struct DelayedSender: RequestSender {
    let delay: TimeInterval
    let answer: APIResult
    let answeredAt = Box<Date?>(nil)
    func post(_ path: String, body: Data, identity: String?) async -> APIResult {
        try? await Task.sleep(nanoseconds: UInt64(delay * 1_000_000_000))
        answeredAt.value = Date()
        return answer
    }
}

/// A post the test answers explicitly with `answer(_:)`.
final class ControlledSender: RequestSender, @unchecked Sendable {
    private let lock = NSLock()
    private var continuation: CheckedContinuation<APIResult, Never>?
    private var early: APIResult?
    let started = Box(false)
    let answeredAt = Box<Date?>(nil)

    func post(_ path: String, body: Data, identity: String?) async -> APIResult {
        started.value = true
        return await withCheckedContinuation { continuation in
            lock.lock()
            if let early { lock.unlock(); continuation.resume(returning: early); return }
            self.continuation = continuation
            lock.unlock()
        }
    }

    func answer(_ result: APIResult) {
        lock.lock()
        let continuation = self.continuation
        self.continuation = nil
        if continuation == nil { early = result }
        lock.unlock()
        answeredAt.value = Date()
        continuation?.resume(returning: result)
    }

    func waitStarted() async {
        while !started.value { try? await Task.sleep(nanoseconds: 2_000_000) }
    }
}

/// A 1x1 PNG.
let onePixelPNG = Data(base64Encoded: "iVBORw0KGgoAAAANSUhEUgAAAAEAAAABCAYAAAAfFcSJAAAADUlEQVR42mNkYPhfDwAChwGA60e6kgAAAABJRU5ErkJggg==")!

// MARK: - Notification service extension

@Suite struct NotificationServiceTests {
    static let installationId = UUID(uuidString: "0d9b6f2e-1111-4222-8333-444455556666")!
    static let config = SharedConfig(
        appKey: "pk.dev.cerule.abc",
        baseURL: URL(string: "https://push.example.invalid/push/v1")!,
        installationId: installationId
    )
    static let now = Date(timeIntervalSince1970: 1_800_000_000)

    let dir = temporaryDirectory()
    var pendingURL: URL { dir.appendingPathComponent("pending-events.json") }

    func request(_ userInfo: [AnyHashable: Any]) -> UNNotificationRequest {
        let content = UNMutableNotificationContent()
        content.title = "Hi"
        content.body = "There"
        content.userInfo = userInfo
        return UNNotificationRequest(identifier: UUID().uuidString, content: content, trigger: nil)
    }

    func service(
        config: SharedConfig? = NotificationServiceTests.config,
        sender: RequestSender = FakeSender(),
        downloader: ImageDownloading = FakeDownloader(.fail),
        pending: Bool = true,
        imageTimeout: TimeInterval = 8,
        reportTimeout: TimeInterval = 8,
        maxImageBytes: Int = 10 * 1024 * 1024,
        receiptGrace: TimeInterval = 2,
        configsSeen: Box<[SharedConfig]>? = nil
    ) -> NotificationService {
        let pendingURL = pendingURL
        return NotificationService(environment: ServiceEnvironment(
            sharedConfig: { config },
            sender: { config in configsSeen?.mutate { $0.append(config) }; return sender },
            pendingEvents: pending ? PendingEventsStore(fileURL: pendingURL) : nil,
            downloader: downloader,
            attachmentDirectory: dir.appendingPathComponent("attachments", isDirectory: true),
            clock: { NotificationServiceTests.now },
            imageTimeout: imageTimeout,
            reportTimeout: reportTimeout,
            maxImageBytes: maxImageBytes,
            receiptGrace: receiptGrace
        ))
    }

    func expectReceived(_ post: FakeSender.Post?) throws {
        let post = try #require(post)
        #expect(post.path == "events")
        #expect(post.identity == nil)
        let events = try #require(post.json["events"] as? [[String: Any]])
        #expect(events.count == 1)
        let event = try #require(events.first)
        #expect(Set(event.keys) == ["installationId", "type", "deliveryId", "at"])
        #expect(event["installationId"] as? String == Self.installationId.uuidString.lowercased())
        #expect(event["type"] as? String == "received")
        #expect(event["deliveryId"] as? String == PushPayloadTests.did)
        #expect(event["at"] as? String == "2027-01-15T08:00:00.000Z")
    }

    // MARK: Brief step 1

    @Test func sfmcShapedPayloadIsNotOurs() async {
        let sender = FakeSender()
        let downloader = FakeDownloader(.fail)
        let probe = ContentProbe()
        let handled = service(sender: sender, downloader: downloader)
            .didReceive(request(PushPayloadTests.sfmc), contentHandler: probe.handler)
        #expect(!handled)
        try? await Task.sleep(nanoseconds: 100_000_000)
        #expect(probe.contents.isEmpty) // the app's own extension code handles it
        #expect(await sender.posts.isEmpty)
        #expect(downloader.calls.value.isEmpty)
    }

    @Test func imageFetchFailingDeliversOnceWithoutAttachment() async throws {
        let sender = FakeSender()
        let downloader = FakeDownloader(.fail)
        let probe = ContentProbe()
        let handled = service(sender: sender, downloader: downloader).didReceive(
            request(PushPayloadTests.apptor(image: "https://cdn.example.com/a.png")), contentHandler: probe.handler
        )
        #expect(handled)
        await probe.wait()
        try? await Task.sleep(nanoseconds: 100_000_000)
        #expect(probe.contents.count == 1)
        let content = try #require(probe.contents.first)
        #expect(content.attachments.isEmpty)
        #expect(content.title == "Hi")
        #expect(downloader.calls.value == [URL(string: "https://cdn.example.com/a.png")!])
        try expectReceived(await sender.posts.first)
        #expect(await sender.posts.count == 1)
    }

    @Test func timeExpiryDeliversTheOriginalContentOnce() async throws {
        let probe = ContentProbe()
        let svc = service(sender: HangingSender(), downloader: FakeDownloader(.hang))
        let req = request(PushPayloadTests.apptor(image: "https://cdn.example.com/a.png"))
        #expect(svc.didReceive(req, contentHandler: probe.handler))
        try? await Task.sleep(nanoseconds: 50_000_000)
        #expect(probe.contents.isEmpty)
        svc.serviceExtensionTimeWillExpire()
        #expect(probe.contents.count == 1)
        let content = try #require(probe.contents.first)
        #expect(content.title == "Hi")
        #expect(content.body == "There")
        #expect(content.attachments.isEmpty)
        #expect(content.userInfo["apptor"] != nil)
        svc.serviceExtensionTimeWillExpire()
        try? await Task.sleep(nanoseconds: 200_000_000)
        #expect(probe.contents.count == 1)
        // The post did not finish: the receipt waits in the App Group for the app.
        let saved = PendingEventsStore(fileURL: pendingURL).load()
        #expect(saved.map(\.type) == [.received])
        #expect(saved.first?.deliveryId == UUID(uuidString: PushPayloadTests.did))
        #expect(saved.first?.installationId == Self.installationId)
    }

    // MARK: Images

    @Test func attachesAPNGByItsMimeType() async throws {
        let probe = ContentProbe()
        #expect(service(downloader: FakeDownloader(.file(onePixelPNG, mimeType: "image/png"))).didReceive(
            request(PushPayloadTests.apptor(image: "https://cdn.example.com/no-extension")), contentHandler: probe.handler
        ))
        await probe.wait()
        let content = try #require(probe.contents.first)
        #expect(probe.contents.count == 1)
        let attachment = try #require(content.attachments.first)
        #expect(content.attachments.count == 1)
        #expect(attachment.url.pathExtension == "png")
    }

    @Test(arguments: [
        ("image/jpeg", "jpg"), ("image/png", "png"), ("image/gif", "gif"),
        ("IMAGE/PNG; charset=binary", "png"), ("image/webp", nil), ("text/html", nil), (nil, nil),
    ] as [(String?, String?)])
    func fileExtensionComesFromTheMimeType(mime: String?, ext: String?) {
        #expect(NotificationService.fileExtension(forMimeType: mime) == ext)
    }

    @Test func anUnsupportedMimeTypeGetsNoAttachment() async throws {
        let probe = ContentProbe()
        #expect(service(downloader: FakeDownloader(.file(onePixelPNG, mimeType: "image/webp"))).didReceive(
            request(PushPayloadTests.apptor(image: "https://cdn.example.com/a.webp")), contentHandler: probe.handler
        ))
        await probe.wait()
        #expect(probe.contents.count == 1)
        #expect(probe.contents.first?.attachments.isEmpty == true)
    }

    @Test func anImageOverTheSizeCapGetsNoAttachment() async throws {
        let probe = ContentProbe()
        #expect(service(downloader: FakeDownloader(.file(onePixelPNG, mimeType: "image/png")), maxImageBytes: 10).didReceive(
            request(PushPayloadTests.apptor(image: "https://cdn.example.com/a.png")), contentHandler: probe.handler
        ))
        await probe.wait()
        #expect(probe.contents.count == 1)
        #expect(probe.contents.first?.attachments.isEmpty == true)
    }

    @Test func theDefaultSizeCapIsTenMegabytes() {
        #expect(ServiceEnvironment.defaultMaxImageBytes == 10 * 1024 * 1024)
        #expect(ServiceEnvironment.defaultImageTimeout == 8)
    }

    @Test(arguments: ["http://cdn.example.com/a.png", "ftp://cdn.example.com/a.png", "not a url", "file:///etc/passwd"])
    func onlyHTTPSImagesAreFetched(image: String) async throws {
        let probe = ContentProbe()
        let downloader = FakeDownloader(.file(onePixelPNG, mimeType: "image/png"))
        #expect(service(downloader: downloader).didReceive(
            request(PushPayloadTests.apptor(image: image)), contentHandler: probe.handler
        ))
        await probe.wait()
        #expect(probe.contents.count == 1)
        #expect(probe.contents.first?.attachments.isEmpty == true)
        #expect(downloader.calls.value.isEmpty)
    }

    @Test func aSlowImageIsGivenUpAfterTheImageTimeout() async throws {
        let probe = ContentProbe()
        let started = Date()
        #expect(service(downloader: FakeDownloader(.hang), imageTimeout: 0.2).didReceive(
            request(PushPayloadTests.apptor(image: "https://cdn.example.com/a.png")), contentHandler: probe.handler
        ))
        await probe.wait()
        #expect(Date().timeIntervalSince(started) < 2)
        #expect(probe.contents.count == 1)
        #expect(probe.contents.first?.attachments.isEmpty == true)
    }

    @Test func noImageMeansNoDownload() async {
        let probe = ContentProbe()
        let downloader = FakeDownloader(.fail)
        #expect(service(downloader: downloader).didReceive(request(PushPayloadTests.apptor()), contentHandler: probe.handler))
        await probe.wait()
        #expect(probe.contents.count == 1)
        #expect(downloader.calls.value.isEmpty)
    }

    // MARK: Reporting

    @Test func aSuccessfulPostLeavesNothingPending() async throws {
        let sender = FakeSender()
        let probe = ContentProbe()
        #expect(service(sender: sender).didReceive(request(PushPayloadTests.apptor()), contentHandler: probe.handler))
        await probe.wait()
        try expectReceived(await sender.posts.first)
        #expect(PendingEventsStore(fileURL: pendingURL).load().isEmpty)
    }

    @Test func theReportUsesTheAppGroupConfig() async throws {
        let seen = Box<[SharedConfig]>([])
        let probe = ContentProbe()
        #expect(service(configsSeen: seen).didReceive(request(PushPayloadTests.apptor()), contentHandler: probe.handler))
        await probe.wait()
        try? await Task.sleep(nanoseconds: 100_000_000)
        #expect(seen.value == [Self.config])
    }

    @Test func aFailedPostIsSavedForTheApp() async throws {
        let sender = FakeSender(answers: [.retry])
        let probe = ContentProbe()
        #expect(service(sender: sender).didReceive(request(PushPayloadTests.apptor()), contentHandler: probe.handler))
        await probe.wait()
        #expect(probe.contents.count == 1)
        let saved = PendingEventsStore(fileURL: pendingURL).load()
        #expect(saved == [PushEvent(
            installationId: Self.installationId, type: .received,
            deliveryId: UUID(uuidString: PushPayloadTests.did)!, at: Self.now
        )])
    }

    @Test func aRefusedPostIsNotSaved() async throws {
        let sender = FakeSender(answers: [.drop])
        let probe = ContentProbe()
        #expect(service(sender: sender).didReceive(request(PushPayloadTests.apptor()), contentHandler: probe.handler))
        await probe.wait()
        try? await Task.sleep(nanoseconds: 50_000_000)
        #expect(PendingEventsStore(fileURL: pendingURL).load().isEmpty)
    }

    @Test func aHangingPostIsBoundedAndSaved() async throws {
        let probe = ContentProbe()
        let started = Date()
        #expect(service(sender: HangingSender(), reportTimeout: 0.2).didReceive(
            request(PushPayloadTests.apptor()), contentHandler: probe.handler
        ))
        await probe.wait()
        #expect(Date().timeIntervalSince(started) < 2)
        #expect(probe.contents.count == 1)
        #expect(PendingEventsStore(fileURL: pendingURL).load().map(\.type) == [.received])
    }

    @Test func aPostAnsweringWithinTheGraceIsWaitedForAndNotSaved() async throws {
        let sender = ControlledSender()
        let probe = ContentProbe()
        #expect(service(sender: sender, receiptGrace: 30).didReceive(
            request(PushPayloadTests.apptor()), contentHandler: probe.handler
        ))
        await sender.waitStarted()
        try? await Task.sleep(nanoseconds: 150_000_000)
        #expect(probe.contents.isEmpty) // the content is ready; it waits for the receipt
        sender.answer(.ok(Data("{}".utf8)))
        await probe.wait()
        #expect(probe.contents.count == 1)
        #expect(!FileManager.default.fileExists(atPath: pendingURL.path))
    }

    @Test func aPostPendingPastTheGraceIsSavedAndDeliveredAtTheDeadline() async throws {
        let sender = ControlledSender()
        let probe = ContentProbe()
        let started = Date()
        #expect(service(sender: sender, receiptGrace: 0.3).didReceive(
            request(PushPayloadTests.apptor()), contentHandler: probe.handler
        ))
        await probe.wait()
        let waited = Date().timeIntervalSince(started)
        #expect(waited >= 0.3)
        #expect(waited < 1.5)
        #expect(probe.contents.count == 1)
        #expect(PendingEventsStore(fileURL: pendingURL).load().map(\.type) == [.received])
        // The post's later success writes nothing more.
        try FileManager.default.removeItem(at: pendingURL)
        sender.answer(.ok(Data("{}".utf8)))
        try? await Task.sleep(nanoseconds: 50_000_000)
        #expect(!FileManager.default.fileExists(atPath: pendingURL.path))
        #expect(probe.contents.count == 1)
    }

    @Test func anImageSlowerThanTheGraceIsDeliveredWhenReadyWithNoExtraWait() async throws {
        let sender = ControlledSender()
        let downloader = FakeDownloader(.failAfter(0.4))
        let probe = ContentProbe()
        #expect(service(sender: sender, downloader: downloader, receiptGrace: 0.1).didReceive(
            request(PushPayloadTests.apptor(image: "https://cdn.example.com/a.png")), contentHandler: probe.handler
        ))
        await probe.wait()
        let deliveredAt = Date()
        let imageDone = try #require(downloader.finishedAt.value)
        #expect(deliveredAt.timeIntervalSince(imageDone) < 0.2)
        #expect(probe.contents.count == 1)
        #expect(PendingEventsStore(fileURL: pendingURL).load().map(\.type) == [.received])
        sender.answer(.ok(Data("{}".utf8)))
    }

    @Test func theDefaultReceiptGraceIsTwoSeconds() {
        #expect(ServiceEnvironment.defaultReceiptGrace == 2)
    }

    @Test func aLateFailedPostIsNotSavedTwice() async throws {
        let sender = DelayedSender(delay: 0.3, answer: .retry)
        let probe = ContentProbe()
        #expect(service(sender: sender).didReceive(request(PushPayloadTests.apptor()), contentHandler: probe.handler))
        await probe.wait()
        #expect(PendingEventsStore(fileURL: pendingURL).load().count == 1)
        try FileManager.default.removeItem(at: pendingURL)
        while sender.answeredAt.value == nil { try? await Task.sleep(nanoseconds: 10_000_000) }
        try? await Task.sleep(nanoseconds: 50_000_000)
        #expect(!FileManager.default.fileExists(atPath: pendingURL.path)) // settled once, at delivery
    }

    @Test func theSameDeliveryIsSavedOnce() async throws {
        for _ in 0..<2 {
            let probe = ContentProbe()
            #expect(service(sender: FakeSender(answers: [.retry])).didReceive(
                request(PushPayloadTests.apptor()), contentHandler: probe.handler
            ))
            await probe.wait()
        }
        #expect(PendingEventsStore(fileURL: pendingURL).load().count == 1)
    }

    @Test func withoutAppGroupConfigNothingIsReportedOrWritten() async throws {
        let sender = FakeSender()
        let probe = ContentProbe()
        #expect(service(config: nil, sender: sender).didReceive(
            request(PushPayloadTests.apptor()), contentHandler: probe.handler
        ))
        await probe.wait()
        try? await Task.sleep(nanoseconds: 100_000_000)
        #expect(probe.contents.count == 1)
        #expect(probe.contents.first?.title == "Hi")
        #expect(await sender.posts.isEmpty)
        #expect(!FileManager.default.fileExists(atPath: pendingURL.path))
    }

    @Test func withoutAppGroupConfigAnExpiryWritesNothing() async throws {
        let probe = ContentProbe()
        let svc = service(config: nil, downloader: FakeDownloader(.hang))
        #expect(svc.didReceive(request(PushPayloadTests.apptor(image: "https://cdn.example.com/a.png")), contentHandler: probe.handler))
        svc.serviceExtensionTimeWillExpire()
        #expect(probe.contents.count == 1)
        #expect(!FileManager.default.fileExists(atPath: pendingURL.path))
    }

    @Test func aDeliveryIdThatIsNotAUUIDIsNotReported() async throws {
        let sender = FakeSender()
        let probe = ContentProbe()
        #expect(service(sender: sender).didReceive(request(PushPayloadTests.apptor(did: "d")), contentHandler: probe.handler))
        await probe.wait()
        #expect(probe.contents.count == 1)
        #expect(await sender.posts.isEmpty)
    }

    @Test func anExpiryAfterDeliveryDoesNothing() async throws {
        let probe = ContentProbe()
        let svc = service()
        #expect(svc.didReceive(request(PushPayloadTests.apptor()), contentHandler: probe.handler))
        await probe.wait()
        svc.serviceExtensionTimeWillExpire()
        try? await Task.sleep(nanoseconds: 50_000_000)
        #expect(probe.contents.count == 1)
        #expect(PendingEventsStore(fileURL: pendingURL).load().isEmpty)
    }

    @Test func anExpiryDeliversEveryPendingNotification() async throws {
        let first = ContentProbe(), second = ContentProbe()
        let svc = service(sender: HangingSender(), downloader: FakeDownloader(.hang))
        #expect(svc.didReceive(request(PushPayloadTests.apptor(image: "https://cdn.example.com/a.png")), contentHandler: first.handler))
        #expect(svc.didReceive(request(PushPayloadTests.apptor(image: "https://cdn.example.com/b.png")), contentHandler: second.handler))
        svc.serviceExtensionTimeWillExpire()
        #expect(first.contents.count == 1)
        #expect(second.contents.count == 1)
    }
}

// MARK: - The App Group file of unsent events

@Suite struct PendingEventsStoreTests {
    let url = temporaryDirectory().appendingPathComponent("pending.json")

    func event(_ type: PushEventType, _ deliveryId: UUID = UUID(), at: TimeInterval = 1) -> PushEvent {
        PushEvent(installationId: UUID(), type: type, deliveryId: deliveryId, at: Date(timeIntervalSince1970: at))
    }

    @Test func dedupesOnDeliveryIdAndType() {
        let store = PendingEventsStore(fileURL: url)
        let did = UUID()
        #expect(store.add(event(.received, did)))
        #expect(!store.add(event(.received, did, at: 2)))
        #expect(store.add(event(.opened, did)))
        #expect(store.load().map(\.type) == [.received, .opened])
    }

    @Test func removesOnlyWhatWasTaken() {
        let store = PendingEventsStore(fileURL: url)
        let a = event(.received), b = event(.received)
        store.add(a)
        let taken = store.load()
        store.add(b) // written by the extension meanwhile
        store.remove(taken)
        #expect(store.load() == [b])
    }

    @Test func keepsTheNewestUpToTheCap() {
        let store = PendingEventsStore(fileURL: url)
        let events = (0..<(PendingEventsStore.maxEvents + 5)).map { event(.received, at: Double($0)) }
        events.forEach { store.add($0) }
        #expect(store.load() == Array(events.suffix(PendingEventsStore.maxEvents)))
    }

    @Test func aCorruptFileStartsEmpty() throws {
        try Data("nope".utf8).write(to: url)
        let store = PendingEventsStore(fileURL: url)
        #expect(store.load().isEmpty)
        #expect(store.add(event(.received)))
        #expect(store.load().count == 1)
    }

    @Test func noAppGroupMeansNoStore() {
        #expect(PendingEventsStore(appGroup: nil) == nil)
    }
}
