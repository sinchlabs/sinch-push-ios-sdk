import CryptoKit
import SinchPushSDKNotificationExtension
import XCTest
import os

@testable import SinchPushSDK

final class E2eeRelayTests: XCTestCase {
    private let directory = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
    private let suites = "com.sinch.push.e2ee-relay-tests.\(UUID().uuidString)"

    override func tearDown() {
        try? FileManager.default.removeItem(at: directory)
        UserDefaults.standard.removePersistentDomain(forName: suites)
        super.tearDown()
    }

    func testOffModeShowsStrippedFallbackAndDoesNotFetchOrReportFailure() throws {
        let executor = RelayFetchQueue()
        let runtime = makeRuntime(mode: .off, executor: executor)
        let harness = makeHarness(e2ee: runtime)
        harness.handshake()

        harness.deliverMessage(frame(["sinch.push.fetch": "secret", "sinch.push.kid": "kid"]))

        let event = try XCTUnwrap(harness.recorder.messages.first)
        XCTAssertEqual(event.title, "Fallback")
        assertStripped(event)
        assertStripped(try XCTUnwrap(harness.client.currentPendingMessages.first))
        XCTAssertNil(harness.store.messages.first?.metadata["sinch.push.fetch"])
        XCTAssertNil(runtime.fetched.token(for: event.id))
        XCTAssertEqual(executor.work.count, 0)
        XCTAssertEqual(harness.reports.map(\.status), [.delivered])
    }

    func testNoKeyKeepsFallbackAndQueuesDeliveredBeforeFailedOnce() throws {
        let runtime = makeRuntime()
        let harness = makeHarness(e2ee: runtime)
        // A syntactically valid envelope whose recipient key is absent.
        let bytes = Data([1, 1] + Array(repeating: 0, count: 8) + [1, 115] + Array(repeating: 0, count: 48))
        let pooled = frame(["sinch.push.enc": E2eeBase64URL.encode(bytes)])
        // Also exercise report order when the envelope arrives in the HelloAck pool.
        harness.handshake(messages: [pooled])
        harness.deliverMessage(pooled)

        XCTAssertEqual(harness.reports.map(\.status), [.delivered, .failed])
        XCTAssertEqual(harness.reports.last?.reason, "e2ee:no_key")
        let event = try XCTUnwrap(harness.recorder.messages.first)
        XCTAssertEqual(event.title, "Fallback")
        assertStripped(event)
        XCTAssertEqual(harness.recorder.messages.count, 1)
    }

    func testInlineEnvelopeOpensForReadAndPresentationWhileStoreRemainsSealed() throws {
        guard #available(iOS 17, *) else { throw XCTSkip("CryptoKit HPKE requires iOS 17") }
        let runtime = makeRuntime()
        let envelope = try makeEnvelope(runtime: runtime)
        let harness = makeHarness(e2ee: runtime)
        harness.handshake()

        harness.deliverMessage(frame([
            "sinch.push.enc": E2eeBase64URL.encode(envelope), "sinch.push.fetch": "unused-secret"
        ]))

        let event = try XCTUnwrap(harness.recorder.messages.first)
        let listed = try XCTUnwrap(harness.client.currentPendingMessages.first)
        XCTAssertEqual(event.title, "Opened")
        XCTAssertEqual(listed.title, "Opened")
        assertStripped(event)
        assertStripped(listed)
        assertStripped(try XCTUnwrap(harness.presenter.posted.first))
        XCTAssertEqual(harness.store.messages.first?.title, "Fallback")
        XCTAssertEqual(harness.store.messages.first?.metadata["sinch.push.enc"], E2eeBase64URL.encode(envelope))
        XCTAssertNil(harness.store.messages.first?.metadata["sinch.push.fetch"])
    }

