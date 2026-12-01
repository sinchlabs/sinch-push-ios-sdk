import Foundation
import SinchPushSDKNotificationExtension

/// Hands out a decrypted-event stream to every reader (`SinchE2ee.events`). A slow reader keeps the newest 100.
final class E2eeEventBroadcaster: @unchecked Sendable {
    static let bufferSize = 100
    private let lock = NSLock()
    private var continuations: [UUID: AsyncStream<SinchE2eeEvent>.Continuation] = [:]

    func stream() -> AsyncStream<SinchE2eeEvent> {
        let id = UUID()
        return AsyncStream(bufferingPolicy: .bufferingNewest(Self.bufferSize)) { continuation in
            lock.withLock { continuations[id] = continuation }
            continuation.onTermination = { [weak self] _ in
                self?.lock.withLock { _ = self?.continuations.removeValue(forKey: id) }
            }
        }
    }

    func emit(_ event: SinchE2eeEvent) {
        let targets = lock.withLock { Array(continuations.values) }
        for continuation in targets { continuation.yield(event) }
    }
}

/// What the relay client does with a pooled message that may be sealed (CONTRACT 3.3).
enum E2eeRelayOpen: Sendable {
    /// Not sealed: the event goes on as it is.
    case plain
    /// An inline envelope opened: `copy` has the decrypted content and no `enc`/`fetch`/`kid`. `duplicate`: the `enc` was
    /// in the shared set, so only the local post is skipped (F8).
    case opened(copy: SocketMessageEvent, duplicate: Bool)
    /// The open failed: `copy` is the stripped fallback (the title and body the relay frame already carries).
    case failed(copy: SocketMessageEvent, code: E2eeFailureCode)
    /// A hint: `copy` is the stripped fallback, posted at once; the fetch of `token` follows (R3-2).
    case hint(copy: SocketMessageEvent, token: String)
}

/// The result of the fetch of a relay hint, back on its way to the client.
enum E2eeRelayFetchResult: Sendable {
    case opened(copy: SocketMessageEvent, duplicate: Bool)
    case failed(code: E2eeFailureCode)
    /// The identity changed while the fetch ran (R2): nothing was written and the result is to be dropped.
    case cancelled
}

/// What an app-side hook does with an APNs `userInfo` (CONTRACT 3.3). The maps are `[AnyHashable: Any]`, the hook's own.
enum E2eeAppOpen {
    /// Not sealed (or sealed by an old server): nothing to do.
    case plain
    /// Opened inline: `userInfo` is the original merged with the normalised map (no `enc`/`fetch`/`kid`).
    case opened(userInfo: [AnyHashable: Any], duplicate: Bool, opened: E2eeOpened)
    /// Not opened: continue with the stripped visible map. The failure was noted already.
    case failed(userInfo: [AnyHashable: Any], code: E2eeFailureCode)
    /// A hint: continue with the stripped visible map, and fetch `token`.
    case hint(userInfo: [AnyHashable: Any], token: String)
}

/// The result of an app-side fetch.
enum E2eeHintResult: Sendable {
    /// `map` is the normalised key map; the hook merges it into its own `userInfo`.
    case opened(map: [String: String], duplicate: Bool, opened: E2eeOpened)
    case failed(E2eeFailureCode)
    /// The identity changed while the fetch ran (R3-1): the result is dropped, whatever the socket did meanwhile.
    case cancelled
}

/// Everything the app side of E2EE shares: the key store, the key manager, the `enc` set, the fetched-envelope file, the
/// failure reporting and the fetch of hints (CONTRACT section 2 and 3.3). The relay client and the push hooks call it;
/// each call is one decision (open, fetch, report) so that none of them carries crypto or storage knowledge.
final class E2eeRuntime: @unchecked Sendable {
    let container: ReportContainer
    let keyStore: SharedFileE2eeKeyStore
    let keyManager: E2eeKeyManager
    let encSet: EncSet
    let fetched: FetchedEnvelopeStore
    let nseFailures: PendingE2eeFailureStore
    let sharedSeen: SharedSeenStore
    let reportedFailures: E2eeReportedFailures
    /// The ids the app's APNs path marked first, kept across launches (R1 of H19: the sweep must not take them for a copy).
    let apnsMarks: AppApnsMarks
    let retry: E2eeFetchRetry
    let executor: any E2eeFetchExecuting
    let events = E2eeEventBroadcaster()

    private static let ownerDefaultsKey = "com.sinch.push.e2ee.owner"
    static let notificationOwnerKey = NotificationOwnerLease.stampKey
    private static let retirementPendingDefaultsKey = "com.sinch.push.e2ee.ownerRetirementPending"
    private static let notificationLeaseGroupDefaultsKey = "com.sinch.push.e2ee.notificationLeaseGroup"
    private static let notificationOwnerDefaultsKey = "com.sinch.push.e2ee.notificationOwner"
    private static let subscriberDefaultsKey = "com.sinch.push.e2ee.subscriber"
    private static let retiredSubscribersDefaultsKey = "com.sinch.push.e2ee.retiredSubscribers"
    private let defaults: UserDefaults
    private let requiresBoundOwner: Bool
    private var ownerEpoch: Int?
    private var boundOwner: String?
    private var ownerCutoff: Date?
    private var extensionLeasePublished = false
    private var extensionLeaseRevoked = false
    private var leaseRevocationPending = false
    private let resolveLeaseContainer: @Sendable (String) -> ReportContainer

    private var recordedExtensionGroup: String? {
        get {
            if let group = defaults.string(forKey: Self.notificationLeaseGroupDefaultsKey) {
                return group.isEmpty ? nil : group
            }
            // Builds that used the report mirror to remember the group left no lease-specific location.
            guard defaults.string(forKey: Self.notificationOwnerDefaultsKey) != nil else { return nil }
            return RememberedAppGroup(defaults: defaults).identifier ?? container.appGroup
        }
        set { defaults.set(newValue ?? "", forKey: Self.notificationLeaseGroupDefaultsKey) }
    }
    private var ownerSubscriber: String? {
        get { defaults.string(forKey: Self.subscriberDefaultsKey) }
        set { defaults.set(newValue, forKey: Self.subscriberDefaultsKey) }
    }
    private var retiredSubscribers: [String] {
        get { defaults.stringArray(forKey: Self.retiredSubscribersDefaultsKey) ?? [] }
        set { defaults.set(Array(newValue.suffix(16)), forKey: Self.retiredSubscribersDefaultsKey) }
    }

