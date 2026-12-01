import Foundation
import SinchPushSDKNotificationExtension
import UserNotifications
import XCTest

@testable import SinchPushSDK

@MainActor
final class E2eeAppNotificationTests: XCTestCase {
    func testReceiveBeforeWillPresentStillPostsIfInAppDidNotShowIt() throws {
        let fixture = try Fixture()
        let info = fixture.inline
        XCTAssertTrue(fixture.push.handleNotification(info))
        XCTAssertEqual(fixture.inApp.payloads.first?["title"] as? String, "Hello")

        XCTAssertEqual(fixture.push.handleWillPresent(userInfo: info, requestIdentifier: "request",
                                                      hasSound: true), [])
        XCTAssertEqual(fixture.tray.requests.map(\.content.title), ["Hello"])
    }

    func testReceiveBeforeWillPresentSkipsLocalPostWhenTheAppDisplayedIt() throws {
        let fixture = try Fixture()
        fixture.inApp.shows = true
        let info = fixture.inline
        XCTAssertTrue(fixture.push.handleNotification(info))

        XCTAssertEqual(fixture.push.handleWillPresent(userInfo: info, requestIdentifier: "request",
                                                      hasSound: true), [])
        XCTAssertTrue(fixture.tray.requests.isEmpty)
    }

    func testWillPresentBeforeReceiveLetsTheAcceptedLocalRequestDisplayIt() throws {
        let fixture = try Fixture()
        fixture.inApp.shows = true
        let info = fixture.inline
        XCTAssertEqual(fixture.push.handleWillPresent(userInfo: info, requestIdentifier: "request",
                                                      hasSound: true), [])
        fixture.tray.finish(accepted: true)
        XCTAssertTrue(fixture.push.handleNotification(info))

        XCTAssertEqual(fixture.tray.requests.count, 1)
        XCTAssertTrue(fixture.inApp.payloads.isEmpty)
        XCTAssertEqual(fixture.handler.handledPayloads.first?["title"] as? String, "Hello")
    }

    func testInactiveAndReboundOwnerCannotRouteAnOldDecryptedTap() async throws {
        let fixture = try Fixture()
        XCTAssertEqual(fixture.push.handleWillPresent(userInfo: fixture.inline, requestIdentifier: "request",
                                                      hasSound: true), [])
        let request = try XCTUnwrap(fixture.tray.requests.first)
        let oldInfo = request.content.userInfo

        fixture.runtime.retireOwner()
        XCTAssertTrue(fixture.push.handleResponse(userInfo: oldInfo, requestIdentifier: request.identifier,
                                                  actionIdentifier: UNNotificationDefaultActionIdentifier, isRemote: false))
        XCTAssertEqual(fixture.push.handleWillPresent(userInfo: oldInfo, requestIdentifier: request.identifier,
                                                     hasSound: false, isRemote: false), [])
        XCTAssertTrue(fixture.runtime.bindOwner("owner", activate: true))
        fixture.runtime.setSubscriberID("subscriber")
        XCTAssertTrue(fixture.push.handleResponse(userInfo: oldInfo, requestIdentifier: request.identifier,
                                                  actionIdentifier: UNNotificationDefaultActionIdentifier, isRemote: false))
        XCTAssertTrue(fixture.handler.handledPayloads.isEmpty)

        let removed = expectation(description: "The retired successful post is removed")
        fixture.tray.onRemoval = { owner, identifier in
            XCTAssertEqual(identifier, "request")
            XCTAssertEqual(owner.stamp, oldInfo[E2eeRuntime.notificationOwnerKey] as? String)
            removed.fulfill()
        }
        fixture.tray.finish(accepted: true)
        await fulfillment(of: [removed], timeout: 2)
    }

    func testRetirementSelectsOnlyOldDecryptedNotifications() {
        let owner = E2eeNotificationOwner(subscriber: "old", stamp: "old-stamp")
        XCTAssertTrue(owner.matches([E2eeDecryptor.decKey: "1", PushMessageIdentity.subscriberIdKey: "old"]))
        XCTAssertTrue(owner.matches([E2eeDecryptor.decKey: "1", E2eeRuntime.notificationOwnerKey: "old-stamp"]))
        XCTAssertFalse(owner.matches([PushMessageIdentity.subscriberIdKey: "old"]))
        XCTAssertFalse(owner.matches([E2eeDecryptor.decKey: "1", PushMessageIdentity.subscriberIdKey: "other"]))
        XCTAssertTrue(owner.matches([E2eeDecryptor.decKey: "1", PushMessageIdentity.subscriberIdKey: "previous-subscriber",
                                     E2eeRuntime.notificationOwnerKey: "old-stamp"]))
        XCTAssertFalse(owner.matches([E2eeDecryptor.decKey: "1", PushMessageIdentity.subscriberIdKey: "old",
                                      E2eeRuntime.notificationOwnerKey: "new-stamp"]))
    }

