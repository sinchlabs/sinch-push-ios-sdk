import Foundation
import SinchPushSDKNotificationExtension
import SwiftProtobuf
import XCTest

@testable import SinchPushSDK

final class E2eeAppSubscriptionTests: XCTestCase {
    private let identity = E2eeIdentity(appId: "app", installationId: "installation", userId: "user")

    func testLegacyOptionsAndAnUnavailableExtensionLeaveEncryptionOff() {
        let legacy = SinchPushInitializeOptions(environment: .sandbox, appGroup: "group.example")
        XCTAssertFalse(legacy.notificationExtensionConfigured)
        XCTAssertFalse(legacy.e2eeWithoutNotificationExtension)
        XCTAssertEqual(SinchPushSDK.e2eeMode(for: legacy, sharedContainer: true), .off)

        let extensionOnly = SinchPushInitializeOptions(appGroup: "group.example", notificationExtensionConfigured: true)
        XCTAssertEqual(SinchPushSDK.e2eeMode(for: extensionOnly, sharedContainer: false), .off)
        if #available(iOS 17.0, *) {
            XCTAssertEqual(SinchPushSDK.e2eeMode(for: extensionOnly, sharedContainer: true), .notificationExtension)
            let appOnly = SinchPushInitializeOptions(e2eeWithoutNotificationExtension: true)
            XCTAssertEqual(SinchPushSDK.e2eeMode(for: appOnly, sharedContainer: false), .appOnly)
        } else {
            XCTAssertEqual(SinchPushSDK.e2eeMode(for: extensionOnly, sharedContainer: true), .off)
            let appOnly = SinchPushInitializeOptions(e2eeWithoutNotificationExtension: true)
            XCTAssertEqual(SinchPushSDK.e2eeMode(for: appOnly, sharedContainer: false), .off)
        }
    }

    func testTwoRapidRotationsPromoteTheKeyAfterRemovingAnEarlierPreviousKey() {
        let directory = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: directory) }
        let container = ReportContainer(directory: directory)
        let store = SharedFileE2eeKeyStore(container: container)
        let manager = E2eeKeyManager(store: store, markers: E2eeMarkerStore(container: container),
                                     canDecryptInBackground: { true })

        let first = manager.prepareSubscribe(identity: identity)
        XCTAssertTrue(manager.subscribeSucceeded(first))
        let second = manager.prepareSubscribe(identity: identity, forceRotation: true)
        XCTAssertTrue(manager.subscribeSucceeded(second))
        let third = manager.prepareSubscribe(identity: identity, forceRotation: true)
        XCTAssertTrue(manager.subscribeSucceeded(third))

        guard case .key(let secondID, _, _) = second, case .key(let thirdID, _, _) = third else {
            return XCTFail("Both rotations must carry a key")
        }
        XCTAssertEqual(manager.status.previousKeyIds, [secondID])
        XCTAssertEqual(manager.status.currentKeyId, thirdID)
        XCTAssertNil(manager.status.pendingKeyId)
    }

    func testFailedPromotionKeepsPendingKeyAndResendUntilPersistenceSucceeds() {
        let directory = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: directory) }
        let store = TestKeyStorage()
        let container = ReportContainer(directory: directory)
        let manager = E2eeKeyManager(store: store, markers: E2eeMarkerStore(container: container),
                                     canDecryptInBackground: { true })
        let sent = manager.prepareSubscribe(identity: identity)
        XCTAssertTrue(manager.requestResend(after: .unknownKid))

        store.rejectWrites = true
        XCTAssertFalse(manager.subscribeSucceeded(sent, fulfilledResend: true))
        XCTAssertFalse(manager.status.registeredOnce)
        XCTAssertTrue(manager.hasResendRequest)
        XCTAssertEqual(manager.prepareSubscribe(identity: identity), sent)

        store.rejectWrites = false
        XCTAssertTrue(manager.subscribeSucceeded(sent, fulfilledResend: true))
        XCTAssertTrue(manager.status.registeredOnce)
        XCTAssertFalse(manager.hasResendRequest)
        XCTAssertNil(manager.status.pendingKeyId)
    }

    func testSubscribePreservesTheWirePresenceOfAnEmptyWithdraw() throws {
        func wire(_ key: E2eeSubscribeKey, info: DeviceInfo?) throws -> Sinch_Push_Sdk_V1beta1_SubscribeRequest {
            let request = DefaultPushRepository.subscribeRequest(token: "token", config: "config",
                                                                deviceInfo: info, encryptionKey: key)
            return try Sinch_Push_Sdk_V1beta1_SubscribeRequest(serializedBytes: request.serializedData())
        }

        let bytes = Data(repeating: 1, count: 32)
        let key = E2eeSubscribeKey.key(kid: "kid", publicKey: bytes, createdAt: 123)
        let info = DeviceInfo.fixture()
        XCTAssertFalse(try wire(.none, info: info).hasEncryptionKey)
        let withdraw = try wire(.withdraw, info: info)
        XCTAssertTrue(withdraw.hasEncryptionKey)
        XCTAssertTrue(withdraw.encryptionKey.publicKey.isEmpty)
        let registration = try wire(key, info: info)
        XCTAssertTrue(registration.hasEncryptionKey)
        XCTAssertEqual(registration.encryptionKey.publicKey, bytes)
        XCTAssertEqual(registration.encryptionKey.keyID, "kid")
        XCTAssertEqual(registration.encryptionKey.createdAtUnixSeconds, 123)
        XCTAssertFalse(try wire(key, info: nil).hasEncryptionKey)
    }

    @MainActor
    func testCallbackFromRetiredSubscribeCannotPromoteANewOwnersKey() throws {
        let suite = "sinch.e2ee.subscribe.\(UUID().uuidString)"
        let defaults = try XCTUnwrap(UserDefaults(suiteName: suite))
        defer { defaults.removePersistentDomain(forName: suite) }
        let directory = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: directory) }
        let container = ReportContainer(directory: directory)
        let store = SharedFileE2eeKeyStore(container: container)
        let manager = E2eeKeyManager(store: store, markers: E2eeMarkerStore(container: container),
                                     canDecryptInBackground: { true })
        let handler = DefaultPushNotificationHandler(userDefaults: defaults, deviceInfoProvider: FakeDeviceInfoProvider())
        let old = HoldingE2eeSubscribeRepository()
        let new = HoldingE2eeSubscribeRepository()
        handler.e2eeKeys = manager
        handler.authDataSource = try auth(user: "one")
        handler.pushRepository = old
        handler.sendDeviceToken(token: Data([1, 2, 3]))
        XCTAssertEqual(old.sent.count, 1)
        XCTAssertNotNil(manager.status.pendingKeyId)

        handler.retireSubscription()
        XCTAssertTrue(manager.wipe())
        handler.authDataSource = try auth(user: "two")
        handler.pushRepository = new
        XCTAssertTrue(new.sent.isEmpty, "A second Subscribe waits for the retiring call")
        old.completion?(.success("retired-subscriber"))
        XCTAssertNil(handler.subscriberId(for: "one"))
        XCTAssertNil(manager.status.currentKeyId)

        handler.resubscribeIfNeeded()
        XCTAssertEqual(new.sent.count, 1)
        XCTAssertNotEqual(new.sent.first, old.sent.first)
        new.completion?(.success("new-subscriber"))
        XCTAssertEqual(handler.subscriberId(for: "two"), "new-subscriber")
        XCTAssertNotNil(manager.status.currentKeyId)
    }

    private func auth(user: String) throws -> MockAuthDataSource {
        let claims = try JSONSerialization.data(withJSONObject: ["appId": "app", "uuid": user])
        let source = MockAuthDataSource()
        source.accessToken = "e30.\(E2eeBase64URL.encode(claims)).signature"
        source.identityHashValue = user
        return source
    }
}