    private let retireNotifications: @Sendable (E2eeNotificationOwner) -> Void
    private let modeProvider: @Sendable () -> SinchE2eeMode
    private let identityEpochProvider: @Sendable () -> Int
    private let deliveredAccounted: @Sendable (_ messageId: String, _ subscriberId: String) -> Bool
    private let reportBaseURL: @Sendable () -> URL?
    private let makeFetcher: @Sendable (URL) -> any SealedMessageFetcher
    private let failureSink: @Sendable (_ messageId: String, _ subscriberId: String) -> Bool
    private let now: @Sendable () -> Date
    private let log: @Sendable (String) -> Void

    /// How long an extension failure waits for the DELIVERED of its message (R4); past it, it is reported anyway.
    static let failureHoldSeconds: TimeInterval = 10 * 60

    /// The handlers and the fetches in flight, behind one lock: the retry drain may run before the host wires a handler.
    private let handlerLock = NSLock()
    private var resendHandler: (@Sendable () -> Void)?
    private var lateContentHandler: (@Sendable (_ map: [String: String], _ duplicate: Bool, _ epoch: Int) -> Void)?
    private var deliveredSweepHandler: (@Sendable () -> Void)?
    /// Fetch token to the continuations waiting for the one fetch in flight (R8).
    private struct FetchID: Hashable {
        let epoch: Int
        let token: String
    }
    private var inFlight: [FetchID: [@Sendable (SealedFetchOutcome) -> Void]] = [:]
    /// A retry drain is running: a second one (initialize, push creation, foreground) would fetch the same entry twice (R3).
    private var draining = false
    /// Keeps identity-checked writes atomic with retirement.
    private let writeLock = NSLock()

    /// Asks for a Subscribe that bypasses the fingerprint (the hourly `no_key` / `unknown_kid` re-send).
    var onResendRequested: (@Sendable () -> Void)? {
        get { handlerLock.withLock { resendHandler } }
        set { handlerLock.withLock { resendHandler = newValue } }
    }

    /// A hint fetched later (the foreground retry) has content: the host routes it to OTP and in-app. A retry entry is only
    /// removed once this handler took its content (R3), so a drain that runs before it is set loses nothing.
    var onLateContent: (@Sendable (_ map: [String: String], _ duplicate: Bool, _ epoch: Int) -> Void)? {
        get { handlerLock.withLock { lateContentHandler } }
        set { handlerLock.withLock { lateContentHandler = newValue } }
    }

    /// The sweep of the delivered notifications (H19): the push object wires it, the SDK asks for it at launch and on every
    /// foreground. Nothing happens while no handler is wired (the push object does one itself when it is created).
    var onDeliveredSweep: (@Sendable () -> Void)? {
        get { handlerLock.withLock { deliveredSweepHandler } }
        set { handlerLock.withLock { deliveredSweepHandler = newValue } }
    }

    /// Asks for a sweep of the notification centre. A no-op outside ``SinchE2eeMode/appOnly``, decided by the sweeper.
    func sweepDeliveredNotifications() {
        onDeliveredSweep?()
    }

    /// How sealed pushes are opened now (H19).
    var mode: SinchE2eeMode { modeProvider() }

    /// - Parameters:
    ///   - canDecryptInBackground: K8 and K30.
    ///   - mode: How sealed pushes are opened. `nil` derives it: a capability is the extension mode, none is off. The
    ///     key store lives in the app's own container in `.appOnly` and in the App Group otherwise.
    ///   - pendingEvents: The persisted relay pending list: a key an entry of it is sealed to is kept (R3-7).
    ///   - identityEpoch: The identity change counter (R3-1: a late result checks this and nothing else).
    ///   - reportBaseURL: The push API of the session's region, for the app's fetch.
    ///   - failureSink: Queues event 700 for a message (after its DELIVERED).
    ///   - deliveredAccounted: Whether the DELIVERED of an extension-sourced failure is sent-marked or queued in the outbox
    ///     (R4). Until it is, the failure waits (at most ``failureHoldSeconds``).
    init(container: ReportContainer,
         canDecryptInBackground: @escaping @Sendable () -> Bool,
         mode: (@Sendable () -> SinchE2eeMode)? = nil,
         pendingEvents: @escaping @Sendable () -> [SocketMessageEvent],
         identityEpoch: @escaping @Sendable () -> Int,
         reportBaseURL: @escaping @Sendable () -> URL?,
         failureSink: @escaping @Sendable (_ messageId: String, _ subscriberId: String) -> Bool,
         deliveredAccounted: @escaping @Sendable (_ messageId: String, _ subscriberId: String) -> Bool = { _, _ in true },
         keyStore: SharedFileE2eeKeyStore? = nil,
         privateContainer: ReportContainer? = nil,
         retryKeys: any E2eeSecretKeyProviding = KeychainE2eeSecretKeyProvider(),
         executor: any E2eeFetchExecuting = E2eeFetchExecutor(),
         makeFetcher: @escaping @Sendable (URL) -> any SealedMessageFetcher = { PushAPISealedMessageFetcher(baseURL: $0) },
         defaults: UserDefaults = .standard,
         requiresBoundOwner: Bool = false,
         resolveLeaseContainer: (@Sendable (String) -> ReportContainer)? = nil,
         retireNotifications: @escaping @Sendable (E2eeNotificationOwner) -> Void = { _ in },
         now: @escaping @Sendable () -> Date = { Date() },
         log: @escaping @Sendable (String) -> Void = { Logger.verbose($0) }) {
        self.container = container
        self.defaults = defaults
        self.requiresBoundOwner = requiresBoundOwner
        self.resolveLeaseContainer = resolveLeaseContainer ?? { container.resolved(appGroup: $0) }
        self.retireNotifications = retireNotifications
        let modeProvider: @Sendable () -> SinchE2eeMode = mode ?? { canDecryptInBackground() ? .notificationExtension : .off }
        self.modeProvider = modeProvider
        // The key lives in the app's own container in the mode without an extension, in the App Group otherwise (H19).
        let store = keyStore ?? SharedFileE2eeKeyStore(
            container: container, privateContainer: privateContainer,
            location: { modeProvider() == .appOnly || !container.isShared ? .appPrivate : .appGroup },
            readsAlternate: true)
        self.keyStore = store
        let fetchedStore = FetchedEnvelopeStore(container: container)
        self.fetched = fetchedStore
        self.encSet = EncSet(container: container)
        self.nseFailures = PendingE2eeFailureStore(container: container, now: now)
        self.sharedSeen = SharedSeenStore(container: container)
        self.reportedFailures = E2eeReportedFailures(defaults: defaults)
        self.apnsMarks = AppApnsMarks(defaults: defaults)
        self.retry = E2eeFetchRetry(container: container, keys: retryKeys, now: now)
        self.executor = executor
        self.identityEpochProvider = identityEpoch
        self.reportBaseURL = reportBaseURL
        self.makeFetcher = makeFetcher
        self.failureSink = failureSink
        self.deliveredAccounted = deliveredAccounted
        self.now = now
        self.log = log
        self.keyManager = E2eeKeyManager(
            store: store, markers: E2eeMarkerStore(container: container), now: now,
            canDecryptInBackground: canDecryptInBackground,
            isKidInUse: { kid in
                // The kid index is read once per question, never an envelope (R7).
                Self.sealedKids(of: pendingEvents(), fetchedKids: fetchedStore.kids()).contains(kid)
            })
    }

