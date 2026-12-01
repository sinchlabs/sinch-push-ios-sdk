import CryptoKit
import Foundation
import SinchPushSDKNotificationExtension
import UserNotifications
import XCTest

@available(iOS 17, macOS 14, *)
final class E2eeNotificationExtensionTests: XCTestCase {
    private var vectors: NotificationE2eeVectors!
    private var container: ReportContainer!
    private let baseURL = URL(string: "https://push.test")!
    private let ownerStamp = "test-owner-stamp"

    override func setUpWithError() throws {
        if #unavailable(iOS 17, macOS 14) { throw XCTSkip("CryptoKit HPKE is unavailable") }
        vectors = try NotificationE2eeVectors.load()
        container = makeTestContainer()
        XCTAssertTrue(NotificationOwnerLease(container: container).publish(ownerStamp))
    }

    override func tearDown() {
        if let directory = container?.directory { try? FileManager.default.removeItem(at: directory) }
        super.tearDown()
    }

    func testSharedVectorsOpenOrFailWithTheExpectedCode() throws {
        for vector in vectors.cases {
            let keys = try vectors.keys([vector.recipient], appId: vector.appId, installationId: vector.installationId)
            let opener = E2eeDecryptor(keys: FixedKeys(keys: keys), now: vectors.clock)
            let opened = try opener.open(source: .nse, payload: [E2eeDecryptor.encKey: vector.envelopeText]).get()
            XCTAssertEqual(opened.content, vector.content, vector.name)
        }
        for vector in vectors.negative {
            let keys = try vectors.keys(vector.keysHeld, appId: vector.appId, installationId: vector.installationId)
            let opener = E2eeDecryptor(keys: FixedKeys(keys: keys), now: vectors.clock)
            guard case .failure(let code) = opener.open(source: .nse, payload: [E2eeDecryptor.encKey: vector.envelopeText]) else {
                XCTFail("Unexpected success for \(vector.name)")
                continue
            }
            XCTAssertEqual(code.rawValue, vector.expect, vector.name)
        }
    }

    func testReportOnlyAndOptInHandlingOfAnUnsealedOtpHint() throws {
        writeCredentials()
        let payload = ["sinch.push.kind": "otp", E2eeDecryptor.otpCodeKey: "legacy-code"]
        let reportOnly = FakeReportUploadSession()
        XCTAssertTrue(SinchPushNotificationExtension.didReceive(userInfo: request(payload).content.userInfo,
                                                                 container: container) { self.uploader($0, session: reportOnly) })
        XCTAssertEqual(reportOnly.started.count, 1)

        let upload = FakeReportUploadSession()
        let output = ContentRecorder()
        let session = receive(payload, output: output, upload: upload)
        session.timeWillExpire()
        XCTAssertEqual(session.outcome, .notSealed)
        XCTAssertEqual(upload.started.count, 1)
        XCTAssertEqual(output.contents.count, 1)
        let content = try XCTUnwrap(output.contents.first)
        XCTAssertEqual(content.title, "Fallback")
        XCTAssertEqual(content.userInfo["sinch.push.kind"] as? String, "otp")
        XCTAssertEqual(content.userInfo[E2eeDecryptor.otpCodeKey] as? String, "legacy-code")
    }

