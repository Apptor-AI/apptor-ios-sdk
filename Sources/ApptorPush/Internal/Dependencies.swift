import ApptorPushCore
import Foundation
import os
import UserNotifications
#if canImport(UIKit)
import UIKit
#endif

/// Everything the engine reads from the system, so tests can replace it.
struct ApptorDependencies: Sendable {
    /// Gets the App Group (the keychain access group).
    var makeInstallation: @Sendable (String?) throws -> InstallationProviding
    var queueFileURL: @Sendable () throws -> URL
    var sessionConfiguration: @Sendable () -> URLSessionConfiguration
    var inputs: InputsStore
    var pendingLogout: PendingLogoutStore
    var notificationSettings: NotificationSettingsProvider
    /// `sandbox` or `production`.
    var apnsEnvironment: @Sendable () -> String
    var foreground: ForegroundTrigger
    var clock: @Sendable () -> Date
    var deviceInfo: @Sendable () -> DeviceInfo
    var logSink: ApptorLogger.Sink
    var backoff: @Sendable (Int) -> TimeInterval
    /// How long a register waits for the app's auth handler before it is
    /// sent without an identity token.
    var authTimeout: TimeInterval = 10
    var sharedStore: @Sendable (String?) -> SharedStore?
    /// The App Group file of events the extension could not send.
    var pendingEvents: @Sendable (String?) -> PendingEventsStore? = { _ in nil }
    /// Opens a tapped notification's link when the app does not.
    var urlOpener: URLOpener = SystemURLOpener()

    static func live() -> ApptorDependencies {
        ApptorDependencies(
            makeInstallation: { appGroup in
                Installation(
                    store: KeychainStore(accessGroup: appGroup),
                    marker: FileMarkerStore(url: try FileMarkerStore.defaultURL())
                )
            },
            queueFileURL: { try RequestQueue.defaultFileURL() },
            sessionConfiguration: { APIClient.sessionConfiguration() },
            inputs: FileInputsStore(),
            pendingLogout: FilePendingLogoutStore(),
            notificationSettings: SystemNotificationSettings(),
            apnsEnvironment: { ProvisioningProfile.apnsEnvironment(profile: ProvisioningProfile.embedded()) },
            foreground: SystemForegroundTrigger(),
            clock: { Date() },
            deviceInfo: { DeviceInfo.current() },
            logSink: ApptorLogger.systemSink,
            backoff: { RequestQueue.defaultBackoff($0) },
            authTimeout: 10,
            sharedStore: { SharedStore(appGroup: $0) },
            pendingEvents: { PendingEventsStore(appGroup: $0) },
            urlOpener: SystemURLOpener()
        )
    }
}

protocol InstallationProviding: AnyObject {
    func id() throws -> UUID
    func nextSeq() throws -> Int64
    func resyncSeq(answered: Int64, ifNewestIs sent: Int64) throws -> Int64?
}

extension Installation: InstallationProviding {}

// MARK: - Logging

struct ApptorLogger: Sendable {
    typealias Sink = @Sendable (ApptorLogLevel, String) -> Void

    var level: ApptorLogLevel
    let sink: Sink

    private static let system = Logger(subsystem: "ai.apptor.push", category: "apptor")

    /// Messages are written by the SDK and never carry a token, so they are public.
    static let systemSink: Sink = { level, message in
        switch level {
        case .debug: system.debug("\(message, privacy: .public)")
        case .info: system.info("\(message, privacy: .public)")
        case .warning: system.warning("\(message, privacy: .public)")
        case .error, .none: system.error("\(message, privacy: .public)")
        }
    }

    func debug(_ message: @autoclosure () -> String) { write(.debug, message) }
    func info(_ message: @autoclosure () -> String) { write(.info, message) }
    func warning(_ message: @autoclosure () -> String) { write(.warning, message) }
    func error(_ message: @autoclosure () -> String) { write(.error, message) }

    /// The logger of the code that runs outside the engine (the state files,
    /// the queue's file, the installation). Its level is the one
    /// `Apptor.initialize` set (`warning` until then); it writes to the
    /// system log.
    static var shared: ApptorLogger { ApptorLogger(level: sharedLevel.value, sink: systemSink) }
    static func setSharedLevel(_ level: ApptorLogLevel) { sharedLevel.value = level }
    private static let sharedLevel = SharedLevel()

    private final class SharedLevel: @unchecked Sendable {
        private let lock = NSLock()
        private var current = ApptorLogLevel.warning
        var value: ApptorLogLevel {
            get { lock.lock(); defer { lock.unlock() }; return current }
            set { lock.lock(); current = newValue; lock.unlock() }
        }
    }