    var identityEpoch: Int { identityEpochProvider() }

    var hasBoundOwner: Bool { writeLock.withLock { isOwnerActive } }
    private var isOwnerActive: Bool {
        !requiresBoundOwner || (ownerEpoch == identityEpoch && !leaseRevocationPending
                               && !defaults.bool(forKey: Self.retirementPendingDefaultsKey))
    }
    var canOpen: Bool {
        writeLock.withLock {
            isOwnerActive && mode != .off && (!requiresBoundOwner || mode != .notificationExtension || extensionLeasePublished)
        }
    }

    /// The persisted digest lets a cold launch detect a different owner before reusing local keys or reports.
    func ownsState(for owner: String) -> Bool {
        writeLock.withLock { defaults.string(forKey: Self.ownerDefaultsKey) == owner }
    }

    var hasStoredOwner: Bool {
        writeLock.withLock { defaults.string(forKey: Self.ownerDefaultsKey) != nil }
    }

    func acceptsRestoredOwner(_ owner: String) -> Bool {
        writeLock.withLock {
            guard !defaults.bool(forKey: Self.retirementPendingDefaultsKey) else { return false }
            return defaults.string(forKey: Self.ownerDefaultsKey).map { $0 == owner } ?? true
        }
    }

    var subscriberID: String? { writeLock.withLock { ownerSubscriber } }

    var notificationOwnerStamp: String? {
        writeLock.withLock {
            guard isOwnerActive else { return nil }
            return defaults.string(forKey: Self.notificationOwnerDefaultsKey)
        }
    }

    func ownsNotificationStamp(_ stamp: String) -> Bool {
        writeLock.withLock {
            !defaults.bool(forKey: Self.retirementPendingDefaultsKey)
                && defaults.string(forKey: Self.notificationOwnerDefaultsKey) == stamp
        }
    }

    /// Reconciles the durable lease location even on a launch with no bound identity or App Group.
    func configureNotificationContainer(appGroup: String?, setMode: () -> Void = {}) {
        writeLock.withLock {
            setMode()
            if container.appGroup != appGroup {
                // Capture the legacy location before switching the container or updating the report mirror.
                let priorGroup = recordedExtensionGroup
                recordedExtensionGroup = priorGroup
                extensionLeasePublished = false
                container.appGroup = appGroup
            }
            updateExtensionLease()
        }
    }

    private func revokeExtensionLease() -> Bool {
        extensionLeasePublished = false
        guard let group = recordedExtensionGroup else {
            leaseRevocationPending = false
            return true
        }
        // Keep the identifier even when the old entitlement or protected files are temporarily unavailable.
        recordedExtensionGroup = group
        leaseRevocationPending = true
        let target = resolveLeaseContainer(group)
        guard extensionLeaseRevoked || NotificationOwnerLease(container: target).publish(nil) else { return false }
        extensionLeaseRevoked = true
        if group != container.appGroup {
            // A group that is selected again later must never expose an earlier owner's keys under a new lease.
            let oldKeys = SharedFileE2eeKeyStore(container: target)
            oldKeys.delete()
            guard case .absent = oldKeys.read(),
                  PendingE2eeFailureStore(container: target).removeAll() else { return false }
            recordedExtensionGroup = nil
            extensionLeaseRevoked = false
        }
        leaseRevocationPending = false
        return true
    }

    @discardableResult
    private func updateExtensionLease() -> Bool {
        guard requiresBoundOwner else { return true }
        let desiredGroup = mode == .notificationExtension ? container.appGroup : nil
        if leaseRevocationPending || recordedExtensionGroup != desiredGroup {
            guard revokeExtensionLease() else { return false }
        }
        guard let desiredGroup, isOwnerActive else { return true }
        guard !extensionLeasePublished, let stamp = defaults.string(forKey: Self.notificationOwnerDefaultsKey) else {
            return extensionLeasePublished
        }
        // Record the target before publishing so the app can always revoke it after a cold launch.
        recordedExtensionGroup = desiredGroup
        extensionLeaseRevoked = false
        extensionLeasePublished = NotificationOwnerLease(container: resolveLeaseContainer(desiredGroup)).publish(stamp)
        return extensionLeasePublished
    }

    /// Local requests carry the owner generation. Remote extension copies also require the bound subscriber when known.
    func acceptsNotification(subscriber: String?, stamp: String?, isDecrypted: Bool, isRemote: Bool) -> Bool {
        writeLock.withLock {
            guard isOwnerActive, isCurrentSubscriber(subscriber),
                  !requiresBoundOwner || mode != .notificationExtension || extensionLeasePublished else { return false }
            if let stamp { return stamp == defaults.string(forKey: Self.notificationOwnerDefaultsKey) }
            return !isDecrypted || !requiresBoundOwner || (isRemote && subscriber != nil && subscriber == ownerSubscriber)
        }
    }

    func setSubscriberID(_ id: String) {
        writeLock.withLock {
            guard isOwnerActive, defaults.string(forKey: Self.ownerDefaultsKey) != nil else { return }
            ownerSubscriber = id
            retiredSubscribers.removeAll { $0 == id }
        }
    }

    func acceptsSubscriber(_ id: String?) -> Bool {
        writeLock.withLock { isCurrentSubscriber(id) }
    }

    func acceptsPendingDelivery(_ delivery: PendingDelivery) -> Bool {
        writeLock.withLock {
            (ownerCutoff.map { delivery.failedAt >= $0 } ?? true) && isCurrentSubscriber(delivery.subscriberId)
        }
    }

    private func isCurrentSubscriber(_ id: String?) -> Bool {
        guard let id else { return true }
        return !retiredSubscribers.contains(id) && (ownerSubscriber.map { id == $0 } ?? true)
    }

    private func retireSubscriber() {
        defaults.removeObject(forKey: Self.notificationOwnerDefaultsKey)
        if let ownerSubscriber {
            var retired = retiredSubscribers.filter { $0 != ownerSubscriber }
            retired.append(ownerSubscriber)
            retiredSubscribers = retired
            self.ownerSubscriber = nil
        }
    }

