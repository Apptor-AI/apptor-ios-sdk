#if SWIFT_PACKAGE
import ApptorPushCore // under CocoaPods the shared files compile into this module
#endif
import Foundation

/// What the static `Apptor` facade calls. Every call becomes a command on one
/// stream that a single task applies in order, so `setCustomer` followed by
/// `setPushConsent` is applied in that order although both return at once.
/// Tests create their own clients with their own dependencies.
final class ApptorClient: Sendable {
    enum Command: Sendable {
        case initialize(appKey: String, options: ApptorOptions)
        case setCustomer(String)
        case logout
        case setPushConsent(Bool)
        case setDeviceToken(Data)
        case foreground
        /// The app became active, or the app called `refreshPermission`: the
        /// notification permission may have changed.
        case permissionMaybeChanged
        /// A tap on an Apptor notification.
        case opened(deliveryId: UUID)
        /// The queue is about to send: a good moment for a pending logout.
        case flushing
        /// A device write's answer; nil when it carried no usable seq.
        case answer(QueuedRequest, DeviceAnswer?)
        /// A device write the server refused for good (Drop).
        case dropped(QueuedRequest)
        case barrier(CheckedContinuation<Void, Never>)
    }

    private let post: @Sendable (Command) -> Void
    private let engine: ApptorEngine
    private let counter = Counter()
    /// Set synchronously by `initialize`, so a tap handled right after it
    /// already asks the app's handler.
    private let urlHandler = Locked<(@Sendable (URL) -> Bool)?>(nil)

    init(dependencies: ApptorDependencies) {
        let (stream, continuation) = AsyncStream<Command>.makeStream(bufferingPolicy: .unbounded)
        let counter = counter
        let post: @Sendable (Command) -> Void = { command in
            counter.posted()
            continuation.yield(command)
        }
        let engine = ApptorEngine(dependencies: dependencies, post: post)
        self.post = post
        self.engine = engine
        Task {
            for await command in stream {
                await engine.run(command)
                counter.processed()
            }
        }
    }

    func initialize(appKey: String, options: ApptorOptions) {
        urlHandler.set(options.urlHandler, ifUnset: true)
        post(.initialize(appKey: appKey, options: options))
    }
    func setCustomer(_ customerId: String) { post(.setCustomer(customerId)) }
    func logout() { post(.logout) }
    func setPushConsent(_ enabled: Bool) { post(.setPushConsent(enabled)) }
    func setDeviceToken(_ token: Data) { post(.setDeviceToken(token)) }
    func refreshPermission() { post(.permissionMaybeChanged) }

    /// This install's id, lower-case, as every register sends it. Nil until
    /// `initialize` has been applied (and after one that failed), or while
    /// the keychain cannot be read. Never awaits the engine: it reads the
    /// installation the engine published, under that installation's lock.
    var installationId: String? {
        guard let installation = engine.startedInstallation.value else { return nil }
        return (try? installation.id())?.uuidString.lowercased()
    }

    /// A notification tap. False when the notification is not Apptor's.
    /// Otherwise queues `opened`, then gives the link, whatever its scheme,
    /// to the app's `urlHandler`. The SDK never opens a link itself: with no
    /// handler, or one that returns false, nothing more happens (the tap has
    /// already brought the app to the foreground).
    func handleNotificationResponse(userInfo: [AnyHashable: Any]) -> Bool {
        guard let payload = PushPayload(userInfo: userInfo) else { return false }
        if let deliveryId = payload.deliveryUUID {
            post(.opened(deliveryId: deliveryId))
        }
        if let link = payload.link {
            _ = urlHandler.value?(link)
        }
        return true
    }

    /// Hands the engine an answer as if the queue had received it (tests:
    /// a late answer to a request that was in flight).
    func deliver(_ answer: DeviceAnswer, to request: QueuedRequest) { post(.answer(request, answer)) }

    /// Returns once every command so far is applied and the queue has nothing
    /// in flight, including the commands those caused (answers, resends).
    /// Retries waiting on their backoff timer are not waited for.
    func idle() async {
        for _ in 0..<100 {
            await withCheckedContinuation { post(.barrier($0)) }
            await engine.waitForQueueIdle()
            if counter.settled { return }
            await Task.yield()
        }
    }

