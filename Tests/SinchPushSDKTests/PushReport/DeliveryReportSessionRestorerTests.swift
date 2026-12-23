import SinchPushSDKNotificationExtension
import XCTest
import UserNotifications

@testable import SinchPushSDK

final class DeliveryReportSessionRestorerTests: XCTestCase {

    private var defaults: UserDefaults!
    private var configStore: StoredAppConfigStore!
    private var storage: InMemoryAuthStorage!
    private var outbox: DeliveryReportOutbox!
    private var sender: FakeDeliveryReportSender!
    private var tokens: SessionTokenRecorder!
    private var reporter: DeliveryReporter!

    private let config = SinchSDKConfig.AppConfig(clientID: "client", projectID: "project", configID: "config",
                                                  region: .EU1, locale: Locale(identifier: "en_US"))

    override func setUp() {
        super.setUp()
        let suite = "com.sinch.chatsdk.tests.restorer.\(UUID().uuidString)"
        defaults = UserDefaults(suiteName: suite)
        addTeardownBlock { UserDefaults.standard.removePersistentDomain(forName: suite) }
        configStore = StoredAppConfigStore(defaults: defaults)
        storage = InMemoryAuthStorage()
        outbox = DeliveryReportOutbox(store: FakeDeliveryReportStore())
        sender = FakeDeliveryReportSender()
        tokens = SessionTokenRecorder()
        let sender = sender!
        let tokens = tokens!
        // A reporter that has no session until the restorer gives it one.
        reporter = DeliveryReporter(
            outbox: outbox,
            dependencies: DeliveryReporter.Dependencies(
                scheduler: SerialManualScheduler(),
                random: ScriptedRandomSource(fixed: 0.5),
                makeSender: { authDataSource, _ in
                    tokens.record((try? authDataSource.currentAccessToken()) ?? "none")
                    return sender
                },
                isApplicationActive: { false },
                isNotificationServiceExtension: { false },
                notificationCenter: NotificationCenter()))
    }

    private func queueDelivery() {
        outbox.enqueue(messageID: "m-0", subscriberID: "s-1", enqueuedAtMs: 1_770_000_000_000)
    }

    private func restorer() -> DeliveryReportSessionRestorer {
        DeliveryReportSessionRestorer(configStore: configStore,
                                      authStorage: { [storage] _ in storage! },
                                      pushClient: { _ in StubPushAPIClient() })
    }

    private func storeToken(_ accessToken: String, identity: SinchSDKIdentity = .selfSigned(userId: "u", secret: "h")) {
        storage.save(AuthModel(accessToken: accessToken, sinchIdentity: identity, clientID: "client",
                               projectID: "project", configID: "config", region: .EU1))
    }

    func testTheSessionIsRestoredFromTheStoredConfigAndTheKeychainToken() async {
        configStore.save(config)
        storeToken("stored-token")

        let restored = restorer().restore(into: reporter)
        queueDelivery()
        await reporter.flushForBackgroundWake(deadline: .seconds(5), callTimeout: .seconds(5))

        XCTAssertEqual(restored?.config, config)
        XCTAssertEqual(restored?.identity, .selfSigned(userId: "u", secret: "h"))
        XCTAssertEqual(tokens.accessTokens, ["stored-token"])
        XCTAssertEqual(sender.batches.map { $0.map(\.messageID) }, [["m-0"]])
        XCTAssertEqual(outbox.count, 0)
    }

    func testNothingIsRestoredWithoutAStoredConfig() async {
        storeToken("stored-token")

        let restored = restorer().restore(into: reporter)
        queueDelivery()
        await reporter.flushForBackgroundWake(deadline: .seconds(5), callTimeout: .seconds(5))

        XCTAssertNil(restored)
        XCTAssertTrue(sender.batches.isEmpty)
        XCTAssertEqual(outbox.count, 1)
    }

    func testNothingIsRestoredWithoutAToken() async {
        configStore.save(config)

        let restored = restorer().restore(into: reporter)
        queueDelivery()
        await reporter.flushForBackgroundWake(deadline: .seconds(5), callTimeout: .seconds(5))

        XCTAssertNil(restored)
        XCTAssertTrue(sender.batches.isEmpty)
    }