    /// Suspends opens during authorization. A switch clears old state before the next owner can become active.
    @discardableResult
    func bindOwner(_ owner: String, activate: Bool) -> Bool {
        writeLock.withLock {
            ownerEpoch = nil
            let previous = defaults.string(forKey: Self.ownerDefaultsKey)
            if (previous != nil && previous != owner) || defaults.bool(forKey: Self.retirementPendingDefaultsKey) {
                guard retireStoredOwner() else { return false }
            }
            if previous != nil || mode != .off { defaults.set(owner, forKey: Self.ownerDefaultsKey) }
            if mode != .off { ensureNotificationStamp() }
            boundOwner = owner
            ownerEpoch = activate ? identityEpoch : nil
            return true
        }
    }

    private func ensureNotificationStamp() {
        if defaults.string(forKey: Self.notificationOwnerDefaultsKey) == nil {
            defaults.set(UUID().uuidString, forKey: Self.notificationOwnerDefaultsKey)
        }
    }

    func moveKeysToPreferredStorage() {
        writeLock.withLock {
            guard !defaults.bool(forKey: Self.retirementPendingDefaultsKey) else { return }
            if mode != .off, let boundOwner, ownerEpoch == identityEpoch {
                defaults.set(boundOwner, forKey: Self.ownerDefaultsKey)
                ensureNotificationStamp()
            }
            guard updateExtensionLease(), isOwnerActive, mode != .off else { return }
            keyStore.moveToPreferred()
        }
    }

    func retireOwner() {
        writeLock.withLock {
            ownerEpoch = nil
            boundOwner = nil
            guard defaults.string(forKey: Self.ownerDefaultsKey) != nil || recordedExtensionGroup != nil else { return }
            if retireStoredOwner() { defaults.removeObject(forKey: Self.ownerDefaultsKey) }
        }
    }

    private func retireStoredOwner() -> Bool {
        defaults.set(true, forKey: Self.retirementPendingDefaultsKey)
        guard revokeExtensionLease() else { return false }
        let owner = E2eeNotificationOwner(subscriber: ownerSubscriber,
                                          stamp: defaults.string(forKey: Self.notificationOwnerDefaultsKey))
        retireNotifications(owner)
        ownerCutoff = now()
        guard clearStores() else { return false }
        retireSubscriber()
        recordedExtensionGroup = nil
        extensionLeaseRevoked = false
        defaults.removeObject(forKey: Self.retirementPendingDefaultsKey)
        return true
    }

    func retryOwnerRetirement() {
        writeLock.withLock {
            guard defaults.bool(forKey: Self.retirementPendingDefaultsKey), retireStoredOwner() else { return }
            defaults.removeObject(forKey: Self.ownerDefaultsKey)
        }
    }

    // MARK: Keys and opening

    /// Uses the shared key store and records successful opens by default. Pending message reads leave dedupe unchanged.
    func decryptor(fetcher: (any SealedMessageFetcher)? = nil, writesEncSet: Bool = true) -> E2eeDecryptor {
        E2eeDecryptor(keys: keyStore, fetcher: fetcher, encSet: writesEncSet ? encSet : nil, now: now, log: log)
    }

    // MARK: App hooks

    /// Steps 2 and 3 of the app-side hooks (3.3): an inline `enc` is opened here, synchronously; a hint is only
    /// recognised (the hook starts the fetch). Persists the source of a failure for the caller to stage after DELIVERED.
    func prepare(_ userInfo: [AnyHashable: Any]) -> E2eeAppOpen {
        let epoch = identityEpoch
        let payload = Self.stringPayload(userInfo)
        let subscriber = payload[PushMessageIdentity.subscriberIdKey]
        guard canOpen, acceptsSubscriber(subscriber), E2eeDecryptor.isSealed(payload) else { return .plain }
        if payload[E2eeDecryptor.encKey] == nil, let token = payload[E2eeDecryptor.fetchKey] {
            return .hint(userInfo: Self.stripped(userInfo), token: token)
        }
        var result: Result<E2eeOpened, E2eeFailure>?
        guard writeIfCurrent(epoch, subscriber: subscriber, {
            result = decryptor().openDetailed(source: .apns, payload: payload)
        }),
              let result else { return .plain }
        switch result {
        case .success(let opened):
            guard writeIfCurrent(epoch, subscriber: subscriber, {
                note(.app, payload: payload, outcome: .opened)
            }) else { return .plain }
            let map = E2eeDecryptor.normalise(payload: payload, opened: opened)
            return .opened(userInfo: Self.merged(userInfo, with: map), duplicate: opened.duplicate, opened: opened)
        case .failure(let failure):
            writeIfCurrent(epoch, subscriber: subscriber) {
                if persistAppFailure(failure, payload: payload) {
                    markTerminalIfDefinitive(failure, payload: payload)
                }
                noteFailure(failure, payload: payload, path: .app)
            }
            return .failed(userInfo: Self.stripped(userInfo), code: failure.code)
        }
    }

    /// Fetches the hint `payload` carries, off the caller's thread and never on the relay's scheduler (B1), and opens it.
    /// A result for another identity than the one that started it is `.cancelled` (R3-1); the socket epoch is never read.
    ///
    /// - Parameter tapped: The user opened the notification this hint belongs to. A failed fetch is queued for the retry as
    ///   one the user wants in the app (H19), the only kind the foreground retry routes to the in-app UI in the mode without
    ///   an extension.
    func fetchHint(payload: [String: String], tapped: Bool = false) async -> E2eeHintResult {
        let epoch = identityEpoch
        let subscriber = payload[PushMessageIdentity.subscriberIdKey]
        guard canOpen, acceptsSubscriber(subscriber) else { return .cancelled }
        return await withCheckedContinuation { continuation in
            fetchAndOpen(payload: payload, source: .apns, epoch: epoch) { [self] outcome in
                guard identityEpoch == epoch else {
                    continuation.resume(returning: .cancelled)
                    return
                }
                switch outcome.result {
                case .success(let opened):
                    guard writeIfCurrent(epoch, subscriber: subscriber, {
                        note(.fetch, payload: payload, outcome: .opened)
                    }) else {
                        continuation.resume(returning: .cancelled)
                        return
                    }
                    let map = E2eeDecryptor.normalise(payload: payload, opened: opened)
                    continuation.resume(returning: .opened(map: map, duplicate: opened.duplicate, opened: opened))
                case .failure(let failure):
                    guard writeIfCurrent(epoch, subscriber: subscriber, {
                        addToRetry(code: failure.code, payload: payload, source: "apns", ended: outcome.ended, tapped: tapped)
                        if persistAppFailure(failure, payload: payload) {
                            markTerminalIfDefinitive(failure, payload: payload, ended: outcome.ended)
                        }
                        drainCurrentFailures()
                        noteFailure(failure, payload: payload, path: .fetch)
                    }) else {
                        continuation.resume(returning: .cancelled)
                        return
                    }
                    continuation.resume(returning: .failed(failure.code))
                }
            }
        }
    }

