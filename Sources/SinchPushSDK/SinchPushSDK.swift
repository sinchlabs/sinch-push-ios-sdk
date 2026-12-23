import Foundation
import Combine
import CryptoKit
import UIKit
import SinchPushSDKNotificationExtension
import os

/// The standalone Sinch push SDK.
///
/// Gives a host app an identity and an access token, APNs subscriptions, the foreground push relay, delivery reports
/// and in-app message alerts. The Notification Service Extension is a product of its own
/// (``SinchPushNotificationExtension``).
///
/// ```swift
/// SinchPushSDK.shared.initialize(
///     config: .init(projectID: "…", clientID: "…", configID: "…", region: .EU1),
///     options: .init(environment: .prod, appGroup: "group.…"))
/// SinchPushSDK.shared.setIdentity(.anonymous)
/// SinchPushSDK.shared.push.sendDeviceToken(deviceToken)
/// ```
public final class SinchPushSDK: @unchecked Sendable {

    /// Contains all methods regarding push notifications. To be able to use push notifications you need to call `setIdentity` method.
    private var _push: SinchPush?
    public var push: SinchPush {
        if let existing = _push { return existing }
        let new = MainActor.assumeIsolated {
            installInAppPresenterIfNeeded()
            return DefaultSinchPush(pushNotificationHandler: pushNotificationHandler,
                             inAppPresenter: inAppPresenterBox,
                             socketManager: pushSocketManager,
                             relaySettings: relaySettings,
                             deliveryReporter: deliveryReporter,
                             restoreDeliveryReportSession: { [unowned self] in
                                 await self.restoreDeliveryReportSessionIfMissing()
                             },
                             reportUploaders: reportUploaders,
                             otp: otp,
                             otpCoordinator: otpCoordinator,
                             restoreOtpSession: { [weak self] in self?.restoreDeliveryReportSessionOnMain() },
                             e2ee: e2eeRuntime)
        }
        _push = new
        e2eeRuntime.drainRetries()
        e2eeRuntime.sweepDeliveredNotifications()
        return new
    }

    /// Device key status and open events for end-to-end encrypted pushes.
    public var e2ee: SinchE2ee {
        SinchE2ee(runtime: e2eeRuntime, resubscribe: { [weak self] in self?.resubscribeOnMain() })
    }

    private let e2eeMode = OSAllocatedUnfairLock(initialState: SinchE2eeMode.off)
    private struct E2eeReportContext: Sendable {
        let owner: String
        let baseURL: URL?
    }

    private let e2eeReportContext = OSAllocatedUnfairLock<E2eeReportContext?>(initialState: nil)
    private(set) lazy var e2eeRuntime = makeE2eeRuntime()
    private var e2eeForegroundObserver: NSObjectProtocol?

    /// The in-app message presenter. The in-app UI (`InApp/`) sets itself here; the default shows nothing.
    ///
    /// It may be set before or after ``push`` is first read, and the APNs path and the relay both use the latest value.
    public var inAppPresenter: InAppMessagePresenting {
        get { inAppPresenterBox.presenter }
        set { inAppPresenterBox.presenter = newValue }
    }

    /// The in-app message entry point: the delegate, the theme and the enable switch.
    @MainActor
    public var inAppMessages: InAppMessages { InAppMessages.shared }

    /// The suffix follows the environment: `-prod` for ``SinchPushEnvironment/prod``, `-dev` otherwise. The chat SDK
    /// gets it so both SDKs report the same family of version strings.
    public nonisolated(unsafe) private(set) static var version = baseVersion + "-dev"

    private static let baseVersion = "1.3.2"