    func testAnAnonymousIdentityIsRestoredToo() {
        configStore.save(config)
        storeToken("anonymous-token", identity: .anonymous)

        XCTAssertEqual(restorer().restore(into: reporter)?.identity, .anonymous)
    }

    func testTheStoredConfigRoundTripsAndClears() throws {
        let custom = SinchSDKConfig.AppConfig(
            clientID: "c", projectID: "p", configID: "k",
            region: .custom(host: "chat.example", pushAPIHost: "push.example", port: 8443, isSecure: false,
                            relayURL: URL(string: "ws://relay.example/ws")),
            locale: Locale(identifier: "pl_PL"), relay: .disabled, allowInsecureRelay: true)
        XCTAssertNil(configStore.load())

        configStore.save(custom)
        XCTAssertEqual(configStore.load(), custom)

        configStore.clear()
        XCTAssertNil(configStore.load())
    }

    @MainActor
    func testRemoveIdentityClearsTheStoredConfig() {
        let sdk = SinchPushSDK()
        sdk.storedAppConfigStore = configStore
        configStore.save(config)
        let finished = expectation(description: "removeIdentity completes")

        sdk.removeIdentity { _ in finished.fulfill() }

        wait(for: [finished], timeout: 5)
        XCTAssertNil(configStore.load())
    }
}

/// The restored session in an isolated SDK, including what happens to queued work across identity changes.
@MainActor
final class RestoredDeliveryReportIdentityTests: XCTestCase {

    private var sdk: SinchPushSDK!
    private var rig: DeliveryReporterRig!
    private var storage: InMemoryAuthStorage!
    private var configStore: StoredAppConfigStore!
    private var container: ReportContainer!

    private let config = SinchSDKConfig.AppConfig(
        clientID: "client", projectID: "project", configID: "config",
        region: .EU1, locale: Locale(identifier: "en_US"))

    override func setUp() {
        super.setUp()
        let directory = FileManager.default.temporaryDirectory.appendingPathComponent("sdk-\(UUID().uuidString)")
        addTeardownBlock { try? FileManager.default.removeItem(at: directory) }
        container = ReportContainer(appGroup: "group.test", directory: directory)
        let uploaders = ReportUploaders(container: container, makeUploader: {
            BackgroundReportUploader(identifier: $0, container: $1, makeSession: { _ in NoopUploadSession() })
        })
        let suite = "com.sinch.chatsdk.tests.restoredIdentity.\(UUID().uuidString)"
        addTeardownBlock { UserDefaults.standard.removePersistentDomain(forName: suite) }
        configStore = StoredAppConfigStore(defaults: UserDefaults(suiteName: suite)!)
        storage = InMemoryAuthStorage()
        rig = DeliveryReporterRig()
        rig.reporter.endSession()
        let reporter = rig.reporter
        let storage = storage!
        sdk = SinchPushSDK(makeDeliveryReporter: { _ in reporter }, reportUploaders: uploaders)
        sdk.storedAppConfigStore = configStore
        sdk.deliveryReportClientFactory = { _ in StubPushAPIClient() }
        sdk.deliveryReportAuthStorage = { _ in storage }
    }

    private func installRetirementQueue() -> RetiredPushSubscriptions {
        let bytes = SharedBox<Data?>(nil)
        let queue = RetiredPushSubscriptions(load: { bytes.value }, save: { bytes.value = $0; return true })
        sdk.retiredSubscriptions = queue
        return queue
    }

    private func prepareSwitch(result: Result<AuthModel, AuthRepositoryError>) {
        let storage = storage!
        let repository = StubAuthRepository(config: config, result: result)
        let relay = RelayTestHarness()
        sdk.identityAuthStorage = { _ in storage }
        sdk.authRepositoryFactory = { _, _ in repository }
        sdk.pushSocketManagerFactory = { relay.manager }
        sdk.otpCoordinator.isEnabled = false
    }