    // MARK: Relay

    func openRelay(_ event: SocketMessageEvent) -> E2eeRelayOpen {
        guard E2eeDecryptor.isSealed(event.metadata) else { return .plain }
        guard canOpen else { return .failed(copy: Self.copy(of: event, opened: nil), code: .noKey) }
        let epoch = identityEpoch
        if event.metadata[E2eeDecryptor.encKey] == nil, let token = event.metadata[E2eeDecryptor.fetchKey] {
            return .hint(copy: Self.copy(of: event, opened: nil), token: token)
        }
        var result: Result<E2eeOpened, E2eeFailure>?
        guard writeIfCurrent(epoch, { result = decryptor().openDetailed(source: .relay, payload: event.metadata) }),
              let result else { return .failed(copy: Self.copy(of: event, opened: nil), code: .noKey) }
        switch result {
        case .success(let opened):
            note(.relay, payload: event.metadata, outcome: .opened, messageId: event.id)
            return .opened(copy: Self.copy(of: event, opened: opened), duplicate: opened.duplicate)
        case .failure(let failure):
            // The relay path reports through the socket (`FAILED e2ee:<code>`), not as event 700.
            writeIfCurrent(epoch) {
                noteFailure(failure, payload: event.metadata, path: .relay, messageId: event.id)
                markTerminalIfDefinitive(failure, payload: event.metadata, messageId: event.id)
            }
            return .failed(copy: Self.copy(of: event, opened: nil), code: failure.code)
        }
    }

    /// Fetches the hint of `event` on the fetch executor and calls `completion` from there, so the caller hops back through
    /// its own scheduler. A success writes the envelope to the fetched-envelope file (R3-8) and the `enc` set.
    ///
    /// The identity epoch is captured now and checked before anything is written: a fetch that ran across a logout or a user
    /// switch writes nothing and answers `.cancelled` (R2).
    func fetchRelayHint(_ event: SocketMessageEvent, completion: @escaping @Sendable (E2eeRelayFetchResult) -> Void) {
        let epoch = identityEpoch
        guard canOpen else { completion(.cancelled); return }
        fetchAndOpen(payload: event.metadata, source: .relay, epoch: epoch) { [self] outcome in
            guard identityEpoch == epoch else {
                completion(.cancelled)
                return
            }
            switch outcome.result {
            case .success(let opened):
                guard writeIfCurrent(epoch, {
                    if let envelope = outcome.envelope { fetched.put(messageId: event.id, envelope: envelope) }
                }) else {
                    completion(.cancelled)
                    return
                }
                note(.fetch, payload: event.metadata, outcome: .opened, messageId: event.id)
                completion(.opened(copy: Self.copy(of: event, opened: opened), duplicate: opened.duplicate))
            case .failure(let failure):
                guard writeIfCurrent(epoch, {
                    addToRetry(code: failure.code, payload: event.metadata, source: "relay", messageId: event.id,
                               ended: outcome.ended)
                    markTerminalIfDefinitive(failure, payload: event.metadata, messageId: event.id, ended: outcome.ended)
                    noteFailure(failure, payload: event.metadata, path: .fetch, messageId: event.id)
                }) else {
                    completion(.cancelled)
                    return
                }
                completion(.failed(code: failure.code))
            }
        }
    }

    /// What the pending list stores for `event`: a hint's fetch token leaves the entry for an App Group file (R10), so no
    /// bearer credential sits in `UserDefaults`. Anything else is stored as it is.
    func forStorage(_ event: SocketMessageEvent) -> SocketMessageEvent {
        guard event.metadata[E2eeDecryptor.encKey] == nil, let token = event.metadata[E2eeDecryptor.fetchKey] else {
            return event
        }
        writeIfCurrent(identityEpoch) { fetched.putToken(messageId: event.id, token: token) }
        var stored = event
        stored.metadata.removeValue(forKey: E2eeDecryptor.fetchKey)
        return stored
    }

    /// The pending list read (3.3): an opened, stripped copy, opened with `reopen` (no staleness check, no report, no `enc`
    /// write). A failure, an unfetched hint, returns the stripped fallback copy.
    func reading(_ event: SocketMessageEvent) -> SocketMessageEvent {
        reading([event])[0]
    }

    /// The same for a list. The kid index tells which entries have a fetched envelope, and the envelope file is decoded
    /// once for all of them, not once per entry (R7).
    ///
    /// A stored hint has its `fetch` token stripped (R10), so `isSealed` alone no longer recognises it. It is sealed all the
    /// same when it still carries a `kid`, has an entry in the kid index or waits in the token file: such an entry is
    /// returned as its stripped fallback copy, never as it is, so `sinch.push.kid` never reaches the host (S8).
    func reading(_ events: [SocketMessageEvent]) -> [SocketMessageEvent] {
        guard canOpen else { return events.map { Self.copy(of: $0, opened: nil) } }
        let epoch = identityEpoch
        let kids = fetched.kids()
        let waiting = Set(fetched.tokens().keys)
        let hinted = Set(events.filter { $0.metadata[E2eeDecryptor.encKey] == nil && kids[$0.id] != nil }.map(\.id))
        let envelopes = fetched.envelopes(for: hinted)
        return events.map { event in
            let sealed = E2eeDecryptor.isSealed(event.metadata) || event.metadata[E2eeDecryptor.kidKey] != nil
                || kids[event.id] != nil || waiting.contains(event.id) || envelopes[event.id] != nil
            guard sealed else { return event }
            let result: Result<E2eeOpened, E2eeFailureCode>
            if event.metadata[E2eeDecryptor.encKey] != nil {
                result = decryptor(writesEncSet: false).open(source: .relay, payload: event.metadata, reopen: true)
            } else if let envelope = envelopes[event.id] {
                result = decryptor(writesEncSet: false).open(source: .relay, envelope: envelope, reopen: true)
            } else {
                result = .failure(.fetchFailed)
            }
            if identityEpoch == epoch, case .success(let opened) = result {
                return Self.copy(of: event, opened: opened)
            }
            return Self.copy(of: event, opened: nil)
        }
    }

    // MARK: Reports

    /// Drains pending app and extension failures. Each event 700 follows its DELIVERED and is staged once.
    /// Called at `initialize` and on foreground, after the extension's pending deliveries moved into the outbox.
    ///
    /// A failure whose DELIVERED is neither sent-marked nor queued (the extension's background upload may still be running)
    /// stays in the file and is looked at again on the next drain, for at most ``failureHoldSeconds`` (R4).
    ///
    /// In ``SinchE2eeMode/appOnly`` an extension that is still shipped in the app finds no key (the key is in the app's own
    /// container) and writes `no_key`. That is not a failure of the push: the app opens it itself (tap, wake, sweep) and
    /// reports its own failure if it cannot. Those entries are dropped here, not reported and without arming the re-send (R8).
    func drainExtensionFailures() {
        let epoch = identityEpoch
        guard hasBoundOwner else { return }
        writeIfCurrent(epoch) { drainCurrentFailures() }
    }

