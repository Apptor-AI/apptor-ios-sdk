#if SWIFT_PACKAGE
import ApptorPushCore // under CocoaPods the shared files compile into this module
#endif
import Foundation
import UserNotifications

/// Call from your `UNNotificationServiceExtension`:
///
/// ```swift
/// override func didReceive(_ request: UNNotificationRequest,
///                          withContentHandler contentHandler: @escaping (UNNotificationContent) -> Void) {
///     guard ApptorNotificationService.didReceive(request, contentHandler: contentHandler) else {
///         // Not Apptor's: hand it to your other provider's extension code, or
///         // deliver it unchanged. Never drop this branch: iOS would otherwise
///         // hold the notification until the extension's time runs out.
///         contentHandler(request.content)
///         return
///     }
/// }
///
/// override func serviceExtensionTimeWillExpire() {
///     ApptorNotificationService.serviceExtensionTimeWillExpire()
/// }
/// ```
///
/// The extension reports the receipt with the app key, base URL and
/// installation id the app wrote to the App Group; it never reads or writes
/// the keychain. Without them (no App Group, or the app never initialised)
/// it reports nothing and writes nothing, and still shows the notification.
public enum ApptorNotificationService {
    /// The Info.plist key read when `appGroup` is not passed.
    public static let appGroupInfoKey = "ApptorAppGroup"

    /// False when the notification is not Apptor's; `contentHandler` is then
    /// NOT called, and the caller must deliver it (see the example above).
    /// Otherwise downloads the `image` (at most 8 s; attached by the file
    /// extension of its MIME type), posts `received`, and calls
    /// `contentHandler` exactly once, as soon as the content is ready: it
    /// never waits for the post.
    ///
    /// - Parameter appGroup: The App Group given to `ApptorOptions.appGroup`
    ///   in the app. When nil, the extension's Info.plist `ApptorAppGroup`.
    public static func didReceive(
        _ request: UNNotificationRequest,
        appGroup: String? = nil,
        contentHandler: @escaping (UNNotificationContent) -> Void
    ) -> Bool {
        let group = appGroup ?? Bundle.main.object(forInfoDictionaryKey: appGroupInfoKey) as? String
        return registry.service(for: group).didReceive(request, contentHandler: contentHandler)
    }

    /// Delivers every notification still being prepared, with the best
    /// content so far (the original, or with the image if it is attached).
    public static func serviceExtensionTimeWillExpire() {
        registry.all().forEach { $0.serviceExtensionTimeWillExpire() }
    }

    private static let registry = Registry()

    /// One live service per App Group (in practice exactly one).
    private final class Registry: @unchecked Sendable {
        private let lock = NSLock()
        private var services: [String: NotificationService] = [:]

        func service(for appGroup: String?) -> NotificationService {
            lock.lock(); defer { lock.unlock() }
            let key = appGroup ?? ""
            if let existing = services[key] { return existing }
            let service = NotificationService(environment: .live(appGroup: appGroup))
            services[key] = service
            return service
        }

        func all() -> [NotificationService] {
            lock.lock(); defer { lock.unlock() }
            return Array(services.values)
        }
    }
}

// MARK: - Image download

struct DownloadedImage: Sendable {
    /// A file the caller may move; it is removed after use.
    var fileURL: URL
    var mimeType: String?
}

protocol ImageDownloading: Sendable {
    func download(_ url: URL) async throws -> DownloadedImage
}

struct ImageDownloadError: Error {}

/// An ephemeral `URLSession` download, bounded by the image timeout.
struct URLSessionImageDownloader: ImageDownloading {
    let timeout: TimeInterval
    let maxBytes: Int

    func download(_ url: URL) async throws -> DownloadedImage {
        guard url.scheme?.lowercased() == "https" else { throw ImageDownloadError() }
        let config = URLSessionConfiguration.ephemeral
        config.timeoutIntervalForRequest = timeout
        config.timeoutIntervalForResource = timeout
        config.waitsForConnectivity = false
        config.httpCookieAcceptPolicy = .never
        config.httpShouldSetCookies = false
        config.urlCache = nil
        let session = URLSession(configuration: config)
        defer { session.finishTasksAndInvalidate() }
        let (file, response) = try await session.download(for: URLRequest(url: url, timeoutInterval: timeout))
        guard let http = response as? HTTPURLResponse, (200..<300).contains(http.statusCode),
              http.url?.scheme?.lowercased() == "https", // not redirected off https
              http.expectedContentLength <= Int64(maxBytes)
        else {
            try? FileManager.default.removeItem(at: file)
            throw ImageDownloadError()
        }
        return DownloadedImage(fileURL: file, mimeType: http.mimeType)
    }
}

