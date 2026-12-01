import Foundation
import UserNotifications
import os

/// A fetcher that can be told to stop: the extension's `timeWillExpire` and its 20 s hard stop end a fetch in flight.
package protocol CancellableSealedMessageFetcher: SealedMessageFetcher {
    func cancel()
}

extension GRPCWebSealedMessageFetcher: CancellableSealedMessageFetcher {}

@available(iOS 17, macOS 14, *)
extension SinchPushNotificationExtension {

    /// What the extension did with a push, for the host's own log (`Session.outcome`).
    public enum Outcome: Sendable, Equatable {
        /// Not a sealed push: handed back untouched (and the delivery handled as before).
        case notSealed
        /// Opened: the content shows the decrypted title and body, and `userInfo["sinch.push.dec"]` is `"1"`.
        case opened
        /// Not opened: the content keeps the original fallback text. `code` is the lowercase code of CONTRACT E17
        /// (`no_key`, `decrypt_failed`, `fetch_failed`, ...), never a key, plaintext or envelope text.
        case failed(code: String)
    }

    /// The seams of a session, replaced by tests.
    package struct SessionEnvironment: Sendable {
        package var makeFetcher: @Sendable (URL) -> any CancellableSealedMessageFetcher
        /// Runs the work of a push off the calling thread.
        package var run: @Sendable (@escaping @Sendable () -> Void) -> Void
        /// Calls the work after the delay; returns a closure that cancels it.
        package var after: @Sendable (TimeInterval, @escaping @Sendable () -> Void) -> (@Sendable () -> Void)
        package var now: @Sendable () -> Date
        package var log: @Sendable (String) -> Void
        /// The hard stop: the fallback content is handed back this long after the push arrived (E13). The default, 20 s, stays
        /// well inside the system's budget for an extension (about 30 s).
        package var hardStop: TimeInterval

        package init(makeFetcher: @escaping @Sendable (URL) -> any CancellableSealedMessageFetcher,
                     run: @escaping @Sendable (@escaping @Sendable () -> Void) -> Void,
                     after: @escaping @Sendable (TimeInterval, @escaping @Sendable () -> Void) -> (@Sendable () -> Void),
                     now: @escaping @Sendable () -> Date, log: @escaping @Sendable (String) -> Void,
                     hardStop: TimeInterval = 20) {
            self.makeFetcher = makeFetcher
            self.run = run
            self.after = after
            self.now = now
            self.log = log
            self.hardStop = hardStop
        }

        package static let live = SessionEnvironment(
            makeFetcher: { GRPCWebSealedMessageFetcher(baseURL: $0) },
            run: { work in DispatchQueue.global(qos: .userInitiated).async(execute: work) },
            after: { delay, work in
                // `DispatchWorkItem.cancel()` is thread-safe and the item is never reassigned.
                nonisolated(unsafe) let item = DispatchWorkItem(block: work)
                DispatchQueue.global(qos: .userInitiated).asyncAfter(deadline: .now() + delay, execute: item)
                return { item.cancel() }
            },
            now: { Date() },
            log: { line in Logger(subsystem: "com.sinch.pushsdk", category: "nse-e2ee").info("\(line, privacy: .public)") })
    }

    /// One delivered request. The service extension keeps it for `serviceExtensionTimeWillExpire`; everything a request
    /// needs lives here, so a reused extension process, or two requests alive at once, never share a handler or a task.
    ///
    /// The content handler runs exactly once: the decrypt completion, the fetch completion, the 20 s hard stop and
    /// ``timeWillExpire()`` race, one wins and the others do nothing.
    public final class Session: @unchecked Sendable {
        private struct State {
            var finished = false
            var outcome: Outcome?
            var cancelFetch: (@Sendable () -> Void)?
            var cancelHardStop: (@Sendable () -> Void)?
            var ownerStamp: String?
            /// A fetch is running now (set while the decryptor waits for the fetcher).
            var fetchInProgress = false
        }