    private func drainCurrentFailures(messageID: String? = nil, subscriberID: String? = nil) {
        let time = now()
        let appOnly = mode == .appOnly
        let stamp = defaults.string(forKey: Self.notificationOwnerDefaultsKey)
        nseFailures.removeAcknowledged { failure in
            if let messageID, failure.messageId != messageID || failure.subscriberId != subscriberID { return false }
            guard (ownerCutoff.map { failure.failedAt >= $0 } ?? true),
                  isCurrentSubscriber(failure.subscriberId),
                  failure.ownerStamp == nil || failure.ownerStamp == stamp else { return true }
            let code = E2eeFailureCode(rawValue: failure.code)
            if appOnly, !failure.isAppFailure, code == .noKey { return true }
            guard failure.isAppFailure || deliveredAccounted(failure.messageId, failure.subscriberId)
                    || time.timeIntervalSince(failure.failedAt) >= Self.failureHoldSeconds,
                  failureSink(failure.messageId, failure.subscriberId) else { return false }

            if !failure.isAppFailure {
                events.emit(SinchE2eeEvent(path: .nse, outcome: .failed(code: failure.code), messageId: failure.messageId,
                                           sid: nil, date: time))
                if let code, keyManager.requestResend(after: code, transient: failure.transient) { onResendRequested?() }
            }
            return true
        }
    }

    /// Attempts the handoff after the caller has queued DELIVERED. A failed stage leaves its source on disk.
    func reportFailure(userInfo: [AnyHashable: Any]) {
        let payload = Self.stringPayload(userInfo)
        guard let message = payload[PushMessageIdentity.metadataKey], !message.isEmpty,
              let subscriber = payload[PushMessageIdentity.subscriberIdKey], !subscriber.isEmpty else { return }
        writeIfCurrent(identityEpoch, subscriber: subscriber) {
            drainCurrentFailures(messageID: message, subscriberID: subscriber)
        }
    }

    private func persistAppFailure(_ failure: E2eeFailure, payload: [String: String]) -> Bool {
        guard let message = payload[PushMessageIdentity.metadataKey], !message.isEmpty,
              let subscriber = payload[PushMessageIdentity.subscriberIdKey], !subscriber.isEmpty else { return false }
        let stamp = defaults.string(forKey: Self.notificationOwnerDefaultsKey)
        // If the source file is temporarily unavailable, still try the outbox directly.
        return nseFailures.append(messageId: message, subscriberId: subscriber, code: failure.code.rawValue,
                                  transient: failure.transient, isAppFailure: true, ownerStamp: stamp)
            || failureSink(message, subscriber)
    }

    // MARK: Retry

    /// Fetches the hints whose fetch failed, on foreground (3.3). Content that arrives goes to `onLateContent`: the app's UI
    /// only, a notification already delivered with the fallback text is not rewritten (K10).
    ///
    /// An entry leaves the set when its content was handed to a handler (R3) or when its fetch ended for good (`NOT_FOUND`,
    /// an oversized answer: R11, the one `fetch_failed` was reported already). With no handler wired yet nothing is fetched
    /// and nothing is removed.
    ///
    /// Two kinds of entry are retried (R10): the retry set (a fetch that failed) and the hints stored with a token in the
    /// App Group file that never got an envelope (the app was closed before the fetch ended). The second kind is the one a
    /// relaunch finds. Only one drain runs at a time (R3).
    func drainRetries() {
        guard canOpen, onLateContent != nil else { return }
        let started = handlerLock.withLock { () -> Bool in
            guard !draining else { return false }
            draining = true
            return true
        }
        guard started else { return }
        let epoch = identityEpoch
        executor.submit { [self] in
            guard identityEpoch == epoch else {
                endDrain()
                return
            }
            retryStep(retryJobs(), 0, epoch: epoch)
        }
    }

    private func endDrain() {
        handlerLock.withLock { draining = false }
    }

    /// One hint to fetch again.
    private struct RetryJob {
        var messageId: String
        var sid: String?
        var token: String
        var source: E2eeSource
        /// A stored hint: the envelope that comes back is kept for the pending list to open (R3-8).
        var storesEnvelope: Bool
        /// The user opened the notification: the content is routed to the app even when its `enc` was shown already.
        var tapped = false
    }

    /// The retry set, then the stored hints whose token still waits and that the retry set does not hold already.
    ///
    /// In ``SinchE2eeMode/appOnly`` the sweep owns the hints of the APNs notifications that wait in the notification centre:
    /// it fetches them, replaces the entry and clears the retry entry. A foreground retry of them would show the content
    /// in the app, which nobody asked for, so only an entry the user tapped is retried here (R4 of H19).
    private func retryJobs() -> [RetryJob] {
        let appOnly = mode == .appOnly
        let entries = retry.entries()
        var jobs = entries.filter { !(appOnly && $0.source != "relay" && $0.tapped != true) }.map {
            RetryJob(messageId: $0.messageId, sid: $0.sid, token: $0.token, source: .apns, storesEnvelope: $0.source == "relay",
                     tapped: $0.tapped == true)
        }
        let known = Set(entries.map(\.messageId))
        for (id, token) in fetched.tokens().sorted(by: { $0.key < $1.key }) where !known.contains(id) {
            jobs.append(RetryJob(messageId: id, sid: nil, token: token, source: .relay, storesEnvelope: true))
        }
        return jobs
    }

    private func retryStep(_ jobs: [RetryJob], _ index: Int, epoch: Int) {
        guard index < jobs.count, identityEpoch == epoch else {
            endDrain()
            return
        }
        let job = jobs[index]
        var built = [E2eeDecryptor.fetchKey: job.token, PushMessageIdentity.metadataKey: job.messageId]
        if let sid = job.sid { built[E2eeDecryptor.sidKey] = sid }
        let payload = built
        fetchAndOpen(payload: payload, source: job.source, epoch: epoch) { [self] outcome in
            guard identityEpoch == epoch else {
                endDrain()
                return
            }
            // The envelope of a stored hint is kept whether it opened or not: the token has done its work, and the list
            // opens it on read. Written only while the identity is the one that started the drain (R2).
            if job.storesEnvelope, let envelope = outcome.envelope {
                writeIfCurrent(epoch) { fetched.put(messageId: job.messageId, envelope: envelope) }
            }
            switch outcome.result {
            case .success(let opened):
                if let handler = onLateContent {
                    note(.fetch, payload: payload, outcome: .opened)
                    handler(E2eeDecryptor.normalise(payload: payload, opened: opened), job.tapped ? false : opened.duplicate, epoch)
                    writeIfCurrent(epoch) { retry.remove(messageId: job.messageId) }
                }
            case .failure(let failure):
                // Dropped for good only on a terminal end; a retryable one is tried again on the next foreground.
                if outcome.ended == .terminal {
                    writeIfCurrent(epoch) {
                        markTerminalIfDefinitive(failure, payload: payload, ended: outcome.ended)
                        retry.remove(messageId: job.messageId)
                        fetched.removeToken(messageId: job.messageId)
                    }
                }
            }
            retryStep(jobs, index + 1, epoch: epoch)
        }
    }