    func testColdSwitchUnsubscribesThePreviousOwnerAndBothDeviceTokens() async throws {
        storeSignedIn(userId: "a")
        let queue = installRetirementQueue()
        let old = try XCTUnwrap(storage.read())
        let next = AuthModel(accessToken: "b-token", sinchIdentity: .selfSigned(userId: "b", secret: "h"),
                             clientID: "client", projectID: "project", configID: "config", region: .EU1)
        prepareSwitch(result: .success(next))
        let defaults = UserDefaults.standard
        let keys = ["sinch_device_token", "sinch_sent_token_dictionary", "sinch_sent_subscription_fingerprint_dictionary"]
        let originals = keys.map { defaults.object(forKey: $0) }
        defer { for (key, value) in zip(keys, originals) { defaults.set(value, forKey: key) } }
        defaults.set("new-device-token", forKey: keys[0])
        PushDeviceTokenCoordinator().recordSubscription(token: "old-device-token", deviceInfo: nil,
                                                        for: try XCTUnwrap(old.identityHash))
        let repository = RecordingSubscribeRepository()
        let authorizations = SharedBox<[String]>([])
        sdk.pushRepositoryFactory = { _, source, _ in
            if let access = source.currentAuthorization?.accessToken { authorizations.value += [access] }
            return repository
        }

        try await sdk.setIdentity(config: config, identity: next.sinchIdentity)
        await waitUntil { (try? queue.entries().isEmpty) == true && repository.unsubscribed.count == 2 }

        XCTAssertEqual(Set(repository.unsubscribed), ["old-device-token", "new-device-token"])
        XCTAssertEqual(authorizations.value.first, old.accessToken)
        XCTAssertEqual(storage.read()?.accessToken, next.accessToken)
    }

    func testFailedSwitchKeepsThePreviousOwnerAndCreatesNoCleanup() async throws {
        storeSignedIn(userId: "a")
        let queue = installRetirementQueue()
        prepareSwitch(result: .failure(.cannotEstablishConnection))
        let repository = RecordingSubscribeRepository()
        sdk.pushRepositoryFactory = { _, _, _ in repository }

        do {
            try await sdk.setIdentity(config: config, identity: .selfSigned(userId: "b", secret: "h"))
            XCTFail("Expected authentication to fail")
        } catch { }
        XCTAssertTrue(try queue.entries().isEmpty)
        XCTAssertTrue(repository.unsubscribed.isEmpty)
        XCTAssertEqual(storage.read()?.accessToken, "stored-token")
    }

    func testFailedCleanupIsRetriedWithTheRetiredAuthorization() async throws {
        storeSignedIn(userId: "a")
        let bytes = SharedBox<Data?>(nil)
        let queue = RetiredPushSubscriptions(load: { bytes.value }, save: { data in
            bytes.value = data
            return true
        })
        sdk.retiredSubscriptions = queue
        let next = AuthModel(accessToken: "b-token", sinchIdentity: .selfSigned(userId: "b", secret: "h"),
                             clientID: "client", projectID: "project", configID: "config", region: .EU1)
        prepareSwitch(result: .success(next))
        let defaults = UserDefaults.standard
        let key = "sinch_device_token"
        let original = defaults.object(forKey: key)
        defaults.set("device-token", forKey: key)
        defer { defaults.set(original, forKey: key) }
        let repo = RecordingSubscribeRepository()
        repo.unsubscribeResult = .failure(GrpcWebError.transport(description: "offline"))
        let authorizations = SharedBox<[String]>([])
        sdk.pushRepositoryFactory = { _, source, _ in
            if let access = source.currentAuthorization?.accessToken { authorizations.value += [access] }
            return repo
        }
        try await sdk.setIdentity(config: config, identity: next.sinchIdentity)
        await waitUntil { repo.unsubscribed.count == 1 }
        let reopened = RetiredPushSubscriptions(load: { bytes.value }, save: { data in
            bytes.value = data
            return true
        })
        XCTAssertEqual(try reopened.entries().first?.authorization.accessToken, "stored-token")
        XCTAssertEqual(storage.read()?.accessToken, "b-token")
        sdk.retiredSubscriptions = reopened
        repo.unsubscribeResult = .success(())
        sdk.retryRetiredSubscriptions()
        await waitUntil { (try? reopened.entries().isEmpty) == true }
        XCTAssertEqual(repo.unsubscribed, ["device-token", "device-token"])
        XCTAssertEqual(authorizations.value.filter { $0 == "stored-token" }.count, 2)
    }