    func testInlineOpenedOtpKeepsGenericAlertAndOnlyRoutingMetadata() throws {
        let vector = try vector(named: "inline_ulid")
        let key = try seedKey(for: vector)
        var payloadBytes = Data([0x0A, 0x04]) + Data("Code".utf8)
        payloadBytes += Data([0x12, 0x06]) + Data("123456".utf8)
        payloadBytes += Data([0x28, 0x01])
        for (key, value) in [(E2eeDecryptor.otpCodeKey, "123456"), ("sinch.push.kind", "otp"),
                             ("sinch.push.otp.mode", "code"), ("private-message", "secret")] {
            let entry = Data([0x0A, UInt8(key.utf8.count)]) + Data(key.utf8)
                + Data([0x12, UInt8(value.utf8.count)]) + Data(value.utf8)
            payloadBytes.append(contentsOf: [0x22, UInt8(entry.count)])
            payloadBytes.append(entry)
        }
        let parsed = try E2eeEnvelope.parse(text: vector.envelopeText).get()
        let info = try XCTUnwrap(E2eeEnvelope.info(appId: key.appId, installationId: key.installationId, header: parsed.header))
        let privateKey = try Curve25519.KeyAgreement.PrivateKey(rawRepresentation: key.privateKey)
        let suite = HPKE.Ciphersuite(kem: .Curve25519_HKDF_SHA256, kdf: .HKDF_SHA256, aead: .chaChaPoly)
        var sender = try HPKE.Sender(recipientKey: privateKey.publicKey, ciphersuite: suite, info: info)
        let cipher = try sender.seal(payloadBytes, authenticating: Data())
        let sealed = E2eeBase64URL.encode(parsed.header + sender.encapsulatedKey + cipher)

        let output = ContentRecorder()
        let session = receive([E2eeDecryptor.encKey: sealed, E2eeDecryptor.otpCodeKey: "654321"], output: output,
                              now: { Date(timeIntervalSince1970: 2) })
        session.timeWillExpire()
        XCTAssertEqual(session.outcome, .opened)
        XCTAssertEqual(output.contents.count, 1)
        let content = try XCTUnwrap(output.contents.first)
        XCTAssertEqual(content.title, "Fallback")
        XCTAssertEqual(content.body, "Open the app")
        XCTAssertEqual(content.categoryIdentifier, "sinch")
        XCTAssertEqual(content.userInfo["sinch.push.kind"] as? String, "otp")
        XCTAssertEqual(content.userInfo[E2eeDecryptor.decKey] as? String, "1")
        XCTAssertNil(content.userInfo[E2eeDecryptor.encKey])
        XCTAssertNil(content.userInfo[E2eeDecryptor.otpCodeKey])
        XCTAssertNil(content.userInfo["private-message"])
        XCTAssertNil(content.userInfo["body"])
        XCTAssertEqual(content.userInfo["sinch.push.otp.mode"] as? String, "code")
        XCTAssertEqual(content.userInfo[NotificationOwnerLease.stampKey] as? String, ownerStamp)
        XCTAssertNotNil(content.userInfo["aps"])
    }

    func testHintOpensUsingItsTokenWhenTheMirroredAccessTokenHasExpired() throws {
        let vector = try vector(named: "inline_ulid")
        _ = try seedKey(for: vector)
        writeCredentials(token: "e30.eyJleHAiOjF9.sig")
        let envelope = try E2eeEnvelope.parse(text: vector.envelopeText).get()
        let fetcher = TestFetcher(response: envelope.header + envelope.enc + envelope.ciphertext)
        let output = ContentRecorder()
        let session = receive([E2eeDecryptor.fetchKey: "fetch-token"], output: output, fetcher: fetcher)

        XCTAssertEqual(fetcher.tokens, ["fetch-token"])
        XCTAssertEqual(session.outcome, .opened)
        let content = try XCTUnwrap(output.contents.first)
        XCTAssertEqual(content.title, vector.content.title)
        XCTAssertEqual(content.body, vector.content.body)
        XCTAssertNil(content.userInfo[E2eeDecryptor.fetchKey])
        XCTAssertEqual(SharedSeenStore(container: container).channel(of: "message"), .apns)
        XCTAssertTrue(EncSet(container: container).contains(envelope.enc))
    }

    func testFetchIsSkippedBeforeKeyExistsAndFallbackIsKept() throws {
        writeCredentials()
        let fetcher = TestFetcher()
        let output = ContentRecorder()
        let session = receive([E2eeDecryptor.fetchKey: "fetch-token", E2eeDecryptor.otpCodeKey: "123456"],
                              output: output, fetcher: fetcher)
        XCTAssertTrue(fetcher.tokens.isEmpty)
        XCTAssertEqual(session.outcome, .failed(code: "no_key"))
        let content = try XCTUnwrap(output.contents.first)
        XCTAssertEqual(content.title, "Fallback")
        XCTAssertEqual(content.body, "Open the app")
        XCTAssertNil(content.userInfo[E2eeDecryptor.otpCodeKey])
        XCTAssertEqual(PendingE2eeFailureStore(container: container).take().map(\.code), ["no_key"])
    }