// MARK: - The service

/// Everything the service reads from the system, so tests can replace it.
struct ServiceEnvironment: Sendable {
    static let defaultImageTimeout: TimeInterval = 8
    static let defaultReportTimeout: TimeInterval = 8
    static let defaultMaxImageBytes = 10 * 1024 * 1024
    /// How long after `didReceive` a ready notification still waits for its
    /// receipt post, so most receipts reach the backend at once rather than
    /// at the app's next launch.
    static let defaultReceiptGrace: TimeInterval = 2

    var sharedConfig: @Sendable () -> SharedConfig?
    var sender: @Sendable (SharedConfig) -> RequestSender
    /// Nil without an App Group: nothing is ever written.
    var pendingEvents: PendingEventsStore?
    var downloader: ImageDownloading
    var attachmentDirectory: URL
    var makeAttachment: @Sendable (URL) throws -> UNNotificationAttachment = {
        try UNNotificationAttachment(identifier: "apptor-image", url: $0, options: nil)
    }
    var clock: @Sendable () -> Date = { Date() }
    var imageTimeout: TimeInterval = defaultImageTimeout
    var reportTimeout: TimeInterval = defaultReportTimeout
    var maxImageBytes: Int = defaultMaxImageBytes
    var receiptGrace: TimeInterval = defaultReceiptGrace

    static func live(appGroup: String?) -> ServiceEnvironment {
        let shared = SharedStore(appGroup: appGroup)
        return ServiceEnvironment(
            sharedConfig: { shared?.read() },
            sender: { APIClient(baseURL: $0.baseURL, appKey: $0.appKey) },
            pendingEvents: PendingEventsStore(appGroup: appGroup),
            downloader: URLSessionImageDownloader(timeout: defaultImageTimeout, maxBytes: defaultMaxImageBytes),
            attachmentDirectory: FileManager.default.temporaryDirectory
                .appendingPathComponent("ApptorPush", isDirectory: true)
        )
    }
}

/// Prepares Apptor notifications and reports their receipt. The receipt is
/// posted directly (there is no queue in the extension), bounded by
/// `reportTimeout`, in parallel with the image. Once the content is ready the
/// notification waits for the post only until `receiptGrace` after
/// `didReceive`; when the post has not succeeded by then (or fails, or times
/// out) the event goes to the App Group file the app's queue sends from, and
/// the notification is delivered at once. The receipt is settled once, so a post
/// that succeeds after that writes nothing; the rare duplicate the app then
/// sends is ignored by the backend (first receipt per delivery wins).
final class NotificationService: @unchecked Sendable {
    private let env: ServiceEnvironment
    private let lock = NSLock()
    private var sessions: [UUID: Session] = [:]

    init(environment: ServiceEnvironment) {
        self.env = environment
    }

    func didReceive(_ request: UNNotificationRequest, contentHandler: @escaping (UNNotificationContent) -> Void) -> Bool {
        guard let payload = PushPayload(userInfo: request.content.userInfo) else { return false }
        let env = env
        let config = env.sharedConfig()
        let event = config.flatMap { config in
            payload.deliveryUUID.map {
                PushEvent(installationId: config.installationId, type: .received, deliveryId: $0, at: env.clock())
            }
        }
        let session = Session(original: request.content, handler: contentHandler, event: event,
                              pending: config == nil ? nil : env.pendingEvents)
        let key = UUID()
        lock.lock(); sessions[key] = session; lock.unlock()

        let graceDeadline = Date().addingTimeInterval(env.receiptGrace)
        Task { await Self.report(session, config: config, env: env) }
        Task {
            if let content = await Self.attachImage(payload, to: session.original, env: env) {
                session.setBest(content)
            }
            // Wait for the receipt only until the grace deadline; a post still
            // running then is settled by saving the event for the app, and its
            // later answer changes nothing.
            let remaining = graceDeadline.timeIntervalSinceNow
            if remaining > 0 {
                _ = await withTimeout(remaining) { await session.waitForReport(); return true }
            }
            session.settleReport(save: true)
            session.deliver()
            self.remove(key)
        }
        return true
    }

    func serviceExtensionTimeWillExpire() {
        lock.lock()
        let pending = Array(sessions.values)
        sessions.removeAll()
        lock.unlock()
        pending.forEach { $0.expire() }
    }