    func testOpenedOtpRespectsIntakeToggleAndDropsTheCode() throws {
        guard #available(iOS 17, *) else { throw XCTSkip("CryptoKit HPKE requires iOS 17") }
        let runtime = makeRuntime()
        let envelope = try makeEnvelope(runtime: runtime, otp: true)
        let hints = StateRecorder()
        let harness = makeHarness(e2ee: runtime) { hint in
            hints.record(hint)
            return true
        }
        let pooled = frame(["sinch.push.enc": E2eeBase64URL.encode(envelope)])
        harness.handshake()
        harness.deliverMessage(pooled)

        let hint = try XCTUnwrap(hints.messages.first)
        XCTAssertEqual(hint.metadata["sinch.push.kind"], "otp")
        assertStripped(hint)
        XCTAssertTrue(harness.recorder.messages.isEmpty)
        XCTAssertTrue(harness.store.messages.isEmpty)
        XCTAssertTrue(harness.presenter.posted.isEmpty)
        XCTAssertEqual(harness.reports.map(\.status), [.delivered])

        let disabledRuntime = makeRuntime()
        let disabledEnvelope = try makeEnvelope(runtime: disabledRuntime, otp: true)
        let disabled = makeHarness(e2ee: disabledRuntime, consumeOtpHint: { _ in false })
        disabled.handshake()
        disabled.deliverMessage(frame(["sinch.push.enc": E2eeBase64URL.encode(disabledEnvelope)]))
        XCTAssertEqual(disabled.recorder.messages.count, 1)
        XCTAssertEqual(disabled.store.messages.count, 1)
        XCTAssertEqual(disabled.recorder.messages.first?.title, "Fallback")
        XCTAssertEqual(disabled.presenter.posted.first?.title, "Fallback")
    }

    func testHintShowsFallbackBeforeFetchAndReplacesAPNsCopyUnderItsIdentifier() throws {
        guard #available(iOS 17, *) else { throw XCTSkip("CryptoKit HPKE requires iOS 17") }
        let executor = RelayFetchQueue()
        let fetcher = RelayFetcher()
        let runtime = makeRuntime(executor: executor, fetcher: fetcher)
        fetcher.envelope = try makeEnvelope(runtime: runtime)
        let delivered = FakeDeliveredNotifications()
        delivered.apns = [DeliveredNotificationMatch(
            identifier: "apns-uuid", userInfo: [PushMessageIdentity.metadataKey: "m-1"]
        )]
        let harness = makeHarness(delivered: delivered, e2ee: runtime)
        harness.handshake()

        harness.deliverMessage(frame(["sinch.push.fetch": "secret"]))

        XCTAssertEqual(harness.recorder.messages.map(\.title), ["Fallback"])
        XCTAssertNil(harness.store.messages.first?.metadata["sinch.push.fetch"])
        XCTAssertEqual(runtime.fetched.token(for: "m-1"), "secret")
        XCTAssertTrue(fetcher.tokens.isEmpty)
        XCTAssertTrue(harness.presenter.posted.isEmpty)
        XCTAssertEqual(harness.reports.map(\.status), [.delivered])

        executor.run()

        XCTAssertEqual(harness.recorder.messages.map(\.title), ["Fallback", "Opened"])
        XCTAssertEqual(harness.client.currentPendingMessages.first?.title, "Opened")
        XCTAssertEqual(harness.store.messages.count, 1)
        XCTAssertTrue(harness.presenter.posted.isEmpty)
        let replacement = try XCTUnwrap(harness.presenter.replacements.first)
        XCTAssertEqual(replacement.0.identifier, "apns-uuid")
        XCTAssertEqual(replacement.1.title, "Opened")
        assertStripped(replacement.1)
    }