    func testExpiryAndHardStopEachFinishOnlyOnceAndCancelAnInFlightFetch() throws {
        let vector = try vector(named: "inline_ulid")
        _ = try seedKey(for: vector)
        let envelope = try E2eeEnvelope.parse(text: vector.envelopeText).get()
        writeCredentials()

        for stop in [false, true] {
            let timer = ManualTimer()
            // The transport can have a successful reply already buffered when cancellation lands.
            let fetcher = TestFetcher(response: envelope.header + envelope.enc + envelope.ciphertext, blocked: true)
            let output = ContentRecorder()
            let worker = DispatchGroup()
            let environment = SinchPushNotificationExtension.SessionEnvironment(
                makeFetcher: { _ in fetcher },
                run: { action in DispatchQueue.global().async(group: worker, execute: action) },
                after: { _, action in timer.schedule(action) }, now: vectors.clock, log: { _ in })
            let payload = [E2eeDecryptor.fetchKey: "token", E2eeDecryptor.otpCodeKey: "123456"]
            let session = SinchPushNotificationExtension.start(request(payload),
                                                               container: container, environment: environment,
                                                               contentHandler: output.record) { self.uploader($0) }
            XCTAssertEqual(fetcher.entered.wait(timeout: .now() + 2), .success)
            if stop { timer.fire() } else { session.timeWillExpire() }
            session.timeWillExpire()
            XCTAssertTrue(fetcher.cancelled)
            XCTAssertEqual(worker.wait(timeout: .now() + 2), .success)
            XCTAssertEqual(session.outcome, .failed(code: "fetch_failed"))
            XCTAssertEqual(output.contents.count, 1)
            let content = try XCTUnwrap(output.contents.first)
            XCTAssertEqual(content.title, "Fallback")
            XCTAssertNil(content.userInfo[E2eeDecryptor.otpCodeKey])
            XCTAssertFalse(EncSet(container: container).contains(envelope.enc))
            XCTAssertFalse(SharedSeenStore(container: container).contains("message"))
            XCTAssertEqual(PendingE2eeFailureStore(container: container).take().map(\.code), ["fetch_failed"])
        }
    }

    func testAnOwnerChangeDuringFetchKeepsFallbackAndWritesNoDedupeMarks() throws {
        let vector = try vector(named: "inline_ulid")
        _ = try seedKey(for: vector)
        let envelope = try E2eeEnvelope.parse(text: vector.envelopeText).get()
        writeCredentials()
        let fetcher = TestFetcher(response: envelope.header + envelope.enc + envelope.ciphertext, blocked: true)
        let worker = DispatchGroup()
        let output = ContentRecorder()
        let environment = SinchPushNotificationExtension.SessionEnvironment(
            makeFetcher: { _ in fetcher },
            run: { action in DispatchQueue.global().async(group: worker, execute: action) },
            after: { _, _ in {} }, now: vectors.clock, log: { _ in })
        let payload = [E2eeDecryptor.fetchKey: "token", E2eeDecryptor.otpCodeKey: "123456"]
        let session = SinchPushNotificationExtension.start(request(payload), container: container, environment: environment,
                                                           contentHandler: output.record) { self.uploader($0) }
        XCTAssertEqual(fetcher.entered.wait(timeout: .now() + 2), .success)
        let lease = NotificationOwnerLease(container: container)
        XCTAssertTrue(lease.publish(nil))
        XCTAssertNil(lease.read())
        XCTAssertTrue(lease.publish("next-owner"))
        fetcher.unblock()

        XCTAssertEqual(worker.wait(timeout: .now() + 2), .success)
        XCTAssertEqual(session.outcome, .failed(code: "no_key"))
        XCTAssertEqual(output.contents.count, 1)
        let content = try XCTUnwrap(output.contents.first)
        XCTAssertEqual(content.title, "Fallback")
        XCTAssertNil(content.userInfo[E2eeDecryptor.otpCodeKey])
        XCTAssertNil(content.userInfo[NotificationOwnerLease.stampKey])
        XCTAssertFalse(EncSet(container: container).contains(envelope.enc))
        XCTAssertFalse(SharedSeenStore(container: container).contains("message"))
        XCTAssertTrue(PendingE2eeFailureStore(container: container).take().isEmpty)
    }

    func testASealedPushWithoutALeaseKeepsFallbackAndDoesNotFetch() throws {
        XCTAssertTrue(NotificationOwnerLease(container: container).publish(nil))
        writeCredentials()
        let fetcher = TestFetcher()
        let output = ContentRecorder()
        let session = receive([E2eeDecryptor.fetchKey: "token", E2eeDecryptor.otpCodeKey: "123456"],
                              output: output, fetcher: fetcher)
        XCTAssertEqual(session.outcome, .failed(code: "no_key"))
        XCTAssertTrue(fetcher.tokens.isEmpty)
        let content = try XCTUnwrap(output.contents.first)
        XCTAssertEqual(content.title, "Fallback")
        XCTAssertNil(content.userInfo[E2eeDecryptor.otpCodeKey])
    }

