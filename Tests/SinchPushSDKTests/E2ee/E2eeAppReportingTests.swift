import Foundation
import SinchPushSDKNotificationExtension
import XCTest

@testable import SinchPushSDK

final class E2eeAppReportingTests: XCTestCase {
    func testFailureWaitsForDeliveryEvenWhenABackgroundUploadOwnsIt() throws {
        let name = "sinch.e2ee.report.\(UUID().uuidString)"
        let defaults = try XCTUnwrap(UserDefaults(suiteName: name))
        defer { defaults.removePersistentDomain(forName: name) }
        let directory = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: directory) }
        let store = FileDeliveryReportStore(container: ReportContainer(directory: directory), defaults: defaults)
        let outbox = DeliveryReportOutbox(store: store)
        XCTAssertTrue(outbox.enqueueFailure(messageID: "message", subscriberID: "subscriber",
                                          enqueuedAtMs: 1_000, deliveryAccepted: false))

        let batch = outbox.nextBatch(nowMs: 1_000, limit: 10)
        XCTAssertEqual(batch.map(\.eventKind), [.delivered])
        outbox.markInFlight(batch, untilMs: 2_000)

        let restored = DeliveryReportOutbox(store: store)
        XCTAssertTrue(restored.nextBatch(nowMs: 1_001, limit: 10).isEmpty)
        restored.remove(batch)
        XCTAssertTrue(restored.nextBatch(nowMs: 1_001, limit: 10, deliveriesOnly: true).isEmpty)
        let failure = restored.nextBatch(nowMs: 1_001, limit: 10)
        XCTAssertEqual(failure.map(\.eventKind), [.e2eeDecryptFailed])
        XCTAssertEqual(PushAPIDeliveryReportSender.reportRequest(failure).events.map { $0.eventType.rawValue }, [700])
    }

    func testExtensionFailureSurvivesPersistenceErrorAndCrashBeforeAcknowledgement() throws {
        let name = "sinch.e2ee.handoff.\(UUID().uuidString)"
        let defaults = try XCTUnwrap(UserDefaults(suiteName: name))
        let directory = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        defer { defaults.removePersistentDomain(forName: name) }
        defer { try? FileManager.default.removeItem(at: directory) }
        let container = ReportContainer(directory: directory)
        let pending = PendingE2eeFailureStore(container: container)
        let store = FakeDeliveryReportStore()
        let outbox = DeliveryReportOutbox(store: store)
        pending.append(messageId: "m", subscriberId: "s1", code: "decrypt_failed")
        pending.append(messageId: "m", subscriberId: "s2", code: "decrypt_failed")
        store.permitsSave = false
        let runtime = E2eeRuntime(container: container, canDecryptInBackground: { true },
                                  pendingEvents: { [] }, identityEpoch: { 0 }, reportBaseURL: { nil },
                                  failureSink: { outbox.enqueueFailure(messageID: $0, subscriberID: $1,
                                                                       enqueuedAtMs: 1, deliveryAccepted: true) },
                                  defaults: defaults)
        runtime.drainExtensionFailures()
        XCTAssertTrue(store.stored.isEmpty)

        // Stage the first report, then simulate stopping before acknowledging its source.
        store.permitsSave = true
        pending.removeAcknowledged { failure in
            if failure.subscriberId == "s1" {
                XCTAssertTrue(outbox.enqueueFailure(messageID: failure.messageId, subscriberID: failure.subscriberId,
                                                    enqueuedAtMs: 1, deliveryAccepted: true))
            }
            return false
        }
        let restored = DeliveryReportOutbox(store: store)
        XCTAssertEqual(restored.nextBatch(nowMs: 1, limit: 10).map(\.subscriberID), ["s1"])
        restored.remove(restored.nextBatch(nowMs: 1, limit: 10))

        let reopenedRuntime = E2eeRuntime(container: container, canDecryptInBackground: { true },
                                          pendingEvents: { [] }, identityEpoch: { 0 }, reportBaseURL: { nil },
                                          failureSink: { restored.enqueueFailure(messageID: $0, subscriberID: $1,
                                                                                 enqueuedAtMs: 2, deliveryAccepted: true) },
                                          defaults: defaults)
        reopenedRuntime.drainExtensionFailures()
        XCTAssertEqual(restored.nextBatch(nowMs: 2, limit: 10).map(\.subscriberID), ["s2"])
        XCTAssertTrue(pending.take().isEmpty)
    }

    func testAppFailureSurvivesUnboundOutboxAndFailedStagingWithoutPersistingPayload() throws {
        let suite = "sinch.e2ee.appFailure.\(UUID().uuidString)"
        let defaults = try XCTUnwrap(UserDefaults(suiteName: suite))
        let directory = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        defer { defaults.removePersistentDomain(forName: suite) }
        defer { try? FileManager.default.removeItem(at: directory) }
        let container = ReportContainer(directory: directory)
        let store = FakeDeliveryReportStore()
        let outbox = DeliveryReportOutbox(store: store)
        let delivered = SharedBox(false)
        func makeRuntime(outbox: DeliveryReportOutbox) -> E2eeRuntime {
            E2eeRuntime(container: container, canDecryptInBackground: { true }, mode: { .appOnly },
                        pendingEvents: { [] }, identityEpoch: { 0 }, reportBaseURL: { nil },
                        failureSink: { outbox.enqueueFailure(messageID: $0, subscriberID: $1, enqueuedAtMs: 1,
                                                             deliveryAccepted: true, owner: "owner") },
                        deliveredAccounted: { _, _ in delivered.value }, defaults: defaults, requiresBoundOwner: true)
        }
        let runtime = makeRuntime(outbox: outbox)
        XCTAssertTrue(runtime.bindOwner("owner", activate: true))
        let payload = [PushMessageIdentity.metadataKey: "m", PushMessageIdentity.subscriberIdKey: "s",
                       E2eeDecryptor.encKey: "invalid ciphertext!", E2eeDecryptor.otpCodeKey: "private OTP"]
        runtime.nseFailures.append(messageId: "m", subscriberId: "s", code: "no_key")
        guard case .failed(let stripped, .badEnvelope) = runtime.prepare(payload) else {
            return XCTFail("Expected the app to reject the malformed envelope")
        }
        runtime.reportFailure(userInfo: stripped)
        XCTAssertTrue(store.stored.isEmpty, "The outbox has no owner yet")

        XCTAssertTrue(outbox.bindOwner("owner", acceptsLegacyQueue: false))
        store.permitsSave = false
        runtime.drainExtensionFailures()
        XCTAssertTrue(store.stored.isEmpty)
        let source = try XCTUnwrap(container.directory?.appendingPathComponent("pending-e2ee-failures.json"))
        let data = try Data(contentsOf: source)
        let entries = try JSONDecoder().decode([PendingE2eeFailure].self, from: data)
        XCTAssertEqual(entries.map(\.code), ["bad_envelope"])
        XCTAssertTrue(entries.allSatisfy(\.isAppFailure))
        XCTAssertFalse(String(decoding: data, as: UTF8.self).contains("private OTP"))
        XCTAssertFalse(String(decoding: data, as: UTF8.self).contains("invalid ciphertext"))

        store.permitsSave = true
        let reopenedOutbox = DeliveryReportOutbox(store: store)
        let reopened = makeRuntime(outbox: reopenedOutbox)
        XCTAssertTrue(reopened.bindOwner("owner", activate: true))
        reopened.drainExtensionFailures()
        XCTAssertTrue(reopened.nseFailures.take().isEmpty)

        delivered.value = true
        reopened.nseFailures.append(messageId: "m", subscriberId: "s", code: "decrypt_failed")
        reopened.drainExtensionFailures()
        XCTAssertTrue(reopened.nseFailures.take().isEmpty)
        let batch = reopenedOutbox.nextBatch(nowMs: 1, limit: 10)
        XCTAssertEqual(batch.map(\.eventKind), [.e2eeDecryptFailed])
        XCTAssertEqual(PushAPIDeliveryReportSender.reportRequest(batch).events.map { $0.eventType.rawValue }, [700])
    }

    func testColdGroupChangeRevokesTheRecordedLeaseBeforePublishingToTheNewGroup() throws {
        let suite = "sinch.e2ee.lease.\(UUID().uuidString)"
        let defaults = try XCTUnwrap(UserDefaults(suiteName: suite))
        let directory = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        defer { defaults.removePersistentDomain(forName: suite) }
        defer { try? FileManager.default.removeItem(at: directory) }
        let resolve: @Sendable (String) -> ReportContainer = {
            ReportContainer(appGroup: $0, directory: directory.appendingPathComponent($0))
        }
        let original = E2eeRuntime(container: resolve("group.old"), canDecryptInBackground: { true },
                                   pendingEvents: { [] }, identityEpoch: { 0 }, reportBaseURL: { nil },
                                   failureSink: { _, _ in false }, defaults: defaults, requiresBoundOwner: true)
        XCTAssertTrue(original.bindOwner("owner", activate: true))
        original.moveKeysToPreferredStorage()
        let oldLease = NotificationOwnerLease(container: resolve("group.old"))
        let oldStamp = try XCTUnwrap(oldLease.read())
        // Updating the report mirror does not alter the recorded location of the decryption lease.
        RememberedAppGroup(defaults: defaults).remember("group.new")

        let cold = E2eeRuntime(container: ReportContainer(directory: directory), canDecryptInBackground: { true },
                               pendingEvents: { [] }, identityEpoch: { 0 }, reportBaseURL: { nil },
                               failureSink: { _, _ in false }, defaults: defaults, requiresBoundOwner: true,
                               resolveLeaseContainer: resolve)
        let newLease = NotificationOwnerLease(container: resolve("group.new"))
        XCTAssertTrue(oldLease.performIfCurrent(oldStamp) {
            cold.configureNotificationContainer(appGroup: "group.new")
            XCTAssertTrue(cold.bindOwner("owner", activate: true))
            XCTAssertFalse(cold.canOpen)
            XCTAssertNil(newLease.read())
        })
        cold.moveKeysToPreferredStorage()
        XCTAssertNil(oldLease.read())
        XCTAssertNotNil(newLease.read())
        XCTAssertTrue(cold.canOpen)
    }

    func testColdRetirementWithGroupRemovedRetriesLegacyLeaseRevocationWithEncryptionOff() throws {
        let suite = "sinch.e2ee.off.\(UUID().uuidString)"
        let defaults = try XCTUnwrap(UserDefaults(suiteName: suite))
        let directory = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        defer { defaults.removePersistentDomain(forName: suite) }
        defer { try? FileManager.default.removeItem(at: directory) }
        let old = ReportContainer(appGroup: "group.old", directory: directory.appendingPathComponent("group.old"))
        let lease = NotificationOwnerLease(container: old)
        let stamp = "old-stamp"
        XCTAssertTrue(lease.publish(stamp))
        defaults.set("owner", forKey: "com.sinch.push.e2ee.owner")
        defaults.set(stamp, forKey: "com.sinch.push.e2ee.notificationOwner")
        RememberedAppGroup(defaults: defaults).remember("group.old")
        let cold = E2eeRuntime(container: ReportContainer(directory: directory), canDecryptInBackground: { false },
                               pendingEvents: { [] }, identityEpoch: { 0 }, reportBaseURL: { nil },
                               failureSink: { _, _ in false }, defaults: defaults, requiresBoundOwner: true,
                               resolveLeaseContainer: { _ in old })
        XCTAssertTrue(lease.performIfCurrent(stamp) {
            cold.configureNotificationContainer(appGroup: nil)
            cold.retireOwner()
            XCTAssertTrue(cold.hasStoredOwner, "Retirement cannot finish while the extension holds the lease")
            XCTAssertFalse(cold.hasBoundOwner)
        })
        cold.retryOwnerRetirement()
        XCTAssertNil(lease.read())
        XCTAssertFalse(cold.hasStoredOwner)
        XCTAssertFalse(cold.ownsNotificationStamp(stamp))
    }

    func testEndpointRebindRetiresLegacyAndPersistedQueuesWithEncryptionOff() throws {
        let suite = "sinch.e2ee.reportOwner.\(UUID().uuidString)"
        let defaults = try XCTUnwrap(UserDefaults(suiteName: suite))
        let directory = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        defer { defaults.removePersistentDomain(forName: suite) }
        defer { try? FileManager.default.removeItem(at: directory) }
        let container = ReportContainer(directory: directory)
        let store = FileDeliveryReportStore(container: container, defaults: defaults)
        let old = SinchSDKConfig.AppConfig(clientID: "client", projectID: "project", configID: "config",
            region: .custom(host: "chat", pushAPIHost: "push-a", port: nil, isSecure: true))
        let new = SinchSDKConfig.AppConfig(clientID: "client", projectID: "project", configID: "config",
            region: .custom(host: "chat", pushAPIHost: "push-b", port: nil, isSecure: true))
        let oldOwner = SinchPushSDK.e2eeOwner(config: old, identity: .anonymous)
        let newOwner = SinchPushSDK.e2eeOwner(config: new, identity: .anonymous)
        defaults.set(try JSONEncoder().encode([deliveryReport("legacy")]), forKey: "com.sinch.push.deliveryReports.outbox")

        let initial = DeliveryReportOutbox(store: store)
        XCTAssertTrue(initial.bindOwner(oldOwner, acceptsLegacyQueue: false))
        XCTAssertTrue(initial.isEmpty)
        XCTAssertTrue(initial.enqueue(messageID: "old", subscriberID: "s", enqueuedAtMs: 1))

        let restarted = DeliveryReportOutbox(store: store)
        XCTAssertTrue(restarted.bindOwner(newOwner, acceptsLegacyQueue: true))
        XCTAssertTrue(restarted.isEmpty)
        XCTAssertEqual(store.loadSnapshot()?.owner, newOwner)
    }

    func testChangingPushRegionDropsKeysAndRejectsLateReportsFromRetiredSubscriber() throws {
        let name = "sinch.e2ee.owner.\(UUID().uuidString)"
        let defaults = try XCTUnwrap(UserDefaults(suiteName: name))
        defer { defaults.removePersistentDomain(forName: name) }
        let directory = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: directory) }
        let a = SinchSDKConfig.AppConfig(clientID: "client", projectID: "project", configID: "config",
            region: .custom(host: "chat", pushAPIHost: "push-a", port: nil, isSecure: true))
        let b = SinchSDKConfig.AppConfig(clientID: "client", projectID: "project", configID: "config",
            region: .custom(host: "chat", pushAPIHost: "push-b", port: nil, isSecure: true))
        XCTAssertEqual(KeychainAuthStorage.accountKey(for: a), KeychainAuthStorage.accountKey(for: b))
        let ownerA = SinchPushSDK.e2eeOwner(config: a, identity: .anonymous)
        let ownerB = SinchPushSDK.e2eeOwner(config: b, identity: .anonymous)
        XCTAssertNotEqual(ownerA, ownerB)

        let runtime = E2eeRuntime(container: ReportContainer(directory: directory), canDecryptInBackground: { true },
                                  mode: { .appOnly }, pendingEvents: { [] }, identityEpoch: { 0 }, reportBaseURL: { nil },
                                  failureSink: { _, _ in true }, defaults: defaults, requiresBoundOwner: true)
        XCTAssertTrue(runtime.bindOwner(ownerA, activate: true))
        runtime.setSubscriberID("old")
        let identity = E2eeIdentity(appId: "app", installationId: "installation", userId: "user")
        let old = runtime.keyManager.prepareSubscribe(identity: identity)
        guard case .key = old else { return XCTFail("Expected a key offer for the original endpoint") }
        XCTAssertTrue(runtime.keyManager.subscribeSucceeded(old))

        XCTAssertTrue(runtime.bindOwner(ownerB, activate: true))
        XCTAssertNil(runtime.keyManager.status.currentKeyId)
        XCTAssertFalse(runtime.acceptsSubscriber("old"))
        XCTAssertFalse(runtime.acceptsPendingDelivery(
            PendingDelivery(messageId: "message", subscriberId: "old", failedAt: Date())))
        let replacement = runtime.keyManager.prepareSubscribe(identity: identity)
        guard case .key = replacement else { return XCTFail("Expected a key offer for the new endpoint") }
        XCTAssertNotEqual(replacement, old)
    }
}