    func testRetrySkipsThePreviousOwnerAfterTheySignBackIn() async throws {
        storeSignedIn(userId: "a")
        let active = try XCTUnwrap(storage.read())
        let queue = installRetirementQueue()
        XCTAssertTrue(queue.enqueue(active, tokens: ["a-device"]))
        let b = AuthModel(accessToken: "b-token", sinchIdentity: .selfSigned(userId: "b", secret: "h"),
                          clientID: "client", projectID: "project", configID: "config", region: .EU1)
        XCTAssertTrue(queue.enqueue(b, tokens: ["b-device"]))
        let repo = RecordingSubscribeRepository()
        sdk.pushRepositoryFactory = { _, _, _ in repo }
        sdk.retryRetiredSubscriptions()
        await waitUntil { (try? queue.entries().count) == 1 }
        XCTAssertEqual(repo.unsubscribed, ["b-device"])
        XCTAssertEqual(try queue.entries().first?.authorization.accessToken, active.accessToken)
    }

    private func storeSignedIn(userId: String = "u") {
        configStore.save(config)
        storage.save(AuthModel(accessToken: "stored-token", sinchIdentity: .selfSigned(userId: userId, secret: "h"),
                               clientID: "client", projectID: "project", configID: "config", region: .EU1))
    }

    /// The identity check of `setIdentity`, for a config of the same account.
    private func changeIdentity(userId: String, locale: String = "en_US",
                                relay: SinchSDKConfig.RelayOption = .enabled) {
        let changed = SinchSDKConfig.AppConfig(clientID: "client", projectID: "project", configID: "config",
                                               region: config.region, locale: Locale(identifier: locale), relay: relay)
        sdk.stopPushRelayIfIdentityChanges(config: changed, identity: .selfSigned(userId: userId, secret: "h"))
    }

    func testTheSameUserWithAnotherLocaleOrRelayKeepsTheOutboxOfTheRestoredSession() async {
        storeSignedIn()
        sdk.restoreDeliveryReportSession()
        rig.queue(2)

        changeIdentity(userId: "u", locale: "pl_PL", relay: .disabled)
        await rig.reporter.flush().value

        XCTAssertEqual(rig.sender.batches.flatMap { $0.map(\.messageID) }, ["m-0", "m-1"], "restored, then sent")
        XCTAssertEqual(rig.outbox.count, 0)
    }

    func testAnotherUserClearsTheOutboxOfTheRestoredSession() {
        storeSignedIn()
        sdk.restoreDeliveryReportSession()
        rig.queue(2)

        changeIdentity(userId: "someone-else")

        XCTAssertEqual(rig.outbox.count, 0)
    }

    func testColdIdentitySwitchDoesNotClaimThePreviousUsersUnownedQueue() async throws {
        storeSignedIn()
        rig.queue(1)
        XCTAssertNil(rig.store.loadSnapshot()?.owner)
        let replacement = AuthModel(accessToken: "replacement", sinchIdentity: .selfSigned(userId: "b", secret: "h"),
                                    clientID: "client", projectID: "project", configID: "config", region: .EU1)
        let repository = StubAuthRepository(config: config, result: .success(replacement))
        let relay = RelayTestHarness()
        let storage = try XCTUnwrap(storage)
        sdk.identityAuthStorage = { _ in storage }
        sdk.authRepositoryFactory = { _, _ in repository }
        sdk.pushSocketManagerFactory = { relay.manager }
        sdk.otpCoordinator.isEnabled = false

        try await sdk.setIdentity(config: config, identity: replacement.sinchIdentity)
        await rig.reporter.flush().value

        XCTAssertEqual(storage.read()?.sinchIdentity, replacement.sinchIdentity)
        XCTAssertEqual(rig.store.loadSnapshot()?.owner, SinchPushSDK.e2eeOwner(config: config, identity: replacement.sinchIdentity))
        XCTAssertTrue(rig.sender.batches.isEmpty, "The old user's queue must never be sent as the replacement user")
        XCTAssertTrue(rig.outbox.isEmpty)
    }