    /// The dedupe set shared by the socket and the APNs handlers.
    let seenMessageRegistry: SeenMessageRegistry
    private let socketStateStore: SocketStateStore
    /// The queue the push relay and the delivery reports run on.
    private let socketScheduler: Scheduler
    /// Reports APNs deliveries to sinch-push. Fixed at init: `push` and the socket manager capture it on first use.
    let deliveryReporter: DeliveryReporter
    /// The background `URLSession`s the delivery reports are uploaded with, and the files they share with the
    /// Notification Service Extension.
    let reportUploaders: ReportUploaders
    /// Copies the access token for the Notification Service Extension into the App Group.
    private var credentialsMirror: ReportCredentialsMirror { ReportCredentialsMirror(container: reportUploaders.container) }
    /// Whether the app was launched, or is, in the background. `initialize` restores the delivery-report session then only.
    var isApplicationInBackground: @MainActor @Sendable () -> Bool = { UIApplication.shared.applicationState == .background }
    /// Builds the push API client the delivery reports go through. `nil` means no reports.
    var deliveryReportClientFactory: (Region) -> PushAPIClient? = { DefaultPushAPIClient(region: $0) }
    /// Builds the chat token repository of ``setIdentity(with:identity:)``. Tests inject a fake.
    var authRepositoryFactory: @Sendable (SinchSDKConfig.AppConfig, StandardMetadata) -> AuthRepository = {
        DefaultAuthRepository(config: $0, metadata: $1)
    }
    /// Opens the identity's token storage for login, migrating tokens saved by older SDK versions.
    var identityAuthStorage: (SinchSDKConfig.AppConfig) -> AuthStorage = { config in
        let storage = KeychainAuthStorage(config: config)
        _ = AuthStorageMigrator(keychainStorage: storage)
        return storage
    }
    /// Builds the push repository the Subscribe and Unsubscribe paths use. Tests inject a fake.
    var pushRepositoryFactory: @Sendable (Region, AuthDataSource, StandardMetadata) -> PushRepository = {
        DefaultPushRepository(region: $0, authDataSource: $1, metadata: $2)
    }
    /// Builds the relay manager on first use. Tests inject one over fake dependencies, so no live
    /// notification centre or WebSocket is needed; the production wiring is `nil`.
    var pushSocketManagerFactory: (@MainActor () -> PushSocketManager)?
    /// The storage the token of a stored config is read from, for the delivery reports of a background launch.
    var deliveryReportAuthStorage: (SinchSDKConfig.AppConfig) -> AuthStorage = { KeychainAuthStorage(config: $0) }
    /// The config `setIdentity` last succeeded with, for the delivery reports of a background launch.
    var storedAppConfigStore = StoredAppConfigStore()
    /// The runtime relay switch, and the configuration the relay state is derived from.
    let relaySettings: RelaySettings
    /// Bumped by each `setIdentity` and `removeIdentity`. A late `setIdentity` completion checks it before starting the relay.
    let identityChangeCounter = OSAllocatedUnfairLock(initialState: 0)
    /// Serialize submissions from every thread. The main actor owns draining and the unsubscribe barrier.
    private let identityTransitions = OSAllocatedUnfairLock(initialState: [@MainActor @Sendable () -> Void]())
    @MainActor private var drainingIdentityTransitions = false
    @MainActor private var unsubscribing = false
    @MainActor private var authenticatingIdentity = false
    @MainActor private var identityRequest = 0
    @MainActor var retiredSubscriptions: RetiredPushSubscriptions?
    @MainActor private var retiringSubscriptions = false
    @MainActor private var identityRegion: Region?
    @MainActor private var subscriptionIdentityGeneration: Int?
    @MainActor private var restoredReportAuth: (source: AuthDataSource, region: Region)?

    /// The identity `setIdentity` last ran for, by the Keychain account of its config and its normalised identity.
    /// The delivery reports of another identity are dropped. Config fields that are not part of the account (locale,
    /// relay) are not part of the identity.
    @MainActor private var deliveryReportIdentity: (account: String, identity: SinchSDKIdentity, reportBaseURL: URL?)?

    let otpEvents = OtpEventBroadcaster()
    @MainActor var otpSession: OtpPushSession?
    /// Retired only on an owner, endpoint or logout boundary. Rebinding the same owner lets in-flight OTP work finish.
    let otpSessionCounter = OSAllocatedUnfairLock(initialState: 0)
    @MainActor private var restoringPreviousIdentity = true

    @MainActor lazy var otp = SinchOtp(broadcaster: otpEvents, coordinator: { [unowned self] in otpCoordinator })
    @MainActor lazy var otpCoordinator = makeOtpCoordinator()

    @MainActor private var _pushSocketManager: PushSocketManager?
    @MainActor var pushSocketManager: PushSocketManager {
        if let existing = _pushSocketManager { return existing }
        installInAppPresenterIfNeeded()
        let new = pushSocketManagerFactory?() ?? PushSocketManager(
            dependencies: .live(registry: seenMessageRegistry, store: socketStateStore,
                                relaySwitch: relaySettings.effectiveSwitch, scheduler: socketScheduler,
                                e2ee: e2eeRuntime),
            settings: relaySettings,
            showInApp: { [box = inAppPresenterBox] metadata in
                box.present(metadata: metadata)
            })
        new.onAccessTokenRefreshed = { [unowned self] in
            self.deliveryReporter.flush()
        }
        new.onOtpHint = { [weak self] message in
            guard let otp = self?.otpCoordinator, otp.isEnabled else { return }
            otp.hint(messageId: OtpPushHint.messageId(metadata: message.metadata) ?? message.id,
                     trigger: .relay,
                     demo: otp.demoFallback == nil ? nil : OtpPushHint.demoHint(metadata: message.metadata))
        }
        new.setOtpIntakeEnabled(otpCoordinator.isEnabled)
        _pushSocketManager = new
        return new
    }

    public static let shared = SinchPushSDK()

    let pushNotificationHandler: DefaultPushNotificationHandler
    private let inAppPresenterBox = InAppPresenterBox()

    var options: SinchPushInitializeOptions?

    /// The chat SDK sets its own locale before it has a config; otherwise the config's locale wins.
    private var localeOverride: Locale?

    /// The metadata every RPC carries. It reads the latest config and version, so a repository made after
    /// `setIdentity` sends the values of that identity.
    var metadata: StandardMetadata {
        StandardMetadata(locale: localeOverride ?? config?.locale ?? .current, sdkVersion: Self.version)
    }

    private(set) var config: SinchSDKConfig.AppConfig? {
        didSet {
            relaySettings.appConfig = config
        }
    }
    var authDataSource: AuthDataSource? {
        didSet {
            pushNotificationHandler.authDataSource = authDataSource
        }
    }