private final class TestKeyStorage: E2eeKeyStorage, @unchecked Sendable {
    private var records: [E2eeKeyRecord] = []
    var rejectWrites = false

    func read() -> E2eeKeyStoreRead { records.isEmpty ? .absent : .records(records) }
    func write(_ records: [E2eeKeyRecord]) -> Bool {
        guard !rejectWrites else { return false }
        self.records = records
        return true
    }
    func delete() { records = [] }
}

private final class HoldingE2eeSubscribeRepository: PushRepository, @unchecked Sendable {
    var sent: [E2eeSubscribeKey] = []
    var completion: (@Sendable (Result<String?, Error>) -> Void)?

    func subscribe(token: String, deviceInfo: DeviceInfo?, encryptionKey: E2eeSubscribeKey,
                   completion: @escaping @Sendable (Result<String?, Error>) -> Void) {
        sent.append(encryptionKey)
        self.completion = completion
    }

    func sendDeviceToken(token: String, deviceInfo: DeviceInfo?) async throws -> String? { nil }
    func sendDeviceToken(token: String, deviceInfo: DeviceInfo?,
                         completion: @escaping @Sendable (Result<Void, Error>) -> Void) { completion(.success(())) }
    func unsubscribe(_ currentDeviceToken: String) async throws {}
    func unsubscribe(_ currentDeviceToken: String,
                     _ completion: @escaping @Sendable (Result<Void, Error>) -> Void) { completion(.success(())) }
}