    func testColdIdentitySwitchKeepsDurablePriorAuthorizationWhenOutboxBindingFails() async throws {
        storeSignedIn()
        rig.queue(1)
        rig.store.permitsSave = false
        let replacement = AuthModel(accessToken: "replacement", sinchIdentity: .selfSigned(userId: "b", secret: "h"),
                                    clientID: "client", projectID: "project", configID: "config", region: .EU1)
        let repository = StubAuthRepository(config: config, result: .success(replacement))
        let relay = RelayTestHarness()
        let storage = try XCTUnwrap(storage)
        sdk.identityAuthStorage = { _ in storage }
        sdk.authRepositoryFactory = { _, _ in repository }
        sdk.pushSocketManagerFactory = { relay.manager }
        sdk.otpCoordinator.isEnabled = false

        try await sdk.setIdentity(config: config, identity: replacement.sinchIdentity)

        XCTAssertEqual(sdk.authDataSource?.currentAuthorization?.sinchIdentity, replacement.sinchIdentity)
        XCTAssertEqual(storage.read()?.sinchIdentity, .selfSigned(userId: "u", secret: "h"))
        XCTAssertNil(rig.store.loadSnapshot()?.owner)
        XCTAssertEqual(rig.store.stored.map(\.messageID), ["m-0"])
        XCTAssertTrue(rig.sender.batches.isEmpty)
    }

    private func initialize() {
        sdk.initialize(options: SinchPushInitializeOptions(environment: .off, appGroup: "group.test"))
    }

    private var token: AuthModel {
        AuthModel(accessToken: "fresh-token", sinchIdentity: .selfSigned(userId: "u", secret: "h"),
                  clientID: "client", projectID: "project", configID: "config", region: .EU1)
    }

    private var mirroredCredentials: SharedReportCredentials? { SharedReportCredentialsStore(container: container).read() }

    func testAColdOtpTapCannotRestoreADifferentConfiguredAccount() async throws {
        let relay = RelayTestHarness()
        sdk.pushSocketManagerFactory = { relay.manager }
        let stored = makeAppConfig(region: regionWithoutARelayHost())
        seedOtpSession(for: stored)
        let accountB = SinchSDKConfig.AppConfig(clientID: "another-client", projectID: stored.projectID,
                                                 configID: stored.configID, region: stored.region)
        sdk.isApplicationInBackground = { false }
        sdk.initialize(config: accountB, options: .init(environment: .off))
        let push = try XCTUnwrap(sdk.push as? DefaultSinchPush)

        let payload = ["owner": "sinch", "sinch.push.kind": "otp", "sinch.push.message_id": "m-a",
                       "sinch.push.subscriber_id": "subscriber-a"]
        XCTAssertTrue(push.handleResponse(userInfo: payload, requestIdentifier: "cold-apns",
                                          actionIdentifier: UNNotificationDefaultActionIdentifier))
        let coordinator = sdk.otpCoordinator
        await waitUntil { coordinator.waitingHints == [OtpWaitingHint(messageId: "m-a", trigger: .tap, demo: nil)] }
        XCTAssertNil(sdk.otpSession, "the tap must not bind the stored account")
        XCTAssertNil(sdk.otpCoordinator.lastOwner)
        XCTAssertNil(mirroredCredentials)
    }

    func testChangingOnlyThePushEndpointRetiresOtpBeforeLoginCompletes() throws {
        let before = makeAppConfig(region: .custom(host: "chat.example.test", pushAPIHost: "old-push.example.test",
                                                   port: nil, isSecure: true))
        let after = makeAppConfig(region: .custom(host: "chat.example.test", pushAPIHost: "new-push.example.test",
                                                  port: nil, isSecure: true))
        let token = seedOtpSession(for: before)
        sdk.otpCoordinator.isEnabled = false
        sdk.restoreDeliveryReportSession()
        let oldSession = try XCTUnwrap(sdk.otpSession)
        XCTAssertEqual(KeychainAuthStorage.accountKey(for: before), KeychainAuthStorage.accountKey(for: after))

        sdk.stopPushRelayIfIdentityChanges(config: after, identity: token.sinchIdentity)

        XCTAssertNil(sdk.otpSession)
        XCTAssertFalse(oldSession.isCurrent())
    }