    /// - Parameters:
    ///   - makeDeliveryReporter: Builds the reporter on the scheduler the push relay runs on. Tests inject theirs.
    ///   - reportUploaders: The background uploads of the delivery reports. Tests inject theirs.
    init(makeDeliveryReporter: ((Scheduler) -> DeliveryReporter)? = nil, reportUploaders: ReportUploaders? = nil) {
        let store = UserDefaultsSocketStateStore()
        let uploaders = reportUploaders ?? ReportUploaders(container: ReportContainer())
        let registry = SeenMessageRegistry(store: store, shared: SharedSeenStore(container: uploaders.container))
        socketStateStore = store
        seenMessageRegistry = registry
        let scheduler = DispatchScheduler()
        socketScheduler = scheduler
        self.reportUploaders = uploaders
        let reporter = makeDeliveryReporter?(scheduler) ?? DeliveryReporter(
            outbox: DeliveryReportOutbox(store: FileDeliveryReportStore()),
            dependencies: .live(scheduler: scheduler, uploaders: uploaders, metadata: .init()))
        deliveryReporter = reporter
        uploaders.reporter = reporter
        let settings = RelaySettings()
        relaySettings = settings
        pushNotificationHandler = DefaultPushNotificationHandler(
            deviceInfoProvider: SystemDeviceInfoProvider.live(relaySwitch: settings.effectiveSwitch))
        let runtime = e2eeRuntime
        pushNotificationHandler.e2eeKeys = runtime.keyManager
        pushNotificationHandler.canUseE2eeKeys = {
            if runtime.mode == .off { return runtime.hasBoundOwner && runtime.hasStoredOwner }
            return runtime.canOpen
        }
        pushNotificationHandler.onSubscribed = { runtime.setSubscriberID($0) }
        runtime.onResendRequested = { [weak self] in self?.resubscribeOnMain() }
        uploaders.onExtensionSessionFinished = { [weak runtime] in runtime?.drainExtensionFailures() }
        reporter.acceptsPendingDelivery = { [weak runtime] in runtime?.acceptsPendingDelivery($0) ?? false }
        reporter.onSessionReady = { [weak runtime] in
            DispatchQueue.main.async { runtime?.drainExtensionFailures() }
        }
    }

    deinit {
        if let e2eeForegroundObserver { NotificationCenter.default.removeObserver(e2eeForegroundObserver) }
    }

    private func makeE2eeRuntime() -> E2eeRuntime {
        let generation = identityChangeCounter
        let store = socketStateStore
        let reporter = deliveryReporter
        let mode = e2eeMode
        let reportContext = e2eeReportContext
        return E2eeRuntime(
            container: reportUploaders.container,
            canDecryptInBackground: { mode.withLock { $0 } != .off },
            mode: { mode.withLock { $0 } },
            pendingEvents: { store.loadPendingMessages() },
            identityEpoch: { generation.withLock { $0 } },
            reportBaseURL: { reportContext.withLock { $0?.baseURL } },
            failureSink: { messageID, subscriberID in
                guard let owner = reportContext.withLock({ $0?.owner }) else { return false }
                return reporter.reportE2eeFailure(messageID: messageID, subscriberID: subscriberID, owner: owner)
            },
            deliveredAccounted: { reporter.isDeliveryAccounted(messageID: $0, subscriberID: $1) },
            requiresBoundOwner: true,
            retireNotifications: { $0.removeNotifications() })
    }

    private func resubscribeOnMain() {
        DispatchQueue.main.async { [weak self] in self?.pushNotificationHandler.resubscribeIfNeeded() }
    }

    // MARK: - Initialization

    /// Initialization of the SDK.
    ///
    /// - Parameters:
    ///   - config: The app's Sinch config. It may also arrive with ``setIdentity(with:identity:completion:)``; pass it
    ///     here to have the locale and the relay settings ready before the first identity.
    ///   - options: The push environment and the App Group shared with the Notification Service Extension.
    ///     ``SinchPushEnvironment/off`` registers for no remote notifications and subscribes no device.
    public func initialize(config: SinchSDKConfig.AppConfig? = nil,
                           options: SinchPushInitializeOptions = .standard) {
        runOnMain { [self] in
            Self.version = Self.baseVersion + (options.environment == .prod ? "-prod" : "-dev")
            if let config {
                if let identity = deliveryReportIdentity,
                   identity.account != KeychainAuthStorage.accountKey(for: config)
                    || identity.reportBaseURL != config.region.pushReportBaseURL
                    || (identityRegion ?? restoredReportAuth?.region)?.withoutRelayURL != config.region.withoutRelayURL {
                    _ = nextIdentityChange()
                    authenticatingIdentity = false
                    pushNotificationHandler.retireSubscription()
                    stopPushRelay()
                }
                self.config = config
            }
            self.options = options
            configureE2ee(options)
            if options.environment != .off {
                registerForRemoteNotificationIfNeeded()
                setPushRepositoryIfPossible()
            } else {
                pushNotificationHandler.retireSubscription()
            }
            _ = otpCoordinator
            if isApplicationInBackground() { restoreDeliveryReportSessionOnMain() }
            drainE2eeWork()
            retryRetiredSubscriptions()
            // Delivers the completions of uploads that finished while the app was unavailable.
            reportUploaders.activateSessions()
        }
    }

    static func e2eeMode(for options: SinchPushInitializeOptions, sharedContainer: Bool) -> SinchE2eeMode {
        guard #available(iOS 17.0, *), options.environment != .off else { return .off }
        if options.notificationExtensionConfigured, sharedContainer { return .notificationExtension }
        return options.e2eeWithoutNotificationExtension ? .appOnly : .off
    }