    func testEarlyFetchWaitsForFallbackCompletionAndChecksItIsStillDelivered() throws {
        guard #available(iOS 17, *) else { throw XCTSkip("CryptoKit HPKE requires iOS 17") }
        for remainsDelivered in [true, false] {
            let executor = RelayFetchQueue()
            let fetcher = RelayFetcher()
            let runtime = makeRuntime(executor: executor, fetcher: fetcher)
            fetcher.envelope = try makeEnvelope(runtime: runtime)
            let delivered = FakeDeliveredNotifications()
            let harness = makeHarness(delivered: delivered, e2ee: runtime)
            harness.presenter.defersCompletions = true
            harness.handshake()
            harness.deliverMessage(frame(["sinch.push.fetch": "secret"]))
            XCTAssertEqual(harness.presenter.posted.map(\.title), ["Fallback"])
            XCTAssertEqual(delivered.asked, ["m-1"])

            executor.run()

            XCTAssertEqual(harness.recorder.messages.map(\.title), ["Fallback", "Opened"])
            XCTAssertEqual(delivered.asked, ["m-1"])
            if remainsDelivered { delivered.delivered.insert("m-1") }
            harness.presenter.completeDeferred()

            XCTAssertEqual(delivered.asked, ["m-1", "m-1"])
            XCTAssertEqual(harness.presenter.posted.map(\.title), ["Fallback"])
            XCTAssertEqual(harness.presenter.replacements.map { $0.1.title }, remainsDelivered ? ["Opened"] : [])
        }
    }

    func testKindRevealedByFetchGoesToOtpIntakeAndRemovesItsFallback() throws {
        guard #available(iOS 17, *) else { throw XCTSkip("CryptoKit HPKE requires iOS 17") }
        let executor = RelayFetchQueue()
        let fetcher = RelayFetcher()
        let runtime = makeRuntime(executor: executor, fetcher: fetcher)
        fetcher.envelope = try makeEnvelope(runtime: runtime, otp: true)
        let delivered = FakeDeliveredNotifications()
        let hints = StateRecorder()
        let harness = makeHarness(delivered: delivered, e2ee: runtime) { hint in
            hints.record(hint)
            return true
        }
        harness.presenter.defersCompletions = true
        harness.handshake()
        harness.deliverMessage(frame(["sinch.push.fetch": "secret"]))
        XCTAssertTrue(hints.messages.isEmpty)

        executor.run()

        let hint = try XCTUnwrap(hints.messages.first)
        XCTAssertEqual(hint.metadata["sinch.push.kind"], "otp")
        assertStripped(hint)
        XCTAssertEqual(harness.recorder.messages.map(\.title), ["Fallback"])
        XCTAssertTrue(harness.client.currentPendingMessages.isEmpty)
        XCTAssertTrue(harness.store.messages.isEmpty)
        delivered.delivered.insert("m-1")
        harness.presenter.completeDeferred()
        XCTAssertTrue(delivered.delivered.isEmpty)
        XCTAssertTrue(harness.presenter.replacements.isEmpty)
        XCTAssertEqual(hints.messages.count, 1)
    }

    func testFetchRevealedOtpIsAnOrdinaryRelayUpdateWhenIntakeIsDisabled() throws {
        guard #available(iOS 17, *) else { throw XCTSkip("CryptoKit HPKE requires iOS 17") }
        let executor = RelayFetchQueue()
        let fetcher = RelayFetcher()
        let runtime = makeRuntime(executor: executor, fetcher: fetcher)
        fetcher.envelope = try makeEnvelope(runtime: runtime, otp: true)
        let harness = makeHarness(e2ee: runtime, consumeOtpHint: { _ in false })
        harness.handshake()
        harness.deliverMessage(frame(["sinch.push.fetch": "secret"]))

        executor.run()

        XCTAssertEqual(harness.recorder.messages.map(\.title), ["Fallback", "Fallback"])
        assertStripped(try XCTUnwrap(harness.recorder.messages.last))
        XCTAssertEqual(harness.client.currentPendingMessages.first?.title, "Fallback")
    }

