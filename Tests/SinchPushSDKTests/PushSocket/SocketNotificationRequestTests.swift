//  SocketNotificationRequestTests.swift — the `UNNotificationRequest` the socket presenter builds.

import XCTest

@testable import SinchPushSDK

#if os(iOS)
import UserNotifications
import os

final class SocketNotificationRequestTests: XCTestCase {

    private func event(_ id: String, trigger: String? = nil) -> SocketMessageEvent {
        var pooled = pooledMessage(messageID: id)
        pooled.pushNotification.trigger = trigger ?? ""
        return SocketMessageEvent(pooled: pooled, ackToken: "", receivedAt: 0)
    }

    func testAnAlertingNotificationHasASoundAndTheDefaultInterruptionLevel() {
        let content = SocketNotificationPresenter.makeRequest(for: event("m-1"), alerting: true).content

        XCTAssertNotNil(content.sound)
        XCTAssertEqual(content.interruptionLevel, .active)
    }

    func testASilentNotificationHasNoSoundAndIsPassive() {
        let message = event("m-1")

        let content = SocketNotificationPresenter.makeRequest(for: message, alerting: false).content

        XCTAssertNil(content.sound)
        XCTAssertEqual(content.interruptionLevel, .passive)
        XCTAssertEqual(content.title, message.title)
        XCTAssertEqual(content.body, message.body)
        XCTAssertEqual(content.categoryIdentifier, SocketNotificationPresenter.category)
        XCTAssertEqual(content.userInfo["source"] as? String, "socket")
    }

    func testTheThreadIsTheMessagesTriggerElseTheSharedOne() {
        for alerting in [true, false] {
            XCTAssertEqual(
                SocketNotificationPresenter.makeRequest(for: event("a", trigger: "chat-1"), alerting: alerting)
                    .content.threadIdentifier,
                "chat-1")
            XCTAssertEqual(
                SocketNotificationPresenter.makeRequest(for: event("b"), alerting: alerting)
                    .content.threadIdentifier,
                "sinchpush")
        }
    }

    func testADecryptedSocketReplacementKeepsTheOriginalRequestStyleAndOwnerStamp() {
        let message = event("m-1")
        let delivered = DeliveredNotificationMatch(identifier: "m-1", userInfo: ["source": "socket"],
                                                   categoryIdentifier: SocketNotificationPresenter.category,
                                                   threadIdentifier: "original-thread")

        let request = SocketNotificationPresenter.makeReplacementRequest(replacing: delivered, with: message,
                                                                        ownerStamp: "owner-stamp")

        XCTAssertEqual(request.identifier, delivered.identifier)
        XCTAssertEqual(request.content.categoryIdentifier, delivered.categoryIdentifier)
        XCTAssertEqual(request.content.threadIdentifier, delivered.threadIdentifier)
        XCTAssertEqual(request.content.interruptionLevel, .passive)
        XCTAssertTrue(PushMessageIdentity.isSocketOriginated(userInfo: request.content.userInfo))
        XCTAssertTrue(LocalDecryptedRequestBuilder.isReplacement(userInfo: request.content.userInfo))
        XCTAssertEqual(request.content.userInfo[E2eeRuntime.notificationOwnerKey] as? String, "owner-stamp")
        XCTAssertNil(message.metadata[E2eeRuntime.notificationOwnerKey])
    }

    @MainActor
    func testReplacementRechecksClientAndOwnerAfterTheLastLookup() async {
        for (changesClient, changesOwner) in [(false, false), (true, false), (false, true)] {
            let delivered = DeliveredNotificationMatch(identifier: "m-1", userInfo: ["source": "socket"],
                                                       categoryIdentifier: SocketNotificationPresenter.category,
                                                       threadIdentifier: "original-thread")
            let lookup = FakeDeliveredNotifications()
            lookup.apns = [delivered]
            lookup.answersInline = false
            let requests = OSAllocatedUnfairLock(initialState: [String]())
            let system = SocketNotificationPresenter(deliveredNotifications: lookup) { request, completion in
                let identifier = request.identifier
                requests.withLock { $0.append(identifier) }
                completion(nil)
            }
            var generation = 1
            let owner = OSAllocatedUnfairLock(initialState: true)
            let isCurrentOwner: @Sendable () -> Bool = { owner.withLock { $0 } }
            let scope = SocketPresentationScope(isCurrent: isCurrentOwner, ownerStamp: "owner-stamp",
                                                isCurrentOwner: isCurrentOwner)
            let routed = InAppRoutingNotificationPresenter(inner: system, showInApp: { _ in false }) {
                generation == 1
            }

            routed.replaceDelivered(delivered, with: event("m-1"), scope: scope, canReplace: { true })
            await flushMainQueue()
            lookup.flush()
            if changesClient { generation += 1 }
            if changesOwner { owner.withLock { $0 = false } }
            await flushMainQueue()

            let submitted = requests.withLock { $0 }
            XCTAssertEqual(submitted, changesClient || changesOwner ? [] : ["m-1"])
        }
    }

    @MainActor
    private func flushMainQueue() async {
        await withCheckedContinuation { continuation in
            DispatchQueue.main.async { continuation.resume() }
        }
    }

    func testTheRequestIdentifierIsTheMessageIdAndSourceStaysSocket() {
        let request = SocketNotificationPresenter.makeRequest(for: event("msg-42"), alerting: true)

        XCTAssertEqual(request.identifier, "msg-42")
        XCTAssertEqual(request.content.userInfo["source"] as? String, "socket")
        XCTAssertTrue(PushMessageIdentity.isSocketOriginated(userInfo: request.content.userInfo))
    }
}
#endif