    // MARK: Wipe

    private func clearStores() -> Bool {
        let keysCleared = keyManager.wipe()
        encSet.removeAll()
        fetched.removeAll()
        let failuresCleared = nseFailures.removeAll()
        reportedFailures.removeAll()
        apnsMarks.removeAll()
        retry.removeAll()
        sharedSeen.removeExtensionMarks()
        return keysCleared && failuresCleared
    }

    /// Runs `write` only while the identity is still `epoch`, and returns whether it ran. The check and the write are one
    /// step against key retirement, so a stale fetch cannot write into another owner's state.
    @discardableResult
    private func writeIfCurrent(_ epoch: Int, subscriber: String? = nil, _ write: () -> Void) -> Bool {
        writeLock.withLock {
            guard isOwnerActive, identityEpoch == epoch, isCurrentSubscriber(subscriber) else { return false }
            write()
            return true
        }
    }

    // MARK: Internals

    private struct FetchOutcome {
        var result: Result<E2eeOpened, E2eeFailure>
        var envelope: Data?
        /// How the fetch ended, `nil` when none was made (no key, no token, no base URL).
        var ended: SealedFetchOutcome?
    }

    /// Fetches and opens, then calls `then` on the fetch executor. No key answers `no_key` before any fetch (H6), and no
    /// base URL leaves no fetcher, which the decryptor answers `fetch_failed`. Fetches of one token are shared (R8): the
    /// first asks the server, the others wait for its answer, and each opens the envelope itself (the `enc` set decides
    /// per copy whether it is a duplicate).
    private func fetchAndOpen(payload: [String: String], source: E2eeSource, epoch: Int,
                              then: @escaping @Sendable (FetchOutcome) -> Void) {
        guard let token = payload[E2eeDecryptor.fetchKey], !token.isEmpty, !keyStore.heldKeys().isEmpty else {
            executor.submit { [self] in
                then(openFetched(payload: payload, source: source, epoch: epoch, ended: nil))
            }
            return
        }
        let id = FetchID(epoch: epoch, token: token)
        let baseURL: URL? = writeLock.withLock {
            guard isOwnerActive, identityEpoch == epoch else { return nil }
            return reportBaseURL()
        }
        coalescedFetch(id: id, baseURL: baseURL) { [self] ended in
            then(openFetched(payload: payload, source: source, epoch: epoch, ended: ended))
        }
    }

    private func openFetched(payload: [String: String], source: E2eeSource, epoch: Int,
                             ended: SealedFetchOutcome?) -> FetchOutcome {
        var result: Result<E2eeOpened, E2eeFailure> = .failure(E2eeFailure(.noKey))
        writeIfCurrent(epoch) {
            let fetcher = ended.map(PrefetchedFetcher.init)
            result = decryptor(fetcher: fetcher).openDetailed(source: source, payload: payload)
        }
        guard case .envelope(let bytes) = ended else {
            return FetchOutcome(result: result, envelope: nil, ended: ended)
        }
        return FetchOutcome(result: result, envelope: bytes, ended: ended)
    }

    /// How many callers wait for a fetch of `token` in the current identity (the leader included).
    func inFlightWaiters(for token: String) -> Int {
        let id = FetchID(epoch: identityEpoch, token: token)
        return handlerLock.withLock { inFlight[id]?.count ?? 0 }
    }

    private func coalescedFetch(id: FetchID, baseURL: URL?, then: @escaping @Sendable (SealedFetchOutcome) -> Void) {
        let leads = handlerLock.withLock { () -> Bool in
            if inFlight[id] != nil {
                inFlight[id]?.append(then)
                return false
            }
            inFlight[id] = [then]
            return true
        }
        guard leads else { return }
        executor.submit { [self] in
            let ended: SealedFetchOutcome
            if identityEpoch == id.epoch, let baseURL {
                ended = makeFetcher(baseURL).fetchOutcome(token: id.token)
            } else {
                ended = .retryable
            }
            let waiters = handlerLock.withLock { inFlight.removeValue(forKey: id) ?? [] }
            for waiter in waiters { waiter(ended) }
        }
    }

    private func addToRetry(code: E2eeFailureCode, payload: [String: String], source: String, messageId: String? = nil,
                            ended: SealedFetchOutcome?, tapped: Bool = false) {
        // A terminal end (`NOT_FOUND`, over the size cap) cannot succeed later: the one `fetch_failed` is all there is (R11).
        guard code == .fetchFailed, ended != .terminal, let token = payload[E2eeDecryptor.fetchKey],
              let id = messageId ?? payload[PushMessageIdentity.metadataKey] else { return }
        retry.add(messageId: id, sid: payload[E2eeDecryptor.sidKey], token: token, source: source, tapped: tapped)
    }

    // MARK: The sweep's view of failures and retries (H19)

    /// The ids of `messageIds` that failed for good (``E2eeReportedFailures/markTerminal(_:)``) and have no retry entry
    /// waiting. Definitive means a bad or unsupported envelope, a decrypt that failed, malformed or stale content, an
    /// `unknown_kid` read from a readable key store, or a fetch that ended `NOT_FOUND` or over the size cap: nothing later
    /// changes the result, so the sweep leaves them alone instead of opening them again at every foreground.
    ///
    /// A failure that may pass is not in the list although it was reported (once per message id, by the ledger): a `no_key`
    /// from a key file that could not be read yet (a launch before the first unlock), a `fetch_failed` that may succeed later,
    /// including one whose retry entry the bounded list evicted. The next sweep opens or fetches it again (R6).
    /// Reads the retry file: call off the main thread.
    func terminalFailures(among messageIds: [String]) -> Set<String> {
        let terminal = reportedFailures.terminal(among: messageIds)
        guard !terminal.isEmpty else { return [] }
        let retrying = Set(retry.entries().map(\.messageId))
        return terminal.subtracting(retrying)
    }