    func testLogoutUnsubscribesTheColdRestoredSourceInItsRegionAndDeletesItsToken() async throws {
        let stored = makeAppConfig(region: .US1)
        let token = seedOtpSession(for: stored)
        sdk.otpCoordinator.isEnabled = false
        sdk.restoreDeliveryReportSession()
        let source = try XCTUnwrap(sdk.otpSession?.authDataSource)
        let repository = RecordingSubscribeRepository()
        let seen = SharedBox<(Region, String?)?>(nil)
        sdk.pushRepositoryFactory = { region, source, _ in
            seen.value = (region, source.currentAuthorization?.accessToken)
            return repository
        }
        let defaults = UserDefaults.standard
        let key = "sinch_device_token"
        let previous = defaults.object(forKey: key)
        defaults.set("cold-device-token", forKey: key)
        defer { defaults.set(previous, forKey: key) }

        try await sdk.removeIdentity()

        XCTAssertEqual(seen.value?.0, .US1)
        XCTAssertEqual(seen.value?.1, token.accessToken)
        XCTAssertEqual(repository.unsubscribed, ["cold-device-token"])
        XCTAssertNil(source.currentAuthorization)
        XCTAssertNil(storage.read())
        XCTAssertNil(configStore.load())
        XCTAssertNil(sdk.otpSession)
    }

    func testOffMainLogoutRetiresOtpAndRelayBeforeAnImmediateSameOwnerLogin() async throws {
        let stored = SinchSDKConfig.AppConfig(clientID: "test-\(UUID().uuidString)", projectID: "project",
                                              configID: "config", region: relayRegion())
        let token = seedOtpSession(for: stored)
        let storage = try XCTUnwrap(storage)
        sdk.identityAuthStorage = { _ in storage }
        let relay = RelayTestHarness(owner: try XCTUnwrap(token.otpOwnerKey))
        sdk.pushSocketManagerFactory = { relay.manager }
        sdk.otpCoordinator.isEnabled = false
        sdk.restoreDeliveryReportSession()
        let oldSession = try XCTUnwrap(sdk.otpSession)
        sdk.pushSocketManager.start(config: stored, auth: token, authDataSource: oldSession.authDataSource)
        let coordinator = sdk.otpCoordinator
        let job = OtpCoordinator.Job(messageId: "queued-answer", result: OtpResult.approved,
                                     expiresAt: Date().addingTimeInterval(30), epoch: coordinator.epoch)
        let timer = FakeOtpTimer.Token(seconds: 2) {}
        job.timer = timer
        coordinator.jobs.append(job)

        let unsubscribe = HeldLogoutRepository()
        sdk.pushRepositoryFactory = { _, _, _ in unsubscribe }
        let replacement = AuthModel(accessToken: makeJWT(["uuid": "u", "appId": "a", "jti": "replacement"]),
                                    sinchIdentity: token.sinchIdentity, clientID: stored.clientID,
                                    projectID: stored.projectID, configID: stored.configID, region: stored.region)
        let authRepository = StubAuthRepository(config: stored, result: .success(replacement))
        let loginStarted = SharedBox(false)
        sdk.authRepositoryFactory = { _, _ in
            XCTAssertNil(storage.read(), "the retiring token is deleted before login starts")
            loginStarted.value = true
            return authRepository
        }
        let defaults = UserDefaults.standard
        let key = "sinch_device_token"
        let previous = defaults.object(forKey: key)
        defaults.set("same-owner-device-token", forKey: key)
        defer { defaults.set(previous, forKey: key) }

        let logoutEnqueued = DispatchSemaphore(value: 0)
        let sdk = try XCTUnwrap(sdk)
        DispatchQueue.global().async {
            sdk.removeIdentity(nil)
            logoutEnqueued.signal()
        }
        XCTAssertEqual(logoutEnqueued.wait(timeout: .now() + 2), .success)

        let loggedIn = expectation(description: "the replacement login succeeds")
        sdk.setIdentity(with: stored, identity: token.sinchIdentity) { result in
            if case .failure(let error) = result { XCTFail("login failed: \(error)") }
            loggedIn.fulfill()
        }

        XCTAssertFalse(loginStarted.value, "login waits for the retiring unsubscribe")
        XCTAssertEqual(storage.read()?.accessToken, token.accessToken, "unsubscribe still has its token")
        XCTAssertNil(sdk.otpSession)
        XCTAssertFalse(oldSession.isCurrent())
        XCTAssertTrue(timer.cancelled)
        XCTAssertTrue(coordinator.jobs.isEmpty)
        XCTAssertEqual(relay.manager.state.disabledReason, "identity removed")
        let finish = try XCTUnwrap(unsubscribe.completion.value)
        finish(.success(()))
        await fulfillment(of: [loggedIn], timeout: 5)

        XCTAssertTrue(loginStarted.value)
        XCTAssertEqual(storage.read()?.accessToken, replacement.accessToken)
        let newSession = try XCTUnwrap(sdk.otpSession)
        XCTAssertEqual(newSession.ownerKey, oldSession.ownerKey)
        XCTAssertEqual(try newSession.authDataSource.currentAccessToken(), replacement.accessToken)
        XCTAssertTrue(newSession.isCurrent())
        XCTAssertFalse(oldSession.isCurrent())
    }