    func testDismissalInvalidatesPendingReplacementEvenWhenLookupStillFindsTheFallback() throws {
        guard #available(iOS 17, *) else { throw XCTSkip("CryptoKit HPKE requires iOS 17") }
        let executor = RelayFetchQueue()
        let fetcher = RelayFetcher()
        let runtime = makeRuntime(executor: executor, fetcher: fetcher)
        fetcher.envelope = try makeEnvelope(runtime: runtime)
        let delivered = FakeDeliveredNotifications()
        let harness = makeHarness(delivered: delivered, e2ee: runtime)
        harness.handshake()
        harness.deliverMessage(frame(["sinch.push.fetch": "secret"]))
        delivered.delivered = ["m-1"]
        delivered.answersInline = false

        executor.run()
        XCTAssertEqual(delivered.asked, ["m-1", "m-1"])
        harness.client.report(messageId: "m-1", status: .dismissed)
        delivered.flush()

        XCTAssertTrue(harness.presenter.replacements.isEmpty)
        XCTAssertEqual(harness.recorder.messages.map(\.title), ["Fallback", "Opened"])
        XCTAssertTrue(harness.reports.contains { $0.status == .dismissed })
    }

    func testHintResultCannotReplaceFallbackAfterIdentityChangesDuringLookup() throws {
        guard #available(iOS 17, *) else { throw XCTSkip("CryptoKit HPKE requires iOS 17") }
        let executor = RelayFetchQueue()
        let fetcher = RelayFetcher()
        let epoch = OSAllocatedUnfairLock(initialState: 0)
        let runtime = makeRuntime(executor: executor, fetcher: fetcher, epoch: { epoch.withLock { $0 } })
        fetcher.envelope = try makeEnvelope(runtime: runtime)
        let delivered = FakeDeliveredNotifications()
        let harness = makeHarness(delivered: delivered, e2ee: runtime)
        harness.handshake()
        harness.deliverMessage(frame(["sinch.push.fetch": "secret"]))
        delivered.delivered = ["m-1"]
        delivered.answersInline = false

        executor.run()
        epoch.withLock { $0 += 1 }
        delivered.flush()

        XCTAssertEqual(harness.presenter.posted.map(\.title), ["Fallback"])
        XCTAssertTrue(harness.presenter.replacements.isEmpty)
    }

    func testExtensionMarkSuppressesRelayAndAllowsTheAPNsPresentation() {
        let shared = SharedSeenStore(container: ReportContainer(appGroup: "group.test", directory: directory))
        shared.markSeen("m-1", channel: .apns)
        let store = FakeSocketStateStore(seen: ["legacy", "m-1"])
        let registry = SeenMessageRegistry(store: store, shared: shared)
        let harness = makeHarness(store: store, registry: registry)
        harness.handshake()
        XCTAssertEqual(registry.snapshot, ["legacy", "m-1"])
        XCTAssertEqual(shared.channel(of: "m-1"), .apns)
        store.saveSeenMessageIDs(["late-legacy"])
        XCTAssertEqual(SeenMessageRegistry(store: store, shared: shared).snapshot, ["legacy", "m-1"])

        harness.deliverMessage(frame([:]))

        XCTAssertEqual(harness.reports.map(\.status), [.delivered])
        XCTAssertTrue(harness.recorder.messages.isEmpty)
        XCTAssertTrue(harness.presenter.posted.isEmpty)
        let decider = PushPresentationDecider(registry: registry)
        XCTAssertEqual(decider.decide(userInfo: [PushMessageIdentity.metadataKey: "m-1"], requestIdentifier: nil), .present)
    }

    private func makeRuntime(
        mode: SinchE2eeMode = .notificationExtension,
        executor: RelayFetchQueue = RelayFetchQueue(),
        fetcher: RelayFetcher = RelayFetcher(),
        epoch: @escaping @Sendable () -> Int = { 0 }
    ) -> E2eeRuntime {
        let runtime = E2eeRuntime(
            container: ReportContainer(directory: directory),
            canDecryptInBackground: { mode != .off }, mode: { mode },
            pendingEvents: { [] }, identityEpoch: epoch, reportBaseURL: { URL(string: "https://push.test") },
            failureSink: { _, _ in
                XCTFail("Relay failures use the socket")
                return false
            },
            executor: executor, makeFetcher: { _ in fetcher },
            defaults: UserDefaults(suiteName: suites)!, now: { Date(timeIntervalSince1970: 1) }, log: { _ in }
        )
        XCTAssertTrue(runtime.bindOwner("relay-test-owner", activate: true))
        return runtime
    }