    /// Records that the failure of an app-side open or fetch is definitive, so the sweep stops looking at its message (R6).
    /// `no_key` never is (the key may arrive, or the file may be readable later), nor is a transient failure or a fetch
    /// whose end was not terminal.
    private func markTerminalIfDefinitive(_ failure: E2eeFailure, payload: [String: String], messageId: String? = nil,
                                          ended: SealedFetchOutcome? = nil) {
        guard let id = messageId ?? payload[PushMessageIdentity.metadataKey], !id.isEmpty else { return }
        let definitive: Bool
        switch failure.code {
        case .badEnvelope, .unsupportedVersion, .decryptFailed, .malformedContent, .stale, .unknownKid:
            definitive = !failure.transient
        case .fetchFailed:
            definitive = ended == .terminal
        case .noKey:
            definitive = false
        }
        if definitive { reportedFailures.markTerminal(id) }
    }

    /// A hint the sweep fetched has its content: its retry entry is done. Writes the retry file: call off the main thread.
    func hintFetchedBySweep(messageId: String, epoch: Int) {
        writeIfCurrent(epoch) { retry.remove(messageId: messageId) }
    }

    private func note(_ path: SinchE2eeEvent.Path, payload: [String: String], outcome: SinchE2eeEvent.Outcome,
                      messageId: String? = nil) {
        events.emit(SinchE2eeEvent(path: path, outcome: outcome,
                                   messageId: messageId ?? payload[PushMessageIdentity.metadataKey],
                                   sid: payload[E2eeDecryptor.sidKey], date: now()))
    }

    /// Notes a failure: the event, and the E17 re-send when it is a definite `no_key` / `unknown_kid`. A failure from a key
    /// store that cannot be read right now is `transient` and never arms the re-send (D12). The caller reports where it must.
    private func noteFailure(_ failure: E2eeFailure, payload: [String: String], path: SinchE2eeEvent.Path,
                             messageId: String? = nil) {
        note(path, payload: payload, outcome: .failed(code: failure.code.rawValue), messageId: messageId)
        if keyManager.requestResend(after: failure.code, transient: failure.transient) { onResendRequested?() }
    }

    // MARK: Maps

    /// The string-valued top-level entries of a push: what the opener reads.
    static func stringPayload(_ userInfo: [AnyHashable: Any]) -> [String: String] {
        var payload: [String: String] = [:]
        for (key, value) in userInfo {
            if let key = key as? String, let value = value as? String { payload[key] = value }
        }
        return payload
    }

    /// The fields permitted in logs for encrypted notifications.
    static func notificationDiagnostics(_ userInfo: [AnyHashable: Any]) -> String {
        let ids = [PushMessageIdentity.metadataKey, E2eeDecryptor.sidKey].compactMap { key -> String? in
            guard let value = userInfo[key] as? String, !value.isEmpty, value.utf8.count <= 128,
                  value.utf8.allSatisfy({
                      (48...57).contains($0) || (65...90).contains($0) || (97...122).contains($0)
                          || $0 == 45 || $0 == 46 || $0 == 95
                  }) else { return nil }
            return "\(key)=\(value)"
        }
        return (["encrypted push"] + ids).joined(separator: " ")
    }

    /// `userInfo` without `sinch.push.enc`, `fetch` and `kid`: they never reach host code (S8).
    static func stripped(_ userInfo: [AnyHashable: Any]) -> [AnyHashable: Any] {
        var map = userInfo
        for key in E2eeLogRedaction.redactedKeys { map.removeValue(forKey: key) }
        return map
    }

    /// `userInfo` stripped, then the normalised map over it: keeps `aps`, the category and every non-string value.
    static func merged(_ userInfo: [AnyHashable: Any], with map: [String: String]) -> [AnyHashable: Any] {
        var merged = stripped(userInfo)
        // `aps` is the system's dictionary: no string of the map ever replaces it (H17).
        for (key, value) in map where key != "aps" { merged[key] = value }
        return merged
    }

    /// The relay event as the host sees it: the stripped metadata (S8), with the decrypted `title`, `body`, `imageUrl` and
    /// metadata when `opened` is given. The sealed event itself is what the pending store keeps (S2).
    static func copy(of event: SocketMessageEvent, opened: E2eeOpened?) -> SocketMessageEvent {
        var copy = event
        guard let opened else {
            copy.metadata = E2eeLogRedaction.redacted(event.metadata)
            return copy
        }
        // The event has fields of its own for the three content keys; they are not metadata unless the frame had them.
        let contentKeys = ["title", "body", "imageUrl"].filter { event.metadata[$0] == nil }
        var metadata = E2eeDecryptor.normalise(payload: event.metadata, opened: opened, dropOtpCode: true)
        if event.metadata[OtpPushHint.kindKey] == OtpPushHint.kindValue
            || metadata[OtpPushHint.kindKey] == OtpPushHint.kindValue {
            let hintKeys = [OtpPushHint.kindKey, OtpPushHint.messageIDKey, OtpPushHint.subscriberIDKey,
                            OtpPushHint.ownerKey, OtpPushHint.modeKey, E2eeDecryptor.decKey]
            copy.metadata = metadata.filter { hintKeys.contains($0.key) }
            copy.metadata[OtpPushHint.kindKey] = OtpPushHint.kindValue
            return copy
        }
        for key in contentKeys { metadata.removeValue(forKey: key) }
        copy.metadata = metadata
        if !opened.content.title.isEmpty { copy.title = opened.content.title }
        if !opened.content.body.isEmpty { copy.body = opened.content.body }
        if !opened.content.imageURL.isEmpty { copy.imageUrl = opened.content.imageURL }
        return copy
    }

    /// The kid texts the stored relay entries are sealed to: from the inline envelope, or from the kid index of a fetched
    /// one. No envelope file is read (R7).
    static func sealedKids(of events: [SocketMessageEvent], fetchedKids: [String: String]) -> Set<String> {
        var kids = Set<String>()
        for event in events {
            if let text = event.metadata[E2eeDecryptor.encKey] {
                if case .success(let envelope) = E2eeEnvelope.parse(text: text) { kids.insert(E2eeBase64URL.encode(envelope.kid)) }
            } else if let kid = fetchedKids[event.id] {
                kids.insert(kid)
            }
        }
        return kids
    }
}

/// Hands the decryptor the answer of a fetch that already ran.
private final class PrefetchedFetcher: SealedMessageFetcher, @unchecked Sendable {
    private let outcome: SealedFetchOutcome

    init(_ outcome: SealedFetchOutcome) {
        self.outcome = outcome
    }

    func fetchEnvelope(token: String) -> Data? {
        if case .envelope(let bytes) = outcome { return bytes }
        return nil
    }
}