    @MainActor
    private func configureE2ee(_ options: SinchPushInitializeOptions) {
        let target = reportUploaders.container.resolved(appGroup: options.appGroup)
        let mode = Self.e2eeMode(for: options, sharedContainer: target.isShared)
        e2eeRuntime.configureNotificationContainer(appGroup: options.appGroup) {
            e2eeMode.withLock { $0 = mode }
        }
        if e2eeForegroundObserver == nil {
            e2eeForegroundObserver = NotificationCenter.default.addObserver(
                forName: UIApplication.willEnterForegroundNotification, object: nil, queue: nil
            ) { [weak self] _ in
                guard let self else { return }
                self.runOnMain {
                    self.drainE2eeWork()
                    self.retryRetiredSubscriptions()
                    self.pushNotificationHandler.resubscribeIfNeeded()
                }
            }
        }
    }

    @MainActor
    private func drainE2eeWork() {
        e2eeRuntime.retryOwnerRetirement()
        if !e2eeRuntime.hasBoundOwner, let owner = e2eeReportContext.withLock({ $0?.owner }) {
            _ = e2eeRuntime.bindOwner(owner, activate: true)
        }
        e2eeRuntime.moveKeysToPreferredStorage()
        deliveryReporter.drainPendingDeliveries()
        e2eeRuntime.drainExtensionFailures()
        e2eeRuntime.drainRetries()
        if !isApplicationInBackground() { e2eeRuntime.sweepDeliveredNotifications() }
    }

    /// The local owner includes the push and auth endpoints, including custom regions sharing one Keychain account.
    static func e2eeOwner(config: SinchSDKConfig.AppConfig, identity: SinchSDKIdentity) -> String {
        let user: [String]
        switch identity {
        case .anonymous: user = ["anonymous"]
        case .selfSigned(let id, _), .selfSignedWithAppSecret(let id, _): user = ["signed", id]
        }
        let fields = [config.projectID, config.clientID, config.configID, config.region.chatHost,
                      config.region.pushAPIHost, config.region.port.map(String.init) ?? "",
                      String(config.region.isSecure)] + user
        let data = (try? JSONEncoder().encode(fields)) ?? Data()
        return E2eeBase64URL.encode(Data(SHA256.hash(data: data)))
    }

    @MainActor
    private func activateE2ee(config: SinchSDKConfig.AppConfig, identity: SinchSDKIdentity) {
        let owner = Self.e2eeOwner(config: config, identity: identity)
        e2eeReportContext.withLock { $0 = E2eeReportContext(owner: owner, baseURL: config.region.pushReportBaseURL) }
        if e2eeRuntime.bindOwner(owner, activate: true) {
            e2eeRuntime.moveKeysToPreferredStorage()
        }
    }

    // MARK: - Identity

    /// Sets identity of the user.
    /// This method must be called `as soon as` we can authorize the user.
    /// Calling this method once again causes the token will be `regenerated`.
    /// If the type of token is different than current one. Example: anonymous vs signed -> token `will be` regenerated.
    /// - Parameters:
    ///   - config: Configuration of sdk.
    ///   - identity: The way of user authorization.
    ///   - completion: Callback with result of user authorization.
    public func setIdentity(with config: SinchSDKConfig.AppConfig, identity: SinchSDKIdentity,
                            completion: (@Sendable (Result<Void, SinchSDKIdentityError>) -> Void)? = nil) {
        enqueueIdentityTransition { [self] in
            setIdentityOnMain(config: config, identity: identity, completion: completion)
        }
    }

    /// Sets the identity with the config passed to ``initialize(config:options:)``.
    public func setIdentity(_ identity: SinchSDKIdentity,
                            completion: (@Sendable (Result<Void, SinchSDKIdentityError>) -> Void)? = nil) {
        enqueueIdentityTransition { [self] in
            guard let config else {
                completion?(.failure(.internalError(tracingID: "initialize(config:) was not called")))
                return
            }
            setIdentityOnMain(config: config, identity: identity, completion: completion)
        }
    }