    @discardableResult
    private func seedOtpSession(for config: SinchSDKConfig.AppConfig) -> AuthModel {
        let token = AuthModel(accessToken: makeJWT(["uuid": "u", "appId": "a"]),
                              sinchIdentity: .selfSigned(userId: "u", secret: "h"),
                              clientID: config.clientID, projectID: config.projectID,
                              configID: config.configID, region: config.region)
        configStore.save(config)
        storage.save(token)
        return token
    }

    func testInitializeDoesNotRestoreTheSessionOfAForegroundLaunch() async {
        storeSignedIn()
        sdk.isApplicationInBackground = { false }
        initialize()
        rig.queue(1)

        await rig.reporter.flush().value

        XCTAssertTrue(rig.sender.batches.isEmpty, "a foreground launch reaches setIdentity")
    }

    func testInitializeRestoresTheSessionOfABackgroundLaunch() async {
        storeSignedIn()
        sdk.isApplicationInBackground = { true }
        initialize()
        rig.queue(1)

        await rig.reporter.flush().value

        XCTAssertEqual(rig.sender.batches.count, 1)
    }

    func testTheBackgroundWakeRestoresTheSessionAForegroundInitializeLeftOut() async {
        storeSignedIn()
        sdk.isApplicationInBackground = { false }
        initialize()
        rig.queue(1)

        await sdk.restoreDeliveryReportSessionIfMissing()
        await rig.reporter.flush().value

        XCTAssertEqual(rig.sender.batches.count, 1)
    }

    func testInitializeQueuesTheDeliveriesTheExtensionCouldNotUpload() {
        rig.pendingDeliveries = [ReportedDelivery(messageID: "e-1", subscriberID: "s-1")]
        sdk.isApplicationInBackground = { false }

        initialize()

        XCTAssertEqual(rig.outbox.count, 1)
    }

    func testAStaleSetIdentityCompletionStoresNothingAfterRemoveIdentity() {
        let change = sdk.identityChangeCounter.withLock { $0 }
        let removed = expectation(description: "removeIdentity completes")
        sdk.removeIdentity { _ in removed.fulfill() }
        wait(for: [removed], timeout: 5)

        sdk.persistIdentity(config: config, token: token, mirror: ReportCredentialsMirror(container: container),
                            identityChange: change)

        XCTAssertNil(configStore.load(), "the logged-out session is not resurrected")
        XCTAssertNil(mirroredCredentials)
    }

    func testAStaleSetIdentityCompletionStoresNothingAfterANewerSetIdentity() {
        let change = sdk.identityChangeCounter.withLock { $0 }
        sdk.identityChangeCounter.withLock { $0 += 1 }

        sdk.persistIdentity(config: config, token: token, mirror: ReportCredentialsMirror(container: container),
                            identityChange: change)

        XCTAssertNil(configStore.load())
        XCTAssertNil(mirroredCredentials)
    }

    func testTheCurrentSetIdentityStoresTheConfigAndResumesTheMirrorAfterARemoveIdentity() {
        let removed = expectation(description: "removeIdentity completes")
        sdk.removeIdentity { _ in removed.fulfill() }
        wait(for: [removed], timeout: 5)
        let change = sdk.identityChangeCounter.withLock { $0 }

        sdk.persistIdentity(config: config, token: token, mirror: ReportCredentialsMirror(container: container),
                            identityChange: change)

        XCTAssertEqual(configStore.load(), config)
        XCTAssertEqual(mirroredCredentials?.accessToken, "fresh-token", "the mirror takes updates again")
    }

    // MARK: - Late calls of a replaced identity

    private func mirroringStorage(isCurrent: @escaping @Sendable () -> Bool) -> MirroringAuthStorage {
        MirroringAuthStorage(base: InMemoryAuthStorage(), mirror: ReportCredentialsMirror(container: container),
                             isCurrent: isCurrent)
    }