    private func remove(_ key: UUID) {
        lock.lock(); sessions[key] = nil; lock.unlock()
    }

    // MARK: Steps

    private static func report(_ session: Session, config: SharedConfig?, env: ServiceEnvironment) async {
        guard let config, let event = session.event else {
            session.settleReport(save: false) // nothing to report
            return
        }
        let sender = env.sender(config)
        let body = PushEvent.eventsBody([event])
        let result = await withTimeout(env.reportTimeout) { await sender.post("events", body: body, identity: nil) }
        switch result {
        case .ok?, .drop?: session.settleReport(save: false) // drop: it can never succeed
        case .retry?, .retryAfter?, nil: session.settleReport(save: true)
        }
    }

    /// The content with the image attached, or nil when there is no usable image.
    private static func attachImage(
        _ payload: PushPayload, to original: UNNotificationContent, env: ServiceEnvironment
    ) async -> UNNotificationContent? {
        guard let url = payload.image, url.scheme?.lowercased() == "https", url.host != nil else { return nil }
        let downloader = env.downloader
        guard let image = await withTimeout(env.imageTimeout, { try? await downloader.download(url) }) else { return nil }
        defer { try? FileManager.default.removeItem(at: image.fileURL) }
        guard let ext = fileExtension(forMimeType: image.mimeType) else { return nil }
        let size = (try? image.fileURL.resourceValues(forKeys: [.fileSizeKey]).fileSize) ?? nil
        guard let size, size > 0, size <= env.maxImageBytes else { return nil }

        let dir = env.attachmentDirectory.appendingPathComponent(UUID().uuidString, isDirectory: true)
        let file = dir.appendingPathComponent("image.\(ext)")
        do {
            try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
            try FileManager.default.moveItem(at: image.fileURL, to: file)
            // On success the system moves the file into its own store.
            let attachment = try env.makeAttachment(file)
            guard let content = original.mutableCopy() as? UNMutableNotificationContent else { return nil }
            content.attachments = [attachment]
            return content
        } catch {
            try? FileManager.default.removeItem(at: dir)
            return nil
        }
    }

    /// `jpg`, `png` or `gif` for those image MIME types; nil for anything else.
    static func fileExtension(forMimeType mimeType: String?) -> String? {
        guard let base = mimeType?.split(separator: ";").first?
            .trimmingCharacters(in: .whitespaces).lowercased() else { return nil }
        switch base {
        case "image/jpeg": return "jpg"
        case "image/png": return "png"
        case "image/gif": return "gif"
        default: return nil
        }
    }

    // MARK: Session

    /// One notification being prepared. The content handler is called
    /// exactly once, by whichever comes first: the finished preparation or
    /// the expiry. The receipt is settled once too: posted, or saved for the app.
    final class Session: @unchecked Sendable {
        let original: UNNotificationContent
        let event: PushEvent?
        private let pending: PendingEventsStore?
        private let lock = NSLock()
        private var handler: ((UNNotificationContent) -> Void)?
        private var best: UNNotificationContent
        private var reportSettled = false
        private var reportWaiters: [CheckedContinuation<Void, Never>] = []

        init(original: UNNotificationContent, handler: @escaping (UNNotificationContent) -> Void,
             event: PushEvent?, pending: PendingEventsStore?) {
            self.original = original
            self.best = original
            self.handler = handler
            self.event = event
            self.pending = pending
        }

        func setBest(_ content: UNNotificationContent) {
            lock.lock(); best = content; lock.unlock()
        }

        func deliver() {
            lock.lock()
            let handler = self.handler
            self.handler = nil
            let content = best
            lock.unlock()
            handler?(content)
        }

        func settleReport(save: Bool) {
            lock.lock()
            let first = !reportSettled
            reportSettled = true
            let waiters = reportWaiters
            reportWaiters = []
            lock.unlock()
            if first, save, let event { pending?.add(event) }
            waiters.forEach { $0.resume() }
        }

        /// Returns once the receipt is settled (posted, saved or nothing to report).
        func waitForReport() async {
            await withCheckedContinuation { (continuation: CheckedContinuation<Void, Never>) in
                lock.lock()
                if reportSettled {
                    lock.unlock()
                    continuation.resume()
                } else {
                    reportWaiters.append(continuation)
                    lock.unlock()
                }
            }
        }

        /// The process may end any moment now: show what there is, and keep
        /// a receipt that has not gone out yet.
        func expire() {
            deliver()
            settleReport(save: true)
        }
    }
}