    /// What an error may say in a log line. A decoding error's details can
    /// quote the file it read (which holds the device token), so only its
    /// kind is given.
    static func describe(_ error: Error) -> String {
        error is DecodingError ? "the file is not valid JSON" : error.localizedDescription
    }

    private func write(_ messageLevel: ApptorLogLevel, _ message: () -> String) {
        guard level != .none, messageLevel >= level else { return }
        sink(messageLevel, message())
    }
}

// MARK: - Notification permission

protocol NotificationSettingsProvider: Sendable {
    /// Whether iOS lets the app show notifications.
    func pushAllowed() async -> Bool
}

/// `UNUserNotificationCenter.current()` traps in a process without an app
/// bundle (a test runner), so it is only touched here.
struct SystemNotificationSettings: NotificationSettingsProvider {
    func pushAllowed() async -> Bool {
        let settings = await UNUserNotificationCenter.current().notificationSettings()
        return Self.allowed(settings.authorizationStatus)
    }

    static func allowed(_ status: UNAuthorizationStatus) -> Bool {
        switch status {
        case .authorized, .provisional: return true
        #if os(iOS)
        case .ephemeral: return true
        #endif
        default: return false
        }
    }
}

// MARK: - App foreground

protocol ForegroundTrigger: Sendable {
    /// Calls `onForeground` each time the app comes to the foreground.
    func start(_ onForeground: @escaping @Sendable () -> Void)
    /// Calls `onActive` each time the app becomes active, which includes the
    /// moment a system dialog (the notification permission prompt) closes.
    func startActive(_ onActive: @escaping @Sendable () -> Void)
}

final class SystemForegroundTrigger: ForegroundTrigger, @unchecked Sendable {
    private let lock = NSLock()
    private var observer: NSObjectProtocol?
    private var activeObserver: NSObjectProtocol?

    func start(_ onForeground: @escaping @Sendable () -> Void) {
        #if canImport(UIKit)
        lock.lock(); defer { lock.unlock() }
        guard observer == nil else { return }
        observer = NotificationCenter.default.addObserver(
            forName: UIApplication.willEnterForegroundNotification, object: nil, queue: nil
        ) { _ in onForeground() }
        #endif
    }

    func startActive(_ onActive: @escaping @Sendable () -> Void) {
        #if canImport(UIKit)
        lock.lock(); defer { lock.unlock() }
        guard activeObserver == nil else { return }
        activeObserver = NotificationCenter.default.addObserver(
            forName: UIApplication.didBecomeActiveNotification, object: nil, queue: nil
        ) { _ in onActive() }
        #endif
    }
}

// MARK: - Device facts

struct DeviceInfo: Sendable, Equatable {
    var appVersion: String
    var osVersion: String
    var locale: String
    var timezone: String

    static func current() -> DeviceInfo {
        let v = ProcessInfo.processInfo.operatingSystemVersion
        let os = v.patchVersion == 0
            ? "\(v.majorVersion).\(v.minorVersion)"
            : "\(v.majorVersion).\(v.minorVersion).\(v.patchVersion)"
        return DeviceInfo(
            appVersion: Bundle.main.object(forInfoDictionaryKey: "CFBundleShortVersionString") as? String ?? "",
            osVersion: os,
            locale: languageTag(Locale.current.identifier),
            timezone: TimeZone.current.identifier
        )
    }

    /// `en_US@calendar=gregorian` -> `en-US`.
    static func languageTag(_ identifier: String) -> String {
        let base = identifier.split(separator: "@", maxSplits: 1).first.map(String.init) ?? identifier
        return base.replacingOccurrences(of: "_", with: "-")
    }
}

// MARK: - What the app told the SDK, kept across launches

/// The app's inputs (token, customer, consent) and what was last sent, so a
/// relaunch neither forgets the consent nor re-sends an unchanged state
/// before 24 h.
struct StoredInputs: Codable, Equatable, Sendable {
    var token: String?
    var customerId: String?
    var pushConsent = false
    var lastSent: RegistrationState?
    var lastSentAt: Date?
    /// The installation `lastSent` was sent for: a new id must register again.
    var lastSentInstallationId: UUID?
}

protocol InputsStore: Sendable {
    /// Empty when nothing was saved (or the save is corrupt); throws when the
    /// saved state exists but cannot be read now (before the first unlock).
    func load() throws -> StoredInputs
    func save(_ inputs: StoredInputs)
}

/// `Application Support/apptor-state.json`, excluded from backup: a restore
/// onto another device must not bring this device's token with it.
final class FileInputsStore: InputsStore, @unchecked Sendable {
    static let fileName = "apptor-state.json"

    private let url: () throws -> URL
    private let log: @Sendable () -> ApptorLogger