        private let state = OSAllocatedUnfairLock(initialState: State())
        private let original: UNNotificationContent
        private let contentHandler: @Sendable (UNNotificationContent) -> Void
        private let container: ReportContainer
        private let environment: SessionEnvironment
        private let ownerLease: NotificationOwnerLease

        fileprivate init(original: UNNotificationContent, container: ReportContainer, environment: SessionEnvironment,
                         contentHandler: @escaping @Sendable (UNNotificationContent) -> Void) {
            self.original = original
            self.container = container
            self.environment = environment
            self.ownerLease = NotificationOwnerLease(container: container)
            self.contentHandler = contentHandler
        }

        /// What was done with the push, set before the content handler runs; `nil` until then. For the host's log.
        public var outcome: Outcome? { state.withLock { $0.outcome } }

        /// Hands back the best content so far, the original fallback text, and cancels the fetch. Does nothing
        /// when the content handler already ran.
        ///
        /// The failure it records is `fetch_failed` when a fetch was in progress, and `decrypt_failed` otherwise (the open
        /// itself did not finish in time): R12.
        public func timeWillExpire() {
            expire()
        }

        /// The code of an open the clock ended: the fetch when one was running, the decrypt otherwise.
        private func expire() {
            let (fetching, stamp) = state.withLock { ($0.fetchInProgress, $0.ownerStamp) }
            finishFailed(code: (fetching ? E2eeFailureCode.fetchFailed : E2eeFailureCode.decryptFailed).rawValue,
                         ownerStamp: stamp)
        }

        // MARK: Flow

        fileprivate func start() {
            let userInfo = original.userInfo
            guard userInfo[E2eeDecryptor.encKey] != nil || userInfo[E2eeDecryptor.fetchKey] != nil else {
                finish(original, outcome: .notSealed)
                return
            }
            guard let ownerStamp = ownerLease.read() else {
                finish(original, outcome: .failed(code: E2eeFailureCode.noKey.rawValue))
                return
            }
            state.withLock { $0.ownerStamp = ownerStamp }
            let cancelHardStop = environment.after(environment.hardStop) { [self] in
                expire()
            }
            let alreadyDone = state.withLock { state -> Bool in
                guard !state.finished else { return true }
                state.cancelHardStop = cancelHardStop
                return false
            }
            if alreadyDone {
                cancelHardStop()
                return
            }
            let payload = Self.stringPayload(userInfo)
            environment.run { [self] in open(payload: payload, ownerStamp: ownerStamp) }
        }

        private func open(payload: [String: String], ownerStamp: String) {
            guard state.withLock({ !$0.finished }) else { return }
            let keys = SharedFileE2eeKeyStore(container: container)
            var fetcher: (any SealedMessageFetcher)?
            if payload[E2eeDecryptor.fetchKey] != nil, container.isShared,
               let baseURL = SharedReportCredentialsStore(container: container).read()?.reportBaseURL {
                // Only the base URL of the mirror is needed: the token of the hint is the credential, so an expired
                // access token no longer matters. A missing or cleared mirror leaves no fetcher: `fetch_failed` at once.
                let made = environment.makeFetcher(baseURL)
                fetcher = FetchProgressFetcher(wrapping: made) { [state] running in
                    state.withLock { $0.fetchInProgress = running }
                }
                let cancel: @Sendable () -> Void = { made.cancel() }
                let finished = state.withLock { state -> Bool in
                    guard !state.finished else { return true }
                    state.cancelFetch = cancel
                    return false
                }
                if finished {
                    made.cancel()
                    return
                }
            }
            let decryptor = E2eeDecryptor(keys: keys, fetcher: fetcher, now: environment.now, log: environment.log)
            switch decryptor.openDetailed(source: .nse, payload: payload) {
            case .success(let opened):
                finishOpened(opened, payload: payload, ownerStamp: ownerStamp)
            case .failure(let failure):
                finishFailed(code: failure.code.rawValue, transient: failure.transient, ownerStamp: ownerStamp)
            }
        }