    @MainActor
    private func setIdentityOnMain(config: SinchSDKConfig.AppConfig, identity: SinchSDKIdentity,
                                   completion: (@Sendable (Result<Void, SinchSDKIdentityError>) -> Void)?) {
        identityRequest += 1
        let request = identityRequest
        let identityChange = identityChangeCounter.withLock { $0 + 1 }
        authenticatingIdentity = true
        let previousOwner = storedDeliveryReportOwner()
        let storage = PendingIdentityAuthStorage(base: authStorage(identityAuthStorage(config), generation: identityChange))
        let mirror = credentialsMirror
        let source = DefaultAuthDataSource(authRepository: authRepositoryFactory(config, metadata), authStorage: storage)

        source.generateToken(config: config, identity: identity) { result in
            self.runOnMain { [self] in
                guard identityRequest == request, identityChangeCounter.withLock({ $0 }) == identityChange - 1 else {
                    completion?(.failure(.internalError(tracingID: "identity changed")))
                    return
                }
                switch result {
                case .failure(.internalError(let tracingID)):
                    authenticatingIdentity = false
                    retryRetiredSubscriptions()
                    completion?(.failure(.internalError(tracingID: tracingID)))
                case .failure:
                    authenticatingIdentity = false
                    retryRetiredSubscriptions()
                    completion?(.failure(.internalError(tracingID: "unknown")))
                case .success(let token):
                    if let previous = activeSubscriptionAuthorization(), !previous.hasSameSubscriptionOwner(as: token),
                       !retirementQueue.enqueue(previous, tokens: pushNotificationHandler.retirementTokens(for: previous)) {
                        authenticatingIdentity = false
                        completion?(.failure(.internalError(tracingID: "previous push subscription could not be saved")))
                        return
                    }
                    _ = nextIdentityChange()
                    pushNotificationHandler.retireSubscription()
                    stopPushRelayIfIdentityChanges(config: config, identity: identity, previousOwner: previousOwner)
                    self.config = config
                    authDataSource = source
                    identityRegion = config.region
                    activateE2ee(config: config, identity: token.sinchIdentity)
                    startDeliveryReports(config: config, auth: source, identity: token.sinchIdentity,
                                         previousOwner: previousOwner) { queueBound in
                        self.runOnMain { [self] in
                            guard identityChangeCounter.withLock({ $0 }) == identityChange else {
                                completion?(.failure(.internalError(tracingID: "identity changed")))
                                return
                            }
                            if queueBound {
                                // A cold launch can read the new authorization only after the queue belongs to its owner.
                                storage.allowPersistence()
                                persistIdentity(config: config, token: token, mirror: mirror, identityChange: identityChange)
                            } else {
                                Logger.warning("push delivery reports: outbox owner could not be saved")
                                mirror.resume()
                                mirror.update(from: token)
                            }
                            restoredReportAuth = nil
                            deliveryReporter.flush()
                            setOtpSession(config: config, auth: source) { [counter = identityChangeCounter] in
                                counter.withLock { $0 } == identityChange
                            }
                            subscriptionIdentityGeneration = identityChange
                            if identityRequest == request {
                                authenticatingIdentity = false
                                retryRetiredSubscriptions()
                            }
                            setPushRepositoryIfPossible()
                            drainE2eeWork()
                            startPushRelay(config: config, auth: token, identityChange: identityChange)
                            completion?(.success(()))
                        }
                    }
                }
            }
        }
    }

    /// Removes identity of the user.
    /// This method is logging out user. It removes token and other user data from the app.
    public func removeIdentity(_ completion: (@Sendable (Result<Void, Error>) -> Void)?) {
        enqueueIdentityTransition { [self] in removeIdentityOnMain(completion) }
    }

    @MainActor
    private func removeIdentityOnMain(_ completion: (@Sendable (Result<Void, Error>) -> Void)?) {
        let currentAuth = authDataSource.map { source in
            (source: source, region: identityRegion ?? source.currentAuthorization?.region ?? config?.region ?? .EU1)
        } ?? restoredReportAuth
        _ = nextIdentityChange()
        authenticatingIdentity = false
        authDataSource = nil
        identityRegion = nil
        restoredReportAuth = nil
        pushNotificationHandler.retireSubscription()
        stopPushRelay()

        guard let currentAuth else {
            completion?(.success(()))
            return
        }
        // Unsubscribe uses the retiring token. Hold later logins until it and token deletion finish.
        unsubscribing = true
        let handler = DefaultPushNotificationHandler(subscribesOnRepositoryChange: false)
        handler.authDataSource = currentAuth.source
        handler.pushRepository = pushRepositoryFactory(currentAuth.region, currentAuth.source, metadata)
        pushNotificationHandler.whenSubscriptionSettles { [self] in
            handler.unsubscribe { result in
                self.runOnMain { [self] in
                    currentAuth.source.deleteToken()
                    completion?(result)
                    unsubscribing = false
                    drainIdentityTransitions()
                    retryRetiredSubscriptions()
                }
            }
        }
    }

    @MainActor
    private var retirementQueue: RetiredPushSubscriptions {
        if let retiredSubscriptions { return retiredSubscriptions }
        let queue = RetiredPushSubscriptions.keychain()
        retiredSubscriptions = queue
        return queue
    }

    @MainActor
    private func activeSubscriptionAuthorization() -> AuthModel? {
        if let token = authDataSource?.currentAuthorization ?? restoredReportAuth?.source.currentAuthorization {
            return token
        }
        guard let config = storedAppConfigStore.load(), let token = deliveryReportAuthStorage(config).read(),
              token.clientID == config.clientID, token.projectID == config.projectID, token.configID == config.configID,
              token.region.withoutRelayURL == config.region.withoutRelayURL else { return nil }
        return token
    }