    func testDefaultTapFetchesFallbackTheRelayAlreadyMarked() async throws {
        let fixture = try Fixture()
        let shown = expectation(description: "The requested decrypted content reaches the app")
        fixture.inApp.onOpened = { shown.fulfill() }
        XCTAssertTrue(fixture.relay.registry.markSeen("message"))
        var hint = fixture.inline
        hint.removeValue(forKey: E2eeDecryptor.encKey)
        hint[E2eeDecryptor.fetchKey] = "one-message-token"

        XCTAssertTrue(fixture.push.handleResponse(userInfo: hint, requestIdentifier: "request",
                                                  actionIdentifier: UNNotificationDismissActionIdentifier))
        XCTAssertTrue(fixture.fetcher.tokens.isEmpty)
        XCTAssertTrue(fixture.push.handleResponse(userInfo: hint, requestIdentifier: "request",
                                                  actionIdentifier: UNNotificationDefaultActionIdentifier))
        await fulfillment(of: [shown], timeout: 2)

        XCTAssertEqual(fixture.fetcher.tokens, ["one-message-token"])
        XCTAssertTrue(fixture.tray.requests.isEmpty)
    }

    func testDiagnosticsOnlyIncludeAllowlistedIdentifiers() {
        let info: [AnyHashable: Any] = [
            PushMessageIdentity.metadataKey: "message-7", E2eeDecryptor.sidKey: "sid-6",
            E2eeDecryptor.decKey: "1", E2eeDecryptor.fetchKey: "secret", "title": "plaintext",
            "aps": ["alert": "also plaintext"], "custom": "also private"
        ]
        XCTAssertEqual(E2eeRuntime.notificationDiagnostics(info),
                       "encrypted push sinch.push.message_id=message-7 sinch.push.sid=sid-6")
    }

    private final class Fixture {
        let runtime: E2eeRuntime
        let inline: [AnyHashable: Any]
        let fetcher: Fetcher
        let relay: RelayTestHarness
        let handler = RoutingHandlerStub()
        let inApp = Presenter()
        let tray = Tray()
        let push: DefaultSinchPush

        private let directory = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        private let suite = "sinch.e2ee.app-notification.\(UUID().uuidString)"
        private let defaults: UserDefaults

        @MainActor
        init() throws {
            guard #available(iOS 17, *) else { throw XCTSkip("HPKE requires iOS 17") }
            relay = RelayTestHarness(owner: "app|project|user")
            let vectors = try NotificationE2eeVectors.load()
            let vector = try XCTUnwrap(vectors.cases.first { $0.name == "inline_ulid" })
            let key = try XCTUnwrap(vectors.keys([vector.recipient], appId: vector.appId,
                                                 installationId: vector.installationId).first)
            let container = ReportContainer(directory: directory)
            defaults = try XCTUnwrap(UserDefaults(suiteName: suite))
            let fetcher = Fetcher(try XCTUnwrap(E2eeBase64URL.decode(vector.envelopeText)))
            self.fetcher = fetcher
            runtime = E2eeRuntime(container: container, canDecryptInBackground: { false }, mode: { .appOnly },
                                  pendingEvents: { [] }, identityEpoch: { 0 }, reportBaseURL: { URL(string: "https://push.test") },
                                  failureSink: { _, _ in true }, privateContainer: container,
                                  makeFetcher: { _ in fetcher }, defaults: defaults, requiresBoundOwner: true,
                                  now: vectors.clock)
            XCTAssertTrue(runtime.bindOwner("owner", activate: true))
            runtime.setSubscriberID("subscriber")
            XCTAssertTrue(runtime.keyStore.write([E2eeKeyRecord(
                kid: E2eeBase64URL.encode(key.kid), sk: key.privateKey, state: .current, createdAt: 1,
                registeredAt: 1, appId: key.appId, installationId: key.installationId, userHash: "user"
            )]))
            inline = [E2eeDecryptor.encKey: vector.envelopeText, PushMessageIdentity.metadataKey: "message",
                      PushMessageIdentity.subscriberIdKey: "subscriber"]
            push = DefaultSinchPush(pushNotificationHandler: handler, inAppPresenter: inApp, socketManager: relay.manager,
                                    relaySettings: relay.settings, e2ee: runtime,
                                    postLocalNotification: tray.post, removeRetiredNotification: tray.remove)
        }

        deinit {
            defaults.removePersistentDomain(forName: suite)
            try? FileManager.default.removeItem(at: directory)
        }
    }

    private final class Presenter: InAppMessagePresenting, @unchecked Sendable {
        var shows = false
        var onOpened: (() -> Void)?
        var payloads: [[AnyHashable: Any]] = []

        @MainActor
        func present(metadata: [String: String]) -> Bool { false }

        @MainActor
        func present(userInfo: [AnyHashable: Any]) -> Bool {
            payloads.append(userInfo)
            if userInfo["title"] as? String == "Hello" { onOpened?() }
            return shows
        }
    }

    private final class Tray: @unchecked Sendable {
        private(set) var requests: [UNNotificationRequest] = []
        private var completions: [@Sendable (Bool) -> Void] = []
        var onRemoval: ((E2eeNotificationOwner, String) -> Void)?

        func post(_ request: UNNotificationRequest, completion: @escaping @Sendable (Bool) -> Void) {
            requests.append(request)
            completions.append(completion)
        }

        func finish(accepted: Bool) { completions.removeFirst()(accepted) }

        func remove(_ owner: E2eeNotificationOwner, identifier: String) {
            onRemoval?(owner, identifier)
        }
    }

    private final class Fetcher: SealedMessageFetcher, @unchecked Sendable {
        private let lock = NSLock()
        private let envelope: Data
        private var recorded: [String] = []

        init(_ envelope: Data) { self.envelope = envelope }

        var tokens: [String] { lock.withLock { recorded } }

        func fetchEnvelope(token: String) -> Data? {
            lock.withLock { recorded.append(token) }
            return envelope
        }
    }
}