        private func finishOpened(_ opened: E2eeOpened, payload: [String: String], ownerStamp: String) {
            let content = (original.mutableCopy() as? UNMutableNotificationContent) ?? UNMutableNotificationContent()
            var userInfo = original.userInfo
            for key in [E2eeDecryptor.encKey, E2eeDecryptor.fetchKey, E2eeDecryptor.kidKey, E2eeDecryptor.otpCodeKey] {
                userInfo.removeValue(forKey: key)
            }
            let normalised = E2eeDecryptor.normalise(payload: payload, opened: opened, dropOtpCode: true)
            let kindKey = "sinch.push.kind"
            let otpModeKey = "sinch.push.otp.mode"
            // The OTP screen retrieves the request separately. Keep the generic alert and only its routing metadata.
            if normalised[kindKey] == "otp" {
                for key in ["title", "body", "imageUrl", otpModeKey] { userInfo.removeValue(forKey: key) }
                userInfo[kindKey] = "otp"
                if let mode = normalised[otpModeKey], mode == "approve" || mode == "code" {
                    userInfo[otpModeKey] = mode
                }
                userInfo[E2eeDecryptor.decKey] = "1"
            } else {
                // Empty fields keep their fallback. The system keeps its own `aps` dictionary.
                if !opened.content.title.isEmpty { content.title = opened.content.title }
                if !opened.content.body.isEmpty { content.body = opened.content.body }
                for (key, value) in normalised where key != "aps" { userInfo[key] = value }
            }
            userInfo[NotificationOwnerLease.stampKey] = ownerStamp
            content.userInfo = userInfo

            let isCurrent = ownerLease.performIfCurrent(ownerStamp) {
                let delivered = finish(content, outcome: .opened) { [container] in
                    // An open that lost to expiry never reached the content handler.
                    EncSet(container: container).insert(opened.enc)
                    if let id = payload[PayloadKey.messageID], !id.isEmpty {
                        SharedSeenStore(container: container).markSeen(id, channel: .apns)
                    }
                }
                if !delivered { environment.log("e2ee nse opened after the content was handed back") }
            }
            if !isCurrent {
                finish(original, outcome: .failed(code: E2eeFailureCode.noKey.rawValue))
            }
        }

        private func finishFailed(code: String, transient: Bool = false, ownerStamp: String?) {
            let payload = Self.stringPayload(original.userInfo)
            finish(original, outcome: .failed(code: code)) { [container, ownerLease] in
                guard let ownerStamp, let message = payload[PayloadKey.messageID], let subscriber = payload[PayloadKey.subscriberID],
                      !message.isEmpty, !subscriber.isEmpty else { return }
                // The app reports this after DELIVERED. A retired owner leaves no report.
                ownerLease.performIfCurrent(ownerStamp) {
                    PendingE2eeFailureStore(container: container)
                        .append(messageId: message, subscriberId: subscriber, code: code, transient: transient)
                }
            }
        }

        /// Hands `content` to the content handler once. `beforeHandler` runs only for the winner, before the handler.
        @discardableResult
        private func finish(_ content: UNNotificationContent, outcome: Outcome,
                            beforeHandler: (@Sendable () -> Void)? = nil) -> Bool {
            let cancels = state.withLock { state -> [(@Sendable () -> Void)?]? in
                guard !state.finished else { return nil }
                state.finished = true
                state.outcome = outcome
                let cancels = [state.cancelFetch, state.cancelHardStop]
                state.cancelFetch = nil
                state.cancelHardStop = nil
                return cancels
            }
            guard let cancels else { return false }
            for cancel in cancels { cancel?() }
            beforeHandler?()
            if outcome != .notSealed, content.userInfo[E2eeDecryptor.otpCodeKey] != nil {
                let sanitised = content.mutableCopy() as! UNMutableNotificationContent
                var userInfo = content.userInfo
                userInfo.removeValue(forKey: E2eeDecryptor.otpCodeKey)
                sanitised.userInfo = userInfo
                contentHandler(sanitised)
            } else {
                contentHandler(content)
            }
            return true
        }