    @MainActor
    func retryRetiredSubscriptions() {
        guard !authenticatingIdentity, !unsubscribing, !retiringSubscriptions,
              let entries = try? retirementQueue.entries() else { return }
        let active = activeSubscriptionAuthorization()
        let retired = entries.filter { active?.hasSameSubscriptionOwner(as: $0.authorization) != true }
        guard !retired.isEmpty else { return }
        retiringSubscriptions = true
        pushNotificationHandler.retireSubscription()
        pushNotificationHandler.whenSubscriptionSettles { [self] in
            Task { @MainActor in
                defer {
                    retiringSubscriptions = false
                    drainIdentityTransitions()
                    setPushRepositoryIfPossible()
                }
                let deadline = ContinuousClock.now + .seconds(15)
                for entry in retired {
                    let old = entry.authorization
                    let oldConfig = SinchSDKConfig.AppConfig(clientID: old.clientID, projectID: old.projectID,
                                                            configID: old.configID, region: old.region)
                    let source = DefaultAuthDataSource(authRepository: authRepositoryFactory(oldConfig, metadata),
                                                       authStorage: RetirementAuthStorage(old))
                    let repository = pushRepositoryFactory(old.region, source, metadata)
                    for token in entry.tokens.sorted() {
                        guard ContinuousClock.now < deadline else { return }
                        do {
                            do {
                                try await repository.confirmUnsubscribe(token)
                            } catch let error as GrpcWebError where error.grpcStatusCode == GrpcWebStatus.unauthenticated {
                                _ = try await source.refreshToken()
                                try await repository.confirmUnsubscribe(token)
                            }
                        } catch let error as GrpcWebError where error.grpcStatusCode == GrpcWebStatus.notFound {
                            // The subscription is gone.
                        } catch {
                            Logger.warning("Could not remove a retired push subscription")
                            break
                        }
                        guard retirementQueue.acknowledge(old, token: token) else { return }
                        pushNotificationHandler.clearSubscriptionRecords(for: old)
                    }
                }
            }
        }
    }

    private func nextIdentityChange() -> Int {
        identityChangeCounter.withLock { value in
            value += 1
            return value
        }
    }

    private func enqueueIdentityTransition(_ transition: @escaping @MainActor @Sendable () -> Void) {
        identityTransitions.withLock { $0.append(transition) }
        runOnMain { [self] in drainIdentityTransitions() }
    }

    @MainActor
    private func drainIdentityTransitions() {
        guard !drainingIdentityTransitions else { return }
        drainingIdentityTransitions = true
        defer { drainingIdentityTransitions = false }
        while !unsubscribing && !retiringSubscriptions {
            let transition = identityTransitions.withLock { $0.isEmpty ? nil : $0.removeFirst() }
            guard let transition else { return }
            transition()
        }
    }

    // MARK: - Chat SDK hooks

    /// The access token the chat SDK authenticates its gRPC calls with.
    @_spi(SinchChat)
    public var tokenProvider: PushTokenProvider {
        PushTokenProvider(current: { [weak self] in self?.authDataSource })
    }

    /// The config of the latest identity.
    @_spi(SinchChat)
    public var appConfig: SinchSDKConfig.AppConfig? { config }

    /// The locale the RPC metadata carries. Setting it overrides the config's locale until the next `setIdentity`.
    @_spi(SinchChat)
    public var locale: Locale {
        get { metadata.locale }
        set { localeOverride = newValue }
    }

    /// Registers an addressee that handles the APNs notifications of another SDK. The chat SDK registers itself here.
    @_spi(SinchChat)
    public func register(addressee: PushNotificationAddressee) {
        pushNotificationHandler.registerAddressee(addressee)
    }

    /// Unregisters an addressee registered with ``register(addressee:)``.
    @_spi(SinchChat)
    public func remove(addressee: PushNotificationAddressee) {
        pushNotificationHandler.removeAddressee(addressee)
    }

    /// Sets the in-app message presenter. The chat SDK forwards its own delegate here.
    @_spi(SinchChat)
    public func setInAppPresenter(_ presenter: InAppMessagePresenting) {
        inAppPresenter = presenter
    }

    // MARK: - Delivery reports

    /// A launch the system starts in the background never reaches `setIdentity`. The delivery reports can still go
    /// out, as the stored config and the Keychain token are enough to sign them.
    ///
    /// Does nothing when an identity is already set, so it can run again: before the first unlock after a restart the
    /// Keychain and `UserDefaults` read nothing, and a later call restores what the first one could not.
    func restoreDeliveryReportSession() {
        runOnMain { [self] in restoreDeliveryReportSessionOnMain() }
    }

    /// Restores the session when there is none, and returns when the reporter has been given it.
    func restoreDeliveryReportSessionIfMissing() async {
        await MainActor.run { restoreDeliveryReportSessionOnMain() }
    }

    private func authStorage(_ base: AuthStorage, generation: Int) -> AuthStorage {
        let counter = identityChangeCounter
        let mirror = credentialsMirror
        return MirroringAuthStorage(base: base, mirror: mirror,
                                    isCurrent: { counter.withLock { $0 } == generation },
                                    persistToken: { token in
            // A refresh that finishes after logout must not write back to Keychain or the app group.
            counter.withLock { current in
                guard current == generation else { return }
                base.save(token)
                mirror.update(from: token)
            }
        })
    }