    func testAKeyWriteReportsFailureWhenTheAtomicWriteCannotReplaceTheDestination() throws {
        let destination = try XCTUnwrap(container.directory).appendingPathComponent(SharedFileE2eeKeyStore.fileName)
        try FileManager.default.createDirectory(at: destination, withIntermediateDirectories: false)
        XCTAssertFalse(SharedFileE2eeKeyStore(container: container).write([]))
    }

    private func vector(named name: String) throws -> NotificationE2eeVectors.Case {
        try XCTUnwrap(vectors.cases.first { $0.name == name })
    }

    @discardableResult
    private func seedKey(for vector: NotificationE2eeVectors.Case) throws -> E2eeKey {
        let key = try XCTUnwrap(vectors.keys([vector.recipient], appId: vector.appId, installationId: vector.installationId).first)
        let record = E2eeKeyRecord(kid: E2eeBase64URL.encode(key.kid), sk: key.privateKey, state: .current,
                                   createdAt: 1, appId: key.appId, installationId: key.installationId, userHash: "fixture")
        XCTAssertTrue(SharedFileE2eeKeyStore(container: container).write([record]))
        return key
    }

    private func request(_ payload: [String: String]) -> UNNotificationRequest {
        let content = UNMutableNotificationContent()
        content.title = "Fallback"
        content.body = "Open the app"
        content.categoryIdentifier = "sinch"
        var info: [AnyHashable: Any] = ["aps": ["mutable-content": 1], "sinch.push.message_id": "message",
                                       "sinch.push.subscriber_id": "subscriber"]
        for (key, value) in payload { info[key] = value }
        content.userInfo = info
        return UNNotificationRequest(identifier: "apns", content: content, trigger: nil)
    }

    private func receive(_ payload: [String: String], output: ContentRecorder, upload: FakeReportUploadSession = .init(),
                         fetcher: TestFetcher = .init(), now: (@Sendable () -> Date)? = nil)
        -> SinchPushNotificationExtension.Session {
        let environment = SinchPushNotificationExtension.SessionEnvironment(
            makeFetcher: { _ in fetcher }, run: { $0() }, after: { _, _ in {} }, now: now ?? vectors.clock, log: { _ in })
        return SinchPushNotificationExtension.start(request(payload), container: container, environment: environment,
                                                    contentHandler: output.record) { self.uploader($0, session: upload) }
    }

    private func writeCredentials(token: String = "jwt") {
        SharedReportCredentialsStore(container: container).write(
            SharedReportCredentials(accessToken: token, reportBaseURL: baseURL, userId: "user", appId: "app"))
    }

    private func uploader(_ container: ReportContainer, session: FakeReportUploadSession = .init()) -> BackgroundReportUploader {
        BackgroundReportUploader(identifier: BackgroundReportUploader.makeExtensionIdentifier(), container: container,
                                 makeSession: { _ in session })
    }
}

private struct FixedKeys: E2eeKeyReader {
    let keys: [E2eeKey]
    func heldKeys() -> [E2eeKey] { keys }
}

private final class ContentRecorder: @unchecked Sendable {
    private let lock = NSLock()
    private var stored: [UNNotificationContent] = []
    var contents: [UNNotificationContent] { lock.withLock { stored } }
    func record(_ content: UNNotificationContent) { lock.withLock { stored.append(content) } }
}

private final class TestFetcher: CancellableSealedMessageFetcher, @unchecked Sendable {
    let entered = DispatchSemaphore(value: 0)
    private let gate = DispatchSemaphore(value: 0)
    private let lock = NSLock()
    private let response: Data?
    private let blocked: Bool
    private var requested: [String] = []
    private var stopped = false

    init(response: Data? = nil, blocked: Bool = false) {
        self.response = response
        self.blocked = blocked
    }

    var tokens: [String] { lock.withLock { requested } }
    var cancelled: Bool { lock.withLock { stopped } }

    func fetchEnvelope(token: String) -> Data? {
        lock.withLock { requested.append(token) }
        entered.signal()
        if blocked { _ = gate.wait(timeout: .now() + 5) }
        return response
    }

    func unblock() { gate.signal() }

    func cancel() {
        lock.withLock { stopped = true }
        unblock()
    }
}

private final class ManualTimer: @unchecked Sendable {
    private let lock = NSLock()
    private var work: (@Sendable () -> Void)?

    func schedule(_ action: @escaping @Sendable () -> Void) -> @Sendable () -> Void {
        lock.withLock { work = action }
        return { [weak self] in self?.clear() }
    }

    func fire() { lock.withLock { work }?() }
    private func clear() { lock.withLock { work = nil } }
}