    func testTheDeleteTokenOfARemovedIdentityDoesNotClearTheMirrorOfTheNext() {
        let counter = sdk.identityChangeCounter
        let before = counter.withLock { $0 }
        let oldStorage = mirroringStorage(isCurrent: { counter.withLock { $0 } == before })
        let removed = expectation(description: "removeIdentity completes")
        sdk.removeIdentity { _ in removed.fulfill() }
        wait(for: [removed], timeout: 5)
        let change = counter.withLock { $0 }
        sdk.persistIdentity(config: config, token: token, mirror: ReportCredentialsMirror(container: container),
                            identityChange: change)
        XCTAssertNotNil(mirroredCredentials)

        oldStorage.deleteToken()

        XCTAssertNotNil(mirroredCredentials, "the next user's mirror stays")
        let next = mirroringStorage(isCurrent: { true })
        next.save(AuthModel(accessToken: "refreshed", sinchIdentity: .selfSigned(userId: "u", secret: "h"),
                            clientID: "client", projectID: "project", configID: "config", region: .EU1))
        XCTAssertEqual(mirroredCredentials?.accessToken, "refreshed", "and is not paused: refreshes still land")
    }

    func testARefreshOfAReplacedIdentityIsNotMirrored() {
        let current = SharedBox(true)
        let storage = mirroringStorage(isCurrent: { current.value })
        storage.save(token)
        XCTAssertEqual(mirroredCredentials?.accessToken, "fresh-token")

        current.value = false
        storage.save(AuthModel(accessToken: "stale", sinchIdentity: .selfSigned(userId: "old", secret: "h"),
                               clientID: "client", projectID: "project", configID: "config", region: .EU1))

        XCTAssertEqual(mirroredCredentials?.accessToken, "fresh-token")
        XCTAssertEqual(storage.read()?.accessToken, "stale", "the token itself is still saved")
    }

    func testTheCurrentIdentityMirrorsAndClears() {
        let storage = mirroringStorage(isCurrent: { true })
        storage.save(token)
        XCTAssertNotNil(mirroredCredentials)

        storage.deleteToken()

        XCTAssertNil(mirroredCredentials)
    }

    func testTheSessionIsRestoredLaterWhenTheFirstRestoreFoundNothing() async {
        sdk.restoreDeliveryReportSession()
        rig.queue(1)
        await rig.reporter.flush().value
        XCTAssertTrue(rig.sender.batches.isEmpty, "before the first unlock the Keychain reads nothing")

        storeSignedIn()
        await sdk.restoreDeliveryReportSessionIfMissing()
        await rig.reporter.flush().value

        XCTAssertEqual(rig.sender.batches.count, 1)
        XCTAssertEqual(rig.outbox.count, 0)
    }
}

private final class HeldLogoutRepository: PushRepository {
    let completion = SharedBox<(@Sendable (Result<Void, Error>) -> Void)?>(nil)

    func sendDeviceToken(token: String, deviceInfo: DeviceInfo?) async throws -> String? { nil }
    func unsubscribe(_ currentDeviceToken: String) async throws {}

    func sendDeviceToken(token: String, deviceInfo: DeviceInfo?,
                         completion: @escaping @Sendable (Result<Void, Error>) -> Void) {
        completion(.success(()))
    }

    func unsubscribe(_ token: String, _ completion: @escaping @Sendable (Result<Void, Error>) -> Void) {
        self.completion.value = completion
    }
}

/// A background session that starts nothing.
private final class NoopUploadSession: ReportUploadSession, @unchecked Sendable {
    func startUpload(_ request: URLRequest, fromFile fileURL: URL, taskDescription: String) {}
}

private final class InMemoryAuthStorage: AuthStorage, @unchecked Sendable {
    private let lock = NSLock()
    private var model: AuthModel?

    func read() -> AuthModel? { lock.withLock { model } }
    func save(_ token: AuthModel) { lock.withLock { model = token } }
    func deleteToken() { lock.withLock { model = nil } }
}

/// Records the access token of the session each sender is made for.
private final class SessionTokenRecorder: @unchecked Sendable {
    private let lock = NSLock()
    private var recorded: [String] = []

    var accessTokens: [String] { lock.withLock { recorded } }

    func record(_ token: String) { lock.withLock { recorded.append(token) } }
}