    @MainActor
    private func restoreDeliveryReportSessionOnMain() {
        drainIdentityTransitions()
        guard restoringPreviousIdentity, deliveryReportIdentity == nil else { return }
        let generation = identityChangeCounter.withLock { $0 }
        let restorer = DeliveryReportSessionRestorer(
            configStore: storedAppConfigStore,
            authStorage: { [self] in authStorage(deliveryReportAuthStorage($0), generation: generation) },
            pushClient: deliveryReportClientFactory)
        guard let restored = restorer.restore(into: deliveryReporter, matching: config, accepts: { [self] restored in
            let owner = Self.e2eeOwner(config: restored.config, identity: restored.identity)
            return e2eeRuntime.acceptsRestoredOwner(owner)
        }) else { return }
        // An app that adds `appGroup` in an update has its token only in the Keychain so far.
        credentialsMirror.resume()
        credentialsMirror.update(from: restored.token)
        deliveryReportIdentity = (KeychainAuthStorage.accountKey(for: restored.config), restored.identity,
                                  restored.config.region.pushReportBaseURL)
        restoredReportAuth = (restored.authDataSource, restored.config.region)
        activateE2ee(config: restored.config, identity: restored.identity)
        setOtpSession(config: restored.config, auth: restored.authDataSource) { [counter = identityChangeCounter] in
            counter.withLock { $0 } == generation
        }
    }

    // MARK: - Private

    /// Installs the in-app UI as the presenter unless the host replaced it.
    @MainActor
    private func installInAppPresenterIfNeeded() {
        guard inAppPresenterBox.isDefault else { return }
        inAppPresenter = InAppMessageController.shared // IN-APP WIRING
    }

    @MainActor
    private func registerForRemoteNotificationIfNeeded() {
        if !UIApplication.shared.isRegisteredForRemoteNotifications {
            UIApplication.shared.registerForRemoteNotifications()
        }
    }

    @MainActor
    private func setPushRepositoryIfPossible() {
        guard options?.environment != .off, !retiringSubscriptions,
              subscriptionIdentityGeneration == identityChangeCounter.withLock({ $0 }),
              let authDataSource, authDataSource.isLoggedIn, let config,
              deliveryReportIdentity?.account == KeychainAuthStorage.accountKey(for: config),
              identityRegion?.withoutRelayURL == config.region.withoutRelayURL else {
            return
        }
        Logger.verbose("--------- SET PUSH REPOSITORY")
        pushNotificationHandler.pushRepository = pushRepositoryFactory(config.region, authDataSource, metadata)
    }

    private func startPushRelay(config: SinchSDKConfig.AppConfig, auth: AuthModel, identityChange: Int) {
        guard let authDataSource else { return }
        runOnMain { [self] in
            guard identityChangeCounter.withLock({ $0 }) == identityChange else {
                Logger.verbose("push relay not started: identity changed in the meantime")
                return
            }
            pushSocketManager.start(config: config, auth: auth, authDataSource: authDataSource)
        }
    }

    /// Keeps the config and the token for a launch in the background, and for the Notification Service Extension. A
    /// completion that arrives after `removeIdentity` or another `setIdentity` writes nothing: it would bring back the
    /// session that was logged out.
    func persistIdentity(config: SinchSDKConfig.AppConfig, token: AuthModel, mirror: ReportCredentialsMirror,
                         identityChange: Int) {
        runOnMain { [self] in
            guard identityChangeCounter.withLock({ $0 }) == identityChange else {
                Logger.verbose("identity not stored: it changed in the meantime")
                return
            }
            storedAppConfigStore.save(config)
            // After a `removeIdentity` the mirror ignores updates until it is resumed.
            mirror.resume()
            // A cached token is not saved again, so the mirror is written here as well.
            mirror.update(from: token)
        }
    }

    @MainActor
    private func storedDeliveryReportOwner() -> String? {
        guard let config = storedAppConfigStore.load(),
              let token = deliveryReportAuthStorage(config).read(),
              token.clientID == config.clientID, token.projectID == config.projectID, token.configID == config.configID,
              token.region.withoutRelayURL == config.region.withoutRelayURL else { return nil }
        return Self.e2eeOwner(config: config, identity: token.sinchIdentity)
    }

    @MainActor
    private func startDeliveryReports(config: SinchSDKConfig.AppConfig, auth: AuthDataSource, identity: SinchSDKIdentity,
                                      previousOwner: String?, onQueueBound: @escaping @Sendable (Bool) -> Void) {
        let owner = Self.e2eeOwner(config: config, identity: identity)
        let acceptsLegacyQueue = previousOwner == owner
        deliveryReporter.setSession(authDataSource: auth,
                                    client: deliveryReportClientFactory(config.region),
                                    reportBaseURL: config.region.pushReportBaseURL,
                                    owner: owner, acceptsLegacyQueue: acceptsLegacyQueue, onQueueBound: onQueueBound)
    }

    @MainActor
    func setRelayOtpIntakeEnabled(_ enabled: Bool) {
        _pushSocketManager?.setOtpIntakeEnabled(enabled)
    }

    @MainActor
    func stopPushRelayIfIdentityChanges(config: SinchSDKConfig.AppConfig, identity: SinchSDKIdentity) {
        stopPushRelayIfIdentityChanges(config: config, identity: identity, previousOwner: storedDeliveryReportOwner())
    }