    final class Locked<T>: @unchecked Sendable {
        private let lock = NSLock()
        private var current: T
        private var isSet = false
        init(_ value: T) { current = value }
        var value: T { lock.lock(); defer { lock.unlock() }; return current }
        /// Only the first initialize counts, as in the engine.
        func set(_ value: T, ifUnset: Bool) {
            lock.lock(); defer { lock.unlock() }
            guard !(ifUnset && isSet) else { return }
            current = value
            isSet = true
        }
    }

    private final class Counter: @unchecked Sendable {
        private let lock = NSLock()
        private var postedCount = 0
        private var processedCount = 0
        func posted() { lock.lock(); postedCount += 1; lock.unlock() }
        func processed() { lock.lock(); processedCount += 1; lock.unlock() }
        var settled: Bool { lock.lock(); defer { lock.unlock() }; return postedCount == processedCount }
    }
}

/// The SDK's state and rules. Commands arrive one at a time from `ApptorClient`.
///
/// - Every change of the registration state enqueues a register with the
///   next `seq`, but only when it differs from what was last sent. On
///   initialize and on foreground an unchanged state is re-sent at most once
///   per 24 h.
/// - Push consent is off until the app turns it on.
/// - The identity token is asked for when a register is sent, not when it is
///   queued, and only when a customer is set. It is never logged.
/// - Every device-write answer carries the device's stored seq. An answer
///   above the seq that was sent means the write was stale; one
///   below it means an unverified seq beyond the backend's window was
///   refused. Either way the counter becomes stored+1 and the current state
///   is sent once more. An equal answer is the applied write (the backend
///   echoes the applied seq).
/// - A logout is confirmed before anything follows it. While one is owed or
///   in flight (`PendingLogout.logoutInFlight`) no register is queued, so its
///   answer is still the newest write and a mismatch can be resent once (in
///   `required` identity mode only a logout unlinks the customer). Once it is
///   confirmed (applied, resent once, answered without a seq, or dropped) the
///   current state is always registered again, changed or not: the backend
///   cleared the device's token on logout.
actor ApptorEngine {
    static let sdkVersion = Apptor.sdkVersion
    static let resendInterval: TimeInterval = 24 * 60 * 60
    static let tokenType = "apns"
    /// The backend's `Number.MAX_SAFE_INTEGER` limit on `seq`.
    static let maxSeq: Int64 = 9_007_199_254_740_991

    private struct Running {
        let appKey: String
        let baseURL: URL
        let options: ApptorOptions
        let installation: InstallationProviding
        let queue: RequestQueue
        let apnsEnvironment: String
    }

    private enum Phase {
        case notStarted
        /// Initialize failed (no base URL, no app key): everything is ignored.
        case disabled
        case running(Running)
    }

    /// Set once, when `initialize` starts the SDK, so `ApptorClient.installationId`
    /// can read the id synchronously from any thread. `Installation` is itself
    /// serialised by one process-wide lock.
    nonisolated let startedInstallation = ApptorClient.Locked<InstallationProviding?>(nil)

    private let deps: ApptorDependencies
    private let post: @Sendable (ApptorClient.Command) -> Void
    private var log: ApptorLogger
    private var phase = Phase.notStarted
    private var inputs = StoredInputs()
    /// False while the saved state exists but cannot be read (a launch before
    /// the first unlock). Nothing is saved or sent until it is read, so the
    /// real state is never overwritten with an empty one.
    private var inputsLoaded = false
    private var sharedConfigWritten = false
    /// The pending logout as this process knows it: read from disk once, then
    /// the cache is the truth and the file a best-effort copy for the next
    /// launch. So a save that fails (a full disk) can never make the same
    /// logout be queued again and again within one process.
    private var pendingLogoutCache: PendingLogout?
    private var pendingLogoutLoaded = false

    init(dependencies: ApptorDependencies, post: @escaping @Sendable (ApptorClient.Command) -> Void) {
        self.deps = dependencies
        self.post = post
        self.log = ApptorLogger(level: .warning, sink: dependencies.logSink)
    }

    func run(_ command: ApptorClient.Command) async {
        switch command {
        case let .initialize(appKey, options): await initialize(appKey: appKey, options: options)
        case let .setCustomer(id): await setCustomer(id)
        case .logout: await logout()
        case let .setPushConsent(enabled): await setPushConsent(enabled)
        case let .setDeviceToken(token): await setDeviceToken(token)
        case .foreground:
            if case let .running(r) = phase { await sendSavedEvents(r) }
            await registerIfNeeded(periodic: true)
        case .permissionMaybeChanged: await permissionMaybeChanged()
        case let .opened(deliveryId): await opened(deliveryId)
        case .flushing: if case let .running(r) = phase { await sendPendingLogout(r) }
        case let .answer(request, answer): await handle(answer, to: request)
        case let .dropped(request):
            if case let .running(r) = phase, case let .logout(sent) = request { await logoutConfirmed(sent, r) }
        case let .barrier(done): done.resume()
        }
    }

    func waitForQueueIdle() async {
        if case let .running(r) = phase { await r.queue.waitForIdle() }
    }

    // MARK: - Public calls

    private func initialize(appKey: String, options: ApptorOptions) async {
        guard case .notStarted = phase else {
            log.warning("Apptor.initialize called again; ignored")
            return
        }
        log.level = options.logLevel
        ApptorLogger.setSharedLevel(options.logLevel)
        let appKey = appKey.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !appKey.isEmpty else {
            log.error("Apptor.initialize: the app key is empty. Push is off; nothing will be sent.")
            phase = .disabled
            return
        }
        let baseURL = Endpoints.baseURL(for: options)
        let installation: InstallationProviding
        let queueURL: URL
        do {
            installation = try deps.makeInstallation(options.appGroup)
            queueURL = try deps.queueFileURL()
        } catch {
            log.error("Apptor.initialize: local storage unavailable (\(error.localizedDescription)). Push is off; nothing will be sent.")
            phase = .disabled
            return
        }
        let authHandler = options.authHandler
        let authTimeout = deps.authTimeout
        let log = log
        let post = post
        let queue = RequestQueue(
            fileURL: queueURL,
            sender: APIClient(baseURL: baseURL, appKey: appKey, configuration: deps.sessionConfiguration()),
            identity: { request in
                guard let authHandler, let customer = Self.customer(request.state.customerId) else { return nil }
                guard let token = await Self.identityToken(authHandler, customer: customer, timeout: authTimeout) else {
                    log.warning("the auth handler timed out after \(Int(authTimeout)) s; the register is sent without an identity token")
                    return nil
                }
                return token
            },
            backoff: deps.backoff,
            onAnswer: { request, answer in post(.answer(request, answer)) },
            onDropped: { request in post(.dropped(request)) },
            willFlush: { post(.flushing) },
            log: { log }
        )
        let running = Running(
            appKey: appKey, baseURL: baseURL, options: options, installation: installation,
            queue: queue, apnsEnvironment: deps.apnsEnvironment()
        )
        phase = .running(running)
        startedInstallation.set(installation, ifUnset: true)
        _ = loadInputs()
        await recoverLostLogoutAnswer(queue)
        writeSharedConfig(running)
        deps.foreground.start { post(.foreground) }
        deps.foreground.startActive { post(.permissionMaybeChanged) }
        #if canImport(UIKit)
        await queue.flushOnForeground()
        #endif
        await queue.flushPending()
        await sendSavedEvents(running)
        await registerIfNeeded(periodic: true)
    }

    /// Queues `opened` for a tap.
    private func opened(_ deliveryId: UUID) async {
        guard let r = started("handleNotificationResponse") else { return }
        let id: UUID
        do { id = try r.installation.id() } catch {
            log.error("the installation id is unavailable (\(error.localizedDescription)); the tap is not reported")
            return
        }
        await r.queue.enqueue(.event(PushEvent(installationId: id, type: .opened, deliveryId: deliveryId, at: deps.clock())))
    }

    /// Moves what the notification service extension could not send from
    /// the App Group into the queue.
    private func sendSavedEvents(_ r: Running) async {
        guard let store = deps.pendingEvents(r.options.appGroup) else { return }
        let saved = store.load()
        guard !saved.isEmpty else { return }
        for event in saved {
            await r.queue.enqueue(.event(event))
        }
        store.remove(saved)
    }

    private func setCustomer(_ customerId: String) async {
        guard running("setCustomer") != nil else { return }
        let trimmed = customerId.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty else {
            log.warning("Apptor.setCustomer: the customer id is empty; ignored (use Apptor.logout to unlink)")
            return
        }
        guard trimmed.utf16.count <= RequestQueue.Limits.customerId else {
            log.error("Apptor.setCustomer: the customer id is longer than \(RequestQueue.Limits.customerId) characters; ignored")
            return
        }
        inputs.customerId = trimmed
        deps.inputs.save(inputs)
        await registerIfNeeded(periodic: false)
    }

    /// A logout is never lost: it is recorded first (in an unprotected file)
    /// and sent as soon as the installation id is readable. The customer is
    /// cleared locally at once, or as soon as the saved state is readable.
    private func logout() async {
        guard started("logout") != nil else { return }
        if loadInputs(), inputs.customerId == nil, !(pendingLogout()?.blocksRegisters ?? false) {
            log.info("Apptor.logout: no customer is set; nothing to do")
            return
        }
        var pending = pendingLogout() ?? PendingLogout()
        pending.sendLogout = true
        if loadInputs() {
            inputs.customerId = nil
            deps.inputs.save(inputs)
        } else {
            pending.clearCustomer = true
        }
        storePendingLogout(pending)
        // Queues the owed logout. The device stays registered, now without a
        // customer: once the logout is confirmed it is registered again.
        await registerIfNeeded(periodic: false)
    }

    /// Queues the owed logout with the next seq and records it as in flight.
    /// It stays owed until it is queued, so a locked keychain or a crash
    /// before that leaves it for the next call or launch.
    private func sendPendingLogout(_ r: Running) async {
        guard var pending = pendingLogout(), pending.sendLogout else { return }
        let request: LogoutRequest
        do {
            request = LogoutRequest(installationId: try r.installation.id(), seq: try r.installation.nextSeq())
        } catch {
            log.warning("Apptor.logout: the installation id is unavailable (\(error.localizedDescription)); the logout is kept and sent later")
            return
        }
        guard await r.queue.enqueue(.logout(request)) else {
            log.warning("Apptor.logout: the logout could not be queued; it is kept and sent later")
            return
        }
        pending.sendLogout = false
        pending.logoutInFlight = request.seq
        storePendingLogout(pending)
    }

    /// A logout recorded as in flight that is no longer queued went out, but
    /// its answer was never handled (the process died first). Its outcome is
    /// unknown, so it is owed again; a second logout does no harm.
    private func recoverLostLogoutAnswer(_ queue: RequestQueue) async {
        guard var pending = pendingLogout(), let seq = pending.logoutInFlight else { return }
        let stillQueued = await queue.pending.contains {
            if case let .logout(l) = $0 { return l.seq == seq } else { return false }
        }
        guard !stillQueued else { return }
        pending.logoutInFlight = nil
        pending.sendLogout = true
        storePendingLogout(pending)
    }

    /// The logout `sent` is settled: applied, resent once already, answered
    /// without a seq, or refused for good. Registers the current state again,
    /// changed or not.
    private func logoutConfirmed(_ sent: LogoutRequest, _ r: Running) async {
        guard var pending = pendingLogout(), pending.logoutInFlight == sent.seq else {
            return // not the logout in flight: a newer logout decides
        }
        pending.logoutInFlight = nil
        storePendingLogout(pending)
        await registerIfNeeded(periodic: false, force: true)
    }

    private func pendingLogout() -> PendingLogout? {
        if !pendingLogoutLoaded {
            pendingLogoutCache = deps.pendingLogout.load()
            pendingLogoutLoaded = true
        }
        return pendingLogoutCache
    }

    /// Updates the cache, then writes the file best-effort (cleared when empty).
    private func storePendingLogout(_ pending: PendingLogout) {
        pendingLogoutLoaded = true
        pendingLogoutCache = pending.isEmpty ? nil : pending
        pending.isEmpty ? deps.pendingLogout.clear() : deps.pendingLogout.save(pending)
    }

    /// A logout is owed or not yet confirmed: registers wait for it.
    private var logoutUnconfirmed: Bool { pendingLogout()?.blocksRegisters ?? false }

    private func setPushConsent(_ enabled: Bool) async {
        guard running("setPushConsent") != nil else { return }
        inputs.pushConsent = enabled
        deps.inputs.save(inputs)
        await registerIfNeeded(periodic: false)
    }

    private func setDeviceToken(_ token: Data) async {
        guard running("setDeviceToken") != nil else { return }
        guard !token.isEmpty else {
            log.warning("Apptor.setDeviceToken: the token is empty; ignored")
            return
        }
        inputs.token = token.map { String(format: "%02x", $0) }.joined()
        deps.inputs.save(inputs)
        await registerIfNeeded(periodic: false)
    }

    /// Registers when iOS's notification permission differs from what was
    /// last sent. Never the 24 h resend, and nothing before a first register.
    private func permissionMaybeChanged() async {
        guard case .running = phase, loadInputs(), let last = inputs.lastSent else { return }
        let allowed = await deps.notificationSettings.pushAllowed()
        guard allowed != last.osPushAllowed else { return }
        log.info("the notification permission changed; registering it")
        await registerIfNeeded(periodic: false)
    }

    // MARK: - Registering

    /// The running state, whether or not the saved state is readable.
    private func started(_ call: String) -> Running? {
        switch phase {
        case let .running(r): return r
        case .disabled: return nil
        case .notStarted:
            log.warning("Apptor.\(call) called before Apptor.initialize; ignored")
            return nil
        }
    }

    /// The running state, when `call` may change the inputs now.
    private func running(_ call: String) -> Running? {
        switch phase {
        case let .running(r):
            guard loadInputs() else {
                log.warning("Apptor.\(call): the saved push state cannot be read yet (device locked since restart); ignored")
                return nil
            }
            return r
        case .disabled: return nil // the reason was logged once by initialize
        case .notStarted:
            log.warning("Apptor.\(call) called before Apptor.initialize; ignored")
            return nil
        }
    }

    private func loadInputs() -> Bool {
        guard !inputsLoaded else { return true }
        do {
            inputs = try deps.inputs.load()
            inputsLoaded = true
            // A logout made while the state could not be read.
            if var pending = pendingLogout(), pending.clearCustomer {
                inputs.customerId = nil
                deps.inputs.save(inputs)
                pending.clearCustomer = false
                storePendingLogout(pending)
            }
        } catch {
            log.debug("saved push state not readable yet: \(error.localizedDescription)")
        }
        return inputsLoaded
    }

    private func currentState(_ r: Running) async -> RegistrationState {
        let osPushAllowed = await deps.notificationSettings.pushAllowed()
        let device = deps.deviceInfo()
        return RegistrationState(
            token: inputs.token,
            tokenType: Self.tokenType,
            apnsEnvironment: r.apnsEnvironment,
            customerId: inputs.customerId,
            pushConsent: inputs.pushConsent,
            osPushAllowed: osPushAllowed,
            appVersion: device.appVersion,
            sdkVersion: Self.sdkVersion,
            osVersion: device.osVersion,
            locale: device.locale,
            timezone: device.timezone
        )
    }

    /// Registers when the state changed, or (`periodic`) when the last
    /// register is 24 h old, or (`force`, after a logout) always. Never while
    /// a logout is owed or unconfirmed: its confirmation registers.
    private func registerIfNeeded(periodic: Bool, force: Bool = false) async {
        guard case let .running(r) = phase else { return }
        await sendPendingLogout(r)
        guard loadInputs() else { return }
        guard !logoutUnconfirmed else {
            log.debug("a logout is not confirmed yet; the register follows it")
            return
        }
        let state = await currentState(r)
        guard state.token != nil else {
            log.debug("no device token yet; the register waits for Apptor.setDeviceToken")
            return
        }
        let id: UUID
        do { id = try r.installation.id() } catch {
            log.error("the installation id is unavailable (\(error.localizedDescription)); the register is postponed")
            return
        }
        let changed = inputs.lastSentInstallationId != id
            || inputs.lastSentTarget != registrationTarget(appKey: r.appKey, baseURL: r.baseURL)
            || state.differsFrom(inputs.lastSent)
        let due: Bool = {
            guard periodic else { return false }
            guard let last = inputs.lastSentAt else { return true }
            let elapsed = deps.clock().timeIntervalSince(last)
            // A clock moved back counts as due rather than never.
            return elapsed >= Self.resendInterval || elapsed < 0
        }()
        guard changed || due || force else { return }
        await enqueueRegister(r, id: id, state: state, isResync: false) { try r.installation.nextSeq() }
    }

    private func enqueueRegister(
        _ r: Running, id: UUID, state: RegistrationState, isResync: Bool, seq nextSeq: () throws -> Int64?
    ) async {
        let seq: Int64
        do {
            guard let next = try nextSeq() else { return } // a newer write decides
            seq = next
        } catch {
            log.error("the installation seq is unavailable (\(error.localizedDescription)); the register is postponed")
            return
        }
        let request = RegisterRequest(installationId: id, seq: seq, state: state, isResync: isResync ? true : nil)
        guard await r.queue.enqueue(.register(request)) else { return }
        inputs.lastSent = state
        inputs.lastSentAt = deps.clock()
        inputs.lastSentInstallationId = id
        inputs.lastSentTarget = registrationTarget(appKey: r.appKey, baseURL: r.baseURL)
        deps.inputs.save(inputs)
        writeSharedConfig(r)
    }

    // MARK: - Answers

    private func handle(_ answer: DeviceAnswer?, to request: QueuedRequest) async {
        guard case let .running(r) = phase, loadInputs() else { return }
        switch request {
        case let .register(sent):
            guard let answer else { return }
            if answer.identity == "anonymous", Self.customer(sent.state.customerId) != nil {
                log.warning("a customer is set but the backend answered identity \"anonymous\": the auth handler returned no identity token, the token expired, or it was signed with a key this app does not know")
            }
            guard shouldResync(answer.seq, sent: sent.seq, isResync: sent.isResync, installation: sent.installationId, r) else { return }
            guard !logoutUnconfirmed else { return } // the logout goes first; its confirmation registers
            log.info("register not applied (stored seq \(answer.seq), sent \(sent.seq)); sending again with seq \(answer.seq + 1)")
            let state = await currentState(r)
            guard state.token != nil else { return }
            await enqueueRegister(r, id: sent.installationId, state: state, isResync: true) {
                try r.installation.resyncSeq(answered: answer.seq, ifNewestIs: sent.seq)
            }
        case let .logout(sent):
            await handleLogoutAnswer(answer, to: sent, r)
        case .event:
            return
        }
    }

    /// The answer to a logout. Only the logout in flight counts. A mismatch
    /// is resent once as a logout, with the guarded resync seq: no register
    /// was queued behind it, so it is still the newest write. Anything else
    /// confirms it.
    private func handleLogoutAnswer(_ answer: DeviceAnswer?, to sent: LogoutRequest, _ r: Running) async {
        guard var pending = pendingLogout(), pending.logoutInFlight == sent.seq else {
            return // not the logout in flight: a newer logout decides
        }
        if let answer, shouldResync(answer.seq, sent: sent.seq, isResync: sent.isResync, installation: sent.installationId, r) {
            do {
                if let seq = try r.installation.resyncSeq(answered: answer.seq, ifNewestIs: sent.seq),
                   await r.queue.enqueue(.logout(LogoutRequest(installationId: sent.installationId, seq: seq, isResync: true))) {
                    log.info("logout not applied (stored seq \(answer.seq), sent \(sent.seq)); sending again with seq \(seq)")
                    pending.logoutInFlight = seq
                    storePendingLogout(pending)
                    return
                }
            } catch {
                log.error("the installation seq is unavailable (\(error.localizedDescription)); the logout was not sent again")
            }
        }
        await logoutConfirmed(sent, r)
    }

    /// Any mismatch: above the sent seq the write was stale; below it the
    /// backend refused an unverified seq beyond its window and answered its
    /// lower stored seq. An equal answer is the applied write. Once per
    /// original request, only for this installation, never past the maximum.
    /// Whether the answered write is still the newest one is decided when the
    /// seq is claimed (`Installation.resyncSeq(answered:ifNewestIs:)`): a late
    /// answer to an older write is ignored, the newer write's answer decides.
    private func shouldResync(_ stored: Int64, sent: Int64, isResync: Bool?, installation: UUID, _ r: Running) -> Bool {
        guard stored != sent, stored >= 0, isResync != true else { return false }
        guard (try? r.installation.id()) == installation else { return false }
        guard stored < Self.maxSeq else {
            log.error("the backend's seq for this device is at its maximum; the write was not sent again")
            return false
        }
        return true
    }

    // MARK: - Helpers

    /// The handler's token, or nil when it gives none within `timeout`. The
    /// handler runs unstructured, so one that ignores cancellation and never
    /// returns cannot hold the register (or anything queued behind it).
    static func identityToken(
        _ handler: @escaping @Sendable (String) async -> String?, customer: String, timeout: TimeInterval
    ) async -> String? {
        await withTimeout(timeout) { await handler(customer) }
    }

    private static func customer(_ id: String?) -> String? {
        guard let trimmed = id?.trimmingCharacters(in: .whitespacesAndNewlines), !trimmed.isEmpty else { return nil }
        return trimmed
    }

    /// What the notification service extension needs, written once per launch
    /// when the installation id is readable.
    private func writeSharedConfig(_ r: Running) {
        guard !sharedConfigWritten, let shared = deps.sharedStore(r.options.appGroup) else { return }
        guard let id = try? r.installation.id() else { return }
        shared.write(appKey: r.appKey, baseURL: r.baseURL, installationId: id)
        sharedConfigWritten = true
    }
}