    private func frame(_ sealed: [String: String]) -> Sinch_Push_Delivery_V1beta1_Ws_PooledMessage {
        var pooled = pooledMessage(messageID: "m-1")
        pooled.pushNotification.alert.title = "Fallback"
        pooled.pushNotification.metadata = sealed.merging([
            "owner": "sinch",
            "sinch.push.message_id": "m-1",
            "sinch.push.subscriber_id": "subscriber"
        ]) { current, _ in current }
        return pooled
    }

    @available(iOS 17, *)
    private func makeEnvelope(runtime: E2eeRuntime, otp: Bool = false) throws -> Data {
        let key = Curve25519.KeyAgreement.PrivateKey()
        let identity = E2eeIdentity(appId: "app-1", installationId: "installation-1", userId: "user-1")
        let kid = Data(SHA256.hash(data: key.publicKey.rawRepresentation).prefix(E2eeEnvelope.kidLength))
        XCTAssertTrue(runtime.keyStore.write([E2eeKeyRecord(
            kid: E2eeBase64URL.encode(kid), sk: key.rawRepresentation, state: .current, createdAt: 1,
            registeredAt: 1, appId: identity.appId, installationId: identity.installationId, userHash: identity.userHash
        )]))
        var header = Data([E2eeEnvelope.version, E2eeEnvelope.suite])
        header.append(kid)
        header.append(contentsOf: [1, 115]) // sid = "s"
        let info = try XCTUnwrap(E2eeEnvelope.info(
            appId: identity.appId, installationId: identity.installationId, header: header
        ))
        let suite = HPKE.Ciphersuite(kem: .Curve25519_HKDF_SHA256, kdf: .HKDF_SHA256, aead: .chaChaPoly)
        var sender = try HPKE.Sender(recipientKey: key.publicKey, ciphersuite: suite, info: info)
        var content = field(1, Data("Opened".utf8))
        if otp {
            content.append(field(4, field(1, Data("sinch.push.kind".utf8)) + field(2, Data("otp".utf8))))
            content.append(field(4, field(1, Data(OtpPushHint.codeKey.utf8)) + field(2, Data("123456".utf8))))
        }
        content.append(contentsOf: [0x28, 1]) // sealed_at_unix_seconds
        return header + sender.encapsulatedKey + (try sender.seal(content, authenticating: Data()))
    }

    /// The length-delimited fields of this small protobuf fixture all fit in one-byte tags and lengths.
    private func field(_ number: UInt8, _ content: Data) -> Data {
        Data([number << 3 | 2, UInt8(content.count)]) + content
    }

    private func assertStripped(_ event: SocketMessageEvent, file: StaticString = #filePath, line: UInt = #line) {
        for key in ["sinch.push.enc", "sinch.push.fetch", "sinch.push.kid", OtpPushHint.codeKey, E2eeRuntime.notificationOwnerKey] {
            XCTAssertNil(event.metadata[key], key, file: file, line: line)
        }
    }
}

private final class RelayFetchQueue: E2eeFetchExecuting, @unchecked Sendable {
    private(set) var work: [@Sendable () -> Void] = []

    func submit(_ work: @escaping @Sendable () -> Void) { self.work.append(work) }

    func run() {
        let queued = work
        work.removeAll()
        queued.forEach { $0() }
    }
}

private final class RelayFetcher: SealedMessageFetcher, @unchecked Sendable {
    var envelope: Data?
    private(set) var tokens: [String] = []

    func fetchEnvelope(token: String) -> Data? {
        tokens.append(token)
        return envelope
    }
}