    @MainActor
    private func stopPushRelayIfIdentityChanges(config: SinchSDKConfig.AppConfig, identity: SinchSDKIdentity,
                                                previousOwner: String?) {
        restoringPreviousIdentity = false
        _pushSocketManager?.identityWillChange(config: config, identity: identity)
        let current = (account: KeychainAuthStorage.accountKey(for: config),
                       identity: DefaultAuthDataSource.storageKey(for: identity),
                       reportBaseURL: config.region.pushReportBaseURL)
        let previous = deliveryReportIdentity
        let owner = Self.e2eeOwner(config: config, identity: current.identity)
        let e2eeOwnerChanged = e2eeRuntime.hasStoredOwner && !e2eeRuntime.ownsState(for: owner)
        e2eeReportContext.withLock { $0 = nil }
        _ = e2eeRuntime.bindOwner(owner, activate: false)
        deliveryReportIdentity = current
        let storedEndpointChanged = storedAppConfigStore.load().map {
            $0.region.pushReportBaseURL != current.reportBaseURL
        } ?? false
        if previous.map({ $0 != current }) == true || e2eeOwnerChanged || storedEndpointChanged
            || previousOwner.map({ $0 != owner }) == true {
            restoredReportAuth = nil
            deliveryReporter.endSession()
            _ = reportUploaders.container.takePendingDeliveries()
            credentialsMirror.clear()
            retireOtpSession()
            InAppMessageController.shared.dismissAll()
        } else if let session = otpSession, session.client.baseURL != DefaultPushAPIClient.baseURL(region: config.region) {
            retireOtpSession()
        }
    }

    @MainActor
    private func stopPushRelay() {
        restoringPreviousIdentity = false
        _pushSocketManager?.stop()
        e2eeReportContext.withLock { $0 = nil }
        storedAppConfigStore.clear()
        e2eeRuntime.retireOwner()
        deliveryReporter.endSession()
        _ = reportUploaders.container.takePendingDeliveries()
        deliveryReportIdentity = nil
        credentialsMirror.clear()
        retireOtpSession()
        InAppMessageController.shared.dismissAll()
    }

    /// Runs `work` on the main actor, synchronously when already on the main thread.
    private func runOnMain(_ work: @escaping @MainActor @Sendable () -> Void) {
        if Thread.isMainThread {
            MainActor.assumeIsolated { work() }
        } else {
            DispatchQueue.main.async { MainActor.assumeIsolated { work() } }
        }
    }
}

// MARK: - Spi types

/// The token and identity state of the SDK, for the chat SDK.
@_spi(SinchChat)
public final class PushTokenProvider: @unchecked Sendable {
    private let current: @Sendable () -> AuthDataSource?

    init(current: @escaping @Sendable () -> AuthDataSource?) {
        self.current = current
    }

    /// Whether a stored identity exists.
    public var isLoggedIn: Bool { current()?.isLoggedIn ?? false }

    /// The hash of the stored identity, used as the key of the subscription records.
    public var identityHashValue: String? { current()?.identityHashValue }

    /// The config id of the latest identity.
    public var configID: String { current()?.currentConfigID ?? "" }

    /// The stored token.
    public var currentAuthorization: AuthModel? { current()?.currentAuthorization }

    /// The access token used to authenticate outbound RPCs.
    public func currentAccessToken() throws -> String {
        guard let dataSource = current() else { throw AuthDataSourceError.notLoggedIn }
        return try dataSource.currentAccessToken()
    }

    /// Re-issues the access token of the stored identity, bypassing the cache, and stores it.
    public func refreshToken() async throws -> AuthModel {
        guard let dataSource = current() else { throw AuthDataSourceError.notLoggedIn }
        return try await dataSource.refreshToken()
    }

    /// Deletes the stored token.
    public func deleteToken() {
        current()?.deleteToken()
    }
}

// MARK: - Options

public struct SinchPushInitializeOptions: Sendable {
    /// The APNs environment.
    public var environment: SinchPushEnvironment
    /// The App Group the app shares with its Notification Service Extension. Set it to let the extension report
    /// the delivery of a push (see `Documentation/NotificationServiceExtension.md`): the SDK then copies the access
    /// token and the push API URL, never the identity secret, into the group's container. `nil` (the default)
    /// shares nothing.
    public var appGroup: String?

    /// Opt in to sealed pushes opened by a Notification Service Extension sharing `appGroup` on iOS 17 or later.
    public var notificationExtensionConfigured: Bool
    /// Opt in to opening sealed pushes in the app on iOS 17 or later. A configured extension takes precedence.
    public var e2eeWithoutNotificationExtension: Bool

    public static let standard = SinchPushInitializeOptions(environment: .prod)

    public init(environment: SinchPushEnvironment = .prod, appGroup: String? = nil) {
        self.init(environment: environment, appGroup: appGroup,
                  notificationExtensionConfigured: false, e2eeWithoutNotificationExtension: false)
    }

    public init(environment: SinchPushEnvironment = .prod, appGroup: String? = nil,
                notificationExtensionConfigured: Bool,
                e2eeWithoutNotificationExtension: Bool = false) {
        self.environment = environment
        self.appGroup = appGroup
        self.notificationExtensionConfigured = notificationExtensionConfigured
        self.e2eeWithoutNotificationExtension = e2eeWithoutNotificationExtension
    }

    public init(environment: SinchPushEnvironment = .prod, appGroup: String? = nil,
                e2eeWithoutNotificationExtension: Bool) {
        self.init(environment: environment, appGroup: appGroup, notificationExtensionConfigured: false,
                  e2eeWithoutNotificationExtension: e2eeWithoutNotificationExtension)
    }
}

public enum SinchPushEnvironment: Sendable {
    /// Production APNs and the production backends.
    case prod
    /// Sandbox APNs.
    case sandbox
    /// No remote notifications: nothing is registered or subscribed.
    case off
}