        /// The string-valued top-level entries of a push: what the opener and the report keys read.
        fileprivate static func stringPayload(_ userInfo: [AnyHashable: Any]) -> [String: String] {
            var payload: [String: String] = [:]
            for (key, value) in userInfo {
                if let key = key as? String, let value = value as? String { payload[key] = value }
            }
            return payload
        }
    }

    /// Opens a sealed push and hands the request's content to `contentHandler` (CONTRACT 3.2): the decrypted title and
    /// body, or the original fallback text when anything fails. Call it first thing in
    /// `UNNotificationServiceExtension.didReceive(_:withContentHandler:)`, keep the returned ``Session`` and call
    /// ``Session/timeWillExpire()`` from `serviceExtensionTimeWillExpire`:
    ///
    /// ```swift
    /// override func didReceive(_ request: UNNotificationRequest,
    ///                          withContentHandler handler: @escaping (UNNotificationContent) -> Void) {
    ///     session = SinchPushNotificationExtension.didReceive(request, appGroup: group, contentHandler: handler)
    /// }
    /// override func serviceExtensionTimeWillExpire() { session?.timeWillExpire() }
    /// ```
    ///
    /// The delivery report is handed to the background upload first, exactly as ``didReceive(_:appGroup:)`` does, so a
    /// decrypt problem never costs a delivery report; the content handler runs exactly once. A push that is not sealed
    /// is handed back untouched. Sealed OTP pushes keep the generic alert and omit the code from `userInfo`. A hint to fetch (`sinch.push.fetch`) is fetched with the push's own token, no Chat JWT
    /// is needed. A failure is kept for the app, which reports it on its next run.
    ///
    /// The handler is the plain closure the system hands to `didReceive(_:withContentHandler:)`: it needs no `@Sendable`
    /// (the system's own parameter is not), and the session calls it exactly once, from any thread.
    ///
    /// - Returns: The session of this request.
    @discardableResult
    public static func didReceive(_ request: UNNotificationRequest, appGroup: String,
                                  contentHandler: @escaping (UNNotificationContent) -> Void) -> Session {
        let boxed = UncheckedContentHandler(contentHandler)
        return start(request, container: ReportContainer(appGroup: appGroup), environment: .live,
              contentHandler: { boxed.call($0) }) {
            BackgroundReportUploader(identifier: BackgroundReportUploader.makeExtensionIdentifier(),
                                     container: $0, invalidatesSessionAfterUpload: true)
        }
    }

    /// The system's content handler, which is not `Sendable`, carried to whichever thread finishes the request. The session
    /// calls it once and only once, so nothing else touches it.
    private final class UncheckedContentHandler: @unchecked Sendable {
        private let handler: (UNNotificationContent) -> Void
        init(_ handler: @escaping (UNNotificationContent) -> Void) { self.handler = handler }
        func call(_ content: UNNotificationContent) { handler(content) }
    }

    /// The same over a container, an environment and an uploader the caller supplies. Tests use it.
    package static func start(_ request: UNNotificationRequest, container: ReportContainer, environment: SessionEnvironment,
                              contentHandler: @escaping @Sendable (UNNotificationContent) -> Void,
                              uploader: (ReportContainer) -> BackgroundReportUploader) -> Session {
        // (1) The delivery report first, unchanged: nothing below can cost it.
        _ = didReceive(userInfo: request.content.userInfo, container: container, uploader: uploader)
        let session = Session(original: request.content, container: container, environment: environment,
                              contentHandler: contentHandler)
        session.start()
        return session
    }
}

/// Tells the session when a fetch starts and ends, so an expiry knows whether it interrupted one (R12).
private final class FetchProgressFetcher: SealedMessageFetcher, @unchecked Sendable {
    private let inner: any CancellableSealedMessageFetcher
    private let progress: @Sendable (Bool) -> Void

    init(wrapping inner: any CancellableSealedMessageFetcher, progress: @escaping @Sendable (Bool) -> Void) {
        self.inner = inner
        self.progress = progress
    }

    func fetchEnvelope(token: String) -> Data? {
        progress(true)
        defer { progress(false) }
        return inner.fetchEnvelope(token: token)
    }
}