    init(url: @escaping () throws -> URL = FileInputsStore.defaultURL,
         log: @escaping @Sendable () -> ApptorLogger = { .shared }) {
        self.url = url
        self.log = log
    }

    static func defaultURL() throws -> URL {
        try FileManager.default.url(
            for: .applicationSupportDirectory, in: .userDomainMask, appropriateFor: nil, create: true
        ).appendingPathComponent(fileName)
    }

    func load() throws -> StoredInputs {
        let url = try url()
        guard FileManager.default.fileExists(atPath: url.path) else { return StoredInputs() }
        let data = try Data(contentsOf: url)
        do {
            return try JSONDecoder().decode(StoredInputs.self, from: data)
        } catch {
            log().error("push state file unreadable, starting over: \(ApptorLogger.describe(error))")
            return StoredInputs()
        }
    }

    func save(_ inputs: StoredInputs) {
        do {
            var url = try url()
            try FileManager.default.createDirectory(at: url.deletingLastPathComponent(), withIntermediateDirectories: true)
            try JSONEncoder().encode(inputs).write(to: url, options: .atomic)
            var values = URLResourceValues()
            values.isExcludedFromBackup = true
            try url.setResourceValues(values)
        } catch {
            log().error("push state not saved: \(ApptorLogger.describe(error))")
        }
    }
}

// MARK: - A logout that could not be sent or applied yet

/// A logout the SDK still owes or has not seen confirmed: `sendLogout` until
/// it is queued (the installation id may be unreadable, keychain locked),
/// `clearCustomer` while the saved state was unreadable, `logoutInFlight`
/// (its seq) from when it is queued until its answer confirms it. No register
/// is queued while `sendLogout` or `logoutInFlight` is set. Holds no personal
/// data.
struct PendingLogout: Codable, Equatable, Sendable {
    var sendLogout = false
    var clearCustomer = false
    var logoutInFlight: Int64? = nil
    var isEmpty: Bool { !sendLogout && !clearCustomer && logoutInFlight == nil }
    /// A logout is owed or not yet confirmed: registers wait for it.
    var blocksRegisters: Bool { sendLogout || logoutInFlight != nil }
}

protocol PendingLogoutStore: Sendable {
    func load() -> PendingLogout?
    func save(_ pending: PendingLogout)
    func clear()
}

/// `Application Support/apptor-pending-logout.json` with NO file protection,
/// like the install marker: a logout made before the first unlock (when the
/// keychain and the protected state file are both unreadable) is still
/// recorded. Excluded from backup.
final class FilePendingLogoutStore: PendingLogoutStore, @unchecked Sendable {
    static let fileName = "apptor-pending-logout.json"

    private let url: () throws -> URL
    private let log: @Sendable () -> ApptorLogger

    init(url: @escaping () throws -> URL = FilePendingLogoutStore.defaultURL,
         log: @escaping @Sendable () -> ApptorLogger = { .shared }) {
        self.url = url
        self.log = log
    }

    static func defaultURL() throws -> URL {
        try FileManager.default.url(
            for: .applicationSupportDirectory, in: .userDomainMask, appropriateFor: nil, create: true
        ).appendingPathComponent(fileName)
    }

    func load() -> PendingLogout? {
        guard let url = try? url(), let data = try? Data(contentsOf: url) else { return nil }
        return try? JSONDecoder().decode(PendingLogout.self, from: data)
    }

    func save(_ pending: PendingLogout) {
        do {
            var url = try url()
            try FileManager.default.createDirectory(at: url.deletingLastPathComponent(), withIntermediateDirectories: true)
            #if os(iOS)
            try JSONEncoder().encode(pending).write(to: url, options: [.atomic, .noFileProtection])
            try FileManager.default.setAttributes([.protectionKey: FileProtectionType.none], ofItemAtPath: url.path)
            #else
            try JSONEncoder().encode(pending).write(to: url, options: .atomic)
            #endif
            var values = URLResourceValues()
            values.isExcludedFromBackup = true
            try url.setResourceValues(values)
        } catch {
            log().error("pending logout not saved: \(ApptorLogger.describe(error))")
        }
    }

    func clear() {
        guard let url = try? url() else { return }
        try? FileManager.default.removeItem(at: url)
    }
}

/// Opens a link outside the app.
protocol URLOpener: Sendable {
    func open(_ url: URL)
}

/// `UIApplication.shared.open` on the main thread. Not available in an app
/// extension, which is why the extension links only ApptorPushCore.
struct SystemURLOpener: URLOpener {
    func open(_ url: URL) {
        #if canImport(UIKit)
        // The sync form: the plain `open(url)` call resolves to the async
        // overload inside a Task, which would need an `await`.
        DispatchQueue.main.async {
            UIApplication.shared.open(url, options: [:], completionHandler: nil)
        }
        #endif
    }
}
