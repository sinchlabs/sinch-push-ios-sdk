import Foundation
import UserNotifications
import Combine
import SinchPushSDKNotificationExtension
import UIKit

public typealias IsHandled = Bool

@MainActor
public protocol SinchPush {
    /// Controls SDK verification screens and answers.
    var otp: SinchOtp { get }
    
    /// Sends device token to specific identity.
    /// - Parameters:
    ///     - token: token which is coming from method: `application(_:, didRegisterForRemoteNotificationsWithDeviceToken:)`
    func sendDeviceToken(_ token: Data)

    /// Handles a notification payload. Call it from `application(_:didReceiveRemoteNotification:fetchCompletionHandler:)`.
    /// A message the relay socket already delivered is handled without being shown again.
    /// - Returns: Whether the notification belongs to Sinch Chat SDK.
    func handleNotification(_ payload: [AnyHashable: Any]) -> IsHandled

    /// Handles a notification payload and, before returning, reports the delivery to Sinch. Call it from
    /// `application(_:didReceiveRemoteNotification:fetchCompletionHandler:)` and call the fetch completion handler
    /// after it returns, so a notification that wakes the app in the background is reported before the app is
    /// suspended. The call returns at most 20 seconds in total after it was made, the restore of the session and
    /// the hand-off to the upload included, and what could not be sent is kept for later.
    ///
    /// This also reports the deliveries of a cold launch in the background, when `setIdentity` has succeeded
    /// at least once and `initialize` ran at launch. The session of the last identity is restored here when the
    /// launch did not already do so. Nothing is reported before the first unlock after a device
    /// restart, as the Keychain and `UserDefaults` cannot be read yet.
    /// - Returns: Whether the notification belongs to Sinch Chat SDK.
    func handleBackgroundNotification(_ payload: [AnyHashable: Any]) async -> IsHandled

    /// Forwards `application(_:handleEventsForBackgroundURLSession:completionHandler:)`. The SDK uploads delivery
    /// reports with background `URLSession`s (also for the Notification Service Extension), and the system wakes the
    /// app to tell it they finished. Call this from that app delegate method; when it returns `true` the SDK has
    /// taken the completion handler and calls it once it has processed the events, otherwise handle the session yourself.
    /// - Parameters:
    ///   - identifier: The session identifier the system passed.
    ///   - completionHandler: The completion handler the system passed.
    /// - Returns: Whether the session belongs to the SDK.
    func handleEventsForBackgroundURLSession(identifier: String, completionHandler: @escaping () -> Void) -> Bool

    /// Handles notification response payload.
    /// - Returns: Information whenether the notification belongs to Sinch Chat SDK or not.
    func handleNotificationResponse(_ notificationResponse: UNNotificationResponse) -> IsHandled
    
    /// Handles a notification that is about to be presented.
    /// Returns `[]` for an APNs copy of a message the relay socket already delivered.
    /// - Returns: Presentation options, or `nil` when the notification is not a Sinch notification.
    func handleWillPresentNotification(_ notification: UNNotification) -> UNNotificationPresentationOptions?

    /// Asks user for notification permission.
    /// - Parameters:
    ///     - completion: Contains information about notification status.
    func askNotificationPermission(completion: @escaping (SinchSDKNotificationStatus) -> Void)

    /// Checks notification permission status.
    /// - Parameters:
    ///     - completion: Contains information about notification status.
    func checkPushPermission(completion: @escaping (SinchSDKNotificationStatus) -> Void)

    /// Asks user for notification permission.
    /// - Returns: Contains information about notification status.
    @available(iOS 13.0, *)
    func askNotificationPermission() -> AnyPublisher<SinchSDKNotificationStatus, Never>

    /// Checks notification permission status.
    /// - Returns: Contains information about notification status.
    @available(iOS 13.0, *)
    func checkPushPermission() -> AnyPublisher<SinchSDKNotificationStatus, Never>

    /// The push relay state. The relay is a WebSocket open only while the app is in the foreground.
    /// It starts after `setIdentity` succeeds, when `AppConfig.relay` is `.enabled` and the region has a relay URL.
    var socketState: SinchPushSocketState { get }

    /// Publishes every change of ``socketState`` on the main thread, and replays the current value.
    var socketStatePublisher: AnyPublisher<SinchPushSocketState, Never> { get }

    /// Publishes each message received over the relay socket once, on the main thread. Does not replay.
    /// The same message is also posted as a notification. See ``handleWillPresentNotification(_:)``.
    var socketMessagePublisher: AnyPublisher<SinchPushSocketMessage, Never> { get }

    /// Reports what happened to a relay notification. Reports are queued and sent once the relay is connected,
    /// so the call is safe in the background. Reports are dropped while no identity owns them.
    ///
    /// The SDK reports DELIVERED on receipt and DISPLAYED when it posts the notification, not when the user sees it.
    /// - Parameters:
    ///     - messageId: ``SinchPushSocketMessage/id`` of the message.
    ///     - status: What happened to the notification.
    func reportStatus(messageId: String, status: SinchPushMessageStatus)

    /// The installation identifier used by the push relay and push API. `nil` when it cannot be read or stored.
    var installationId: String? { get }

    /// Turns the push relay on or off at runtime, taking effect immediately. Persisted; on by default.
    ///
    /// Turning it off closes the socket and keeps it closed, and pushes then arrive through APNs only. Reports stay
    /// queued until the relay runs again. The switch is read at `setIdentity`, so it also applies before one.
    /// - Parameter enabled: `false` to turn the relay off. Setting the current value does nothing.
    func setRelayEnabled(_ enabled: Bool)

    /// The runtime switch set by ``setRelayEnabled(_:)``. Whether a socket runs is reported by ``socketState``.
    var isRelayEnabled: Bool { get }

}

/// The relay API was added to ``SinchPush`` after its first release. These defaults keep existing conformers compiling.
public extension SinchPush {
    var otp: SinchOtp { SinchOtp.shared }
    func handleEventsForBackgroundURLSession(identifier: String, completionHandler: @escaping () -> Void) -> Bool {
        false
    }

    func handleBackgroundNotification(_ payload: [AnyHashable: Any]) async -> IsHandled {
        handleNotification(payload)
    }

    var socketState: SinchPushSocketState {
        SinchPushSocketState(status: .idle, relayEnabled: false,
                             disabledReason: "not supported by this SinchPush implementation")
    }

    var socketStatePublisher: AnyPublisher<SinchPushSocketState, Never> {
        Just(socketState).eraseToAnyPublisher()
    }

    var socketMessagePublisher: AnyPublisher<SinchPushSocketMessage, Never> {
        Empty().eraseToAnyPublisher()
    }

    func reportStatus(messageId: String, status: SinchPushMessageStatus) {}

    var installationId: String? { nil }

    func setRelayEnabled(_ enabled: Bool) {}

    var isRelayEnabled: Bool { true }
}

@MainActor
final class DefaultSinchPush: SinchPush {
    private let pushNotificationhandler: PushNotificationHandler
    private let inAppPresenter: InAppMessagePresenting
    private let socketManager: PushSocketManager
    /// Cross-channel dedupe of APNs notifications, over the socket's registry.
    private let decider: PushPresentationDecider
    private let relaySettings: RelaySettings
    private let deliveryReporter: DeliveryReporting?
    /// Gives the reporter the session of the last identity when it has none, as a background launch has before `setIdentity`.
    private let restoreDeliveryReportSession: (@Sendable () async -> Void)?
    private let reportUploaders: ReportUploaders?
    let otp: SinchOtp
    private let otpCoordinator: OtpCoordinator?
    private let restoreOtpSession: (@MainActor () -> Void)?

    private let e2ee: E2eeRuntime?
    private let postLocalNotification: @Sendable (UNNotificationRequest, @escaping @Sendable (Bool) -> Void) -> Void
    private let removeRetiredNotification: @Sendable (E2eeNotificationOwner, String) -> Void
    private var presentationEpoch: Int?
    private var decryptedPresentations = SeenSet()
    private var pendingPresentationIDs: Set<String> = []
    private let deliveredNotifications: DeliveredNotificationLookup?
    private let lookupRetryDelay: Duration
    private var sweeper: E2eeDeliveredSweeper?

    init(pushNotificationHandler: PushNotificationHandler,
         inAppPresenter: InAppMessagePresenting,
         socketManager: PushSocketManager,
         relaySettings: RelaySettings,
         deliveryReporter: DeliveryReporting? = nil,
         restoreDeliveryReportSession: (@Sendable () async -> Void)? = nil,
         reportUploaders: ReportUploaders? = nil,
         otp: SinchOtp = .shared, otpCoordinator: OtpCoordinator? = nil,
         restoreOtpSession: (@MainActor () -> Void)? = nil,
         e2ee: E2eeRuntime? = nil,
         postLocalNotification: @escaping @Sendable (UNNotificationRequest, @escaping @Sendable (Bool) -> Void) -> Void = {
             request, completion in
             UNUserNotificationCenter.current().add(request) { completion($0 == nil) }
         },
         removeRetiredNotification: @escaping @Sendable (E2eeNotificationOwner, String) -> Void = {
             $0.removeNotifications(identifier: $1)
         },
         deliveredNotifications: DeliveredNotificationLookup? = nil,
         lookupRetryDelay: Duration = .seconds(1),
         isProtectedDataAvailable: @escaping @MainActor () -> Bool = { UIApplication.shared.isProtectedDataAvailable }) {
        self.e2ee = e2ee
        self.postLocalNotification = postLocalNotification
        self.removeRetiredNotification = removeRetiredNotification
        self.deliveredNotifications = deliveredNotifications
        self.lookupRetryDelay = lookupRetryDelay
        self.reportUploaders = reportUploaders
        self.otp = otp
        self.otpCoordinator = otpCoordinator
        self.restoreOtpSession = restoreOtpSession
        self.relaySettings = relaySettings
        self.deliveryReporter = deliveryReporter
        self.restoreDeliveryReportSession = restoreDeliveryReportSession
        self.pushNotificationhandler = pushNotificationHandler
        self.inAppPresenter = inAppPresenter
        self.socketManager = socketManager
        self.decider = PushPresentationDecider(registry: socketManager.registry, deliveryReporter: deliveryReporter,
                                               persistedMarks: e2ee?.apnsMarks)
        if let e2ee {
            e2ee.onLateContent = { [weak self, weak e2ee] map, _, epoch in
                Task { @MainActor in
                    guard let e2ee, e2ee.identityEpoch == epoch, e2ee.canOpen else { return }
                    self?.routeDecrypted(map as [AnyHashable: Any])
                }
            }
            sweeper = E2eeDeliveredSweeper(
                runtime: e2ee, lookup: { deliveredNotifications ?? SystemDeliveredNotificationLookup() },
                decide: { [decider] in decider.decide(userInfo: $0, requestIdentifier: $1, countsMarksOfEarlierLaunches: true) },
                routeOtp: { [weak self] in self?.routeOtpHint($0) ?? false },
                currentSubscriberId: { [weak e2ee] in e2ee?.subscriberID },
                post: { [weak self] in self?.postDecrypted($0) },
                isProtectedDataAvailable: isProtectedDataAvailable)
            e2ee.onDeliveredSweep = { [weak self] in
                Task { @MainActor in self?.sweepDelivered() }
            }
        }
    }

    @discardableResult
    func sweepDelivered() -> Task<Void, Never>? {
        sweeper?.sweep()
    }

    var socketState: SinchPushSocketState {
        socketManager.state
    }

    var socketStatePublisher: AnyPublisher<SinchPushSocketState, Never> {
        socketManager.stateSubject.eraseToAnyPublisher()
    }

    var socketMessagePublisher: AnyPublisher<SinchPushSocketMessage, Never> {
        socketManager.messageSubject.eraseToAnyPublisher()
    }

    func reportStatus(messageId: String, status: SinchPushMessageStatus) {
        socketManager.reportStatus(messageId: messageId, status: status)
    }

    var installationId: String? {
        socketManager.installationId
    }

    func sendDeviceToken(_ token: Data) {
        pushNotificationhandler.sendDeviceToken(token: token)
    }

    var isRelayEnabled: Bool {
        relaySettings.isEnabled
    }

    func setRelayEnabled(_ enabled: Bool) {
        guard relaySettings.setEnabled(enabled) else { return }
        Logger.info("push relay \(enabled ? "enabled" : "disabled") at runtime")
        // The socket first, so the Subscribe that follows sees the final background_service.
        socketManager.relayEnabledDidChange()
        pushNotificationhandler.resubscribeIfNeeded()
    }

    /// A notification handed over by the host's `didReceiveRemoteNotification`.
    func handleNotification(_ payload: [AnyHashable : Any]) -> IsHandled {
        routeNotification(payload).handled
    }

    /// What `handleNotification` came to: whether Sinch handled it, and the fetch of a hint it started, if any.
    private struct Routed {
        var handled: IsHandled
        var fetch: Task<Void, Never>?
    }

    private func routeNotification(_ payload: [AnyHashable: Any]) -> Routed {
        guard checkNotificationOwner(payload, isRemote: true) else { return Routed(handled: true) }
        logPayload(payload)
        // The decider first, on the visible map: it reports the delivery and marks the message seen (M8). An OTP push is a
        // hint for the OTP coordinator whatever it says, and goes no further.
        let decision = decider.decide(userInfo: payload, requestIdentifier: nil)

        var effective = payload
        var opened = false
        var fetchToken: String?
        if isSealedPush(payload) {
            if decision == .suppress {
                // The relay delivered this message already: its copy was opened there.
                Logger.verbose("notification already delivered over the relay socket, not handling it again")
                return Routed(handled: true)
            }
            let step = openSealed(payload)
            effective = step.userInfo
            opened = step.opened
            fetchToken = step.hintToken
        }

        if let otp = otpCoordinator, otp.isEnabled, let id = OtpPushHint.messageId(effective) {
            otp.hint(messageId: id, trigger: .push, demo: otp.demoFallback == nil ? nil : OtpPushHint.demoHint(effective))
            return Routed(handled: true)
        }

        if decision == .suppress {
            // The relay socket delivered this message already: the APNs copy shows nothing again.
            Logger.verbose("notification already delivered over the relay socket, not handling it again")
            return Routed(handled: true)
        }

        // The fetch of a hint starts now; its content reaches the OTP coordinator and the in-app UI when it arrives.
        let fetch: Task<Void, Never>? = fetchToken == nil ? nil : startFetch(payload: payload, replacing: nil)

        let didPresent = opened || isDecryptedPush(effective)
            ? presentDecryptedInApp(effective)
            : inAppPresenter.present(userInfo: effective)
        if didPresent {
            return Routed(handled: true, fetch: fetch)
        }

        return Routed(handled: pushNotificationhandler.handleNotification(payload: effective), fetch: fetch)
    }

    func handleBackgroundNotification(_ payload: [AnyHashable: Any]) async -> IsHandled {
        // The wake's budget starts now: the restore and the hand-off are part of it.
        let deadline = ContinuousClock.now + DeliveryReporter.backgroundWakeDeadline
        // What the extension could not upload is reported by the app.
        deliveryReporter?.drainPendingDeliveries()
        let routed = routeNotification(payload)
        // `initialize` restores the session of a launch in the background only, and it may have found nothing to read.
        await restoreDeliveryReportSession?()
        e2ee?.drainExtensionFailures()
        await deliveryReporter?.flushForBackgroundWake(until: deadline)
        // The process must not be suspended in the middle of the fetch of a hint: wait for it, up to the wake's deadline.
        if let fetch = routed.fetch {
            await race(until: deadline, timeoutValue: (), cancelsWork: false) { await fetch.value }
        }
        return routed.handled
    }

    // MARK: - End-to-end encryption

    /// A sealed push the app can open: the runtime exists and the payload carries `sinch.push.enc` or `.fetch`.
    private func isSealedPush(_ userInfo: [AnyHashable: Any]) -> Bool {
        e2ee != nil && E2eeDecryptor.isSealed(E2eeRuntime.stringPayload(userInfo))
    }

    private func isDecryptedPush(_ userInfo: [AnyHashable: Any]) -> Bool {
        userInfo[E2eeDecryptor.decKey] as? String == "1"
    }

    private func checkNotificationOwner(_ userInfo: [AnyHashable: Any], isRemote: Bool) -> Bool {
        guard let e2ee, isSealedPush(userInfo) || isDecryptedPush(userInfo) else { return true }
        if !e2ee.hasBoundOwner { restoreOtpSession?() }
        return e2ee.acceptsNotification(subscriber: PushMessageIdentity.subscriberId(userInfo: userInfo),
                                        stamp: userInfo[E2eeRuntime.notificationOwnerKey] as? String,
                                        isDecrypted: isDecryptedPush(userInfo), isRemote: isRemote)
    }

    private func updatePresentationEpoch() {
        let epoch = e2ee?.identityEpoch
        guard presentationEpoch != epoch else { return }
        presentationEpoch = epoch
        decryptedPresentations = SeenSet()
        pendingPresentationIDs.removeAll()
    }

    private func presentDecryptedInApp(_ userInfo: [AnyHashable: Any]) -> Bool {
        updatePresentationEpoch()
        let id = PushMessageIdentity.messageId(userInfo: userInfo, requestIdentifier: nil)
        if let id, decryptedPresentations.contains(id) || pendingPresentationIDs.contains(id) { return false }
        let epoch = presentationEpoch
        guard inAppPresenter.present(userInfo: userInfo) else { return false }
        if let id, epoch == e2ee?.identityEpoch { decryptedPresentations.insert(id) }
        return true
    }

    /// The system may accept a request after its owner retires. Remove that copy using its original stamp.
    private func postDecrypted(_ request: UNNotificationRequest, presentationID: String? = nil) {
        guard let e2ee, e2ee.canOpen else { return }
        let subscriber = PushMessageIdentity.subscriberId(userInfo: request.content.userInfo)
        let stamp = request.content.userInfo[E2eeRuntime.notificationOwnerKey] as? String
        guard e2ee.acceptsNotification(subscriber: subscriber, stamp: stamp, isDecrypted: true, isRemote: false) else {
            return
        }
        let epoch = e2ee.identityEpoch
        if let presentationID {
            updatePresentationEpoch()
            guard !decryptedPresentations.contains(presentationID),
                  pendingPresentationIDs.insert(presentationID).inserted else { return }
        }
        let identifier = request.identifier
        let remove = removeRetiredNotification
        postLocalNotification(request) { [weak self, weak e2ee] accepted in
            Task { @MainActor in
                // Reauthorizing the same owner changes the epoch but keeps its notification stamp.
                if accepted, let stamp, e2ee?.ownsNotificationStamp(stamp) != true {
                    remove(E2eeNotificationOwner(subscriber: nil, stamp: stamp), identifier)
                }
                guard let self, e2ee?.identityEpoch == epoch, let presentationID else { return }
                self.pendingPresentationIDs.remove(presentationID)
                if accepted { self.decryptedPresentations.insert(presentationID) }
            }
        }
    }

    /// What an app-side hook continues with after the E2EE step.
    private struct SealedStep {
        /// The visible map stripped of `enc`, `fetch` and `kid` (S8), merged with the content when it opened.
        var userInfo: [AnyHashable: Any]
        /// An inline envelope opened.
        var opened = false
        /// The decrypted title and body, `nil` when empty (the fallback text stays).
        var title: String?
        var body: String?
        /// The fetch token of a sealed hint.
        var hintToken: String?
    }

    /// The synchronous part: an inline envelope opens here, in milliseconds (S5); a failure is reported (event 700) after the
    /// DELIVERED the decider queued.
    private func openSealed(_ userInfo: [AnyHashable: Any]) -> SealedStep {
        guard let e2ee else { return SealedStep(userInfo: userInfo) }
        switch e2ee.prepare(userInfo) {
        case .plain:
            return SealedStep(userInfo: E2eeRuntime.stripped(userInfo))
        case .opened(let info, _, let opened):
            return SealedStep(userInfo: info, opened: true,
                              title: opened.content.title.isEmpty ? nil : opened.content.title,
                              body: opened.content.body.isEmpty ? nil : opened.content.body)
        case .failed(let info, _):
            e2ee.reportFailure(userInfo: info)
            return SealedStep(userInfo: info)
        case .hint(let info, let token):
            return SealedStep(userInfo: info, hintToken: token)
        }
    }

    /// Where the notification of a fetched hint goes: replaced by a silent local one (`willPresent`), or nowhere.
    private struct Replacement {
        var messageId: String
        var category: String
        var thread: String
        /// When `willPresent` started the fetch, for the one retry of a lookup miss (F6).
        var startedAt = ContinuousClock.now
    }

    /// Fetches the hint of `payload` off the main thread (B1) and routes the content when it arrives, asynchronously.
    /// Only the identity epoch decides whether the result still counts (R3-1).
    ///
    /// - Parameter tapped: The user opened the notification. The content then always goes to the app, even when its `enc`
    ///   was shown or opened already (a launch sweep that ran first marked it, R3 of H19): the user asked for it.
    private func startFetch(payload: [AnyHashable: Any], replacing replacement: Replacement?,
                            tapped: Bool = false) -> Task<Void, Never> {
        let strings = E2eeRuntime.stringPayload(payload)
        let requestedEpoch = e2ee?.identityEpoch
        return Task { @MainActor [weak self] in
            guard let self, let e2ee = self.e2ee else { return }
            let epoch = e2ee.identityEpoch
            guard epoch == requestedEpoch else { return }
            let result = await e2ee.fetchHint(payload: strings, tapped: tapped)
            // A failed fetch reports `fetch_failed` itself (I1), under the identity-epoch guard, in `fetchHint`.
            guard e2ee.identityEpoch == epoch, e2ee.canOpen,
                  case .opened(let map, _, _) = result else { return }
            let merged = E2eeRuntime.merged(payload, with: map)
            let isOtp = payload[OtpPushHint.kindKey] as? String == OtpPushHint.kindValue
                || merged[OtpPushHint.kindKey] as? String == OtpPushHint.kindValue
            if tapped {
                if !self.routeOtpHint(merged, tapped: true), !isOtp {
                    _ = self.inAppPresenter.present(userInfo: merged)
                    guard e2ee.identityEpoch == epoch else { return }
                    _ = self.pushNotificationhandler.handleNotification(payload: merged)
                }
                return
            }
            if self.routeOtpHint(merged) || isOtp { return }
            _ = self.presentDecryptedInApp(merged)
            // The notification already in the centre shows the fallback: replace it, silently, but only if it is still
            // there (I5): one the user dismissed during the fetch must not come back. The host routing above happened
            // either way. That notification is the system's APNs one, whose request identifier is a UUID, or the message id
            // when sinch-push sets the `apns-collapse-id`, so it is found by the message id in its `userInfo` and replaced
            // under ITS identifier.
            if let replacement {
                var delivered = await self.deliveredNotification(forMessageId: replacement.messageId)
                // The fetch can finish before the system lists the notification it was started for: ask once more, after a
                // short wait, when the first answer came within a second of `willPresent` (F6).
                if delivered == nil, ContinuousClock.now - replacement.startedAt < Self.lookupRetryWindow {
                    try? await Task.sleep(for: self.lookupRetryDelay)
                    guard e2ee.identityEpoch == epoch else { return }
                    delivered = await self.deliveredNotification(forMessageId: replacement.messageId)
                }
                // The lookup suspends: an identity change meanwhile retires the result, as it does on the relay path.
                guard e2ee.identityEpoch == epoch else { return }
                guard let delivered, !delivered.isSocketPosted, self.isSealedPush(delivered.userInfo),
                      self.checkNotificationOwner(delivered.userInfo, isRemote: true) else { return }
                self.postDecrypted(LocalDecryptedRequestBuilder.makeRequest(
                    messageId: replacement.messageId, requestIdentifier: delivered.identifier, title: map["title"], body: map["body"],
                    userInfo: merged, categoryIdentifier: replacement.category, threadIdentifier: replacement.thread,
                    passive: true, ownerStamp: e2ee.notificationOwnerStamp))
            }
        }
    }

    /// A lookup miss this soon after `willPresent` may only mean the system had not listed the notification yet (F6).
    private static let lookupRetryWindow: Duration = .seconds(1)

    /// The delivered notification of `messageId`, `nil` when none is in the notification centre.
    /// The lookup answers on the system's queue.
    private func deliveredNotification(forMessageId messageId: String) async -> DeliveredNotificationMatch? {
        let lookup = deliveredNotifications ?? SystemDeliveredNotificationLookup()
        return await withCheckedContinuation { continuation in
            lookup.deliveredNotification(forMessageId: messageId) { continuation.resume(returning: $0) }
        }
    }

    /// Content that arrived after the hook returned: OTP first, else the in-app UI (3.3).
    private func routeDecrypted(_ info: [AnyHashable: Any], explicitTap: Bool = false) {
        guard !routeOtpHint(info, tapped: explicitTap) else { return }
        if explicitTap {
            _ = inAppPresenter.present(userInfo: info)
        } else {
            _ = presentDecryptedInApp(info)
        }
    }

    private func routeOtpHint(_ info: [AnyHashable: Any], tapped: Bool = false) -> Bool {
        guard let otp = otpCoordinator, otp.isEnabled, let id = OtpPushHint.messageId(info) else { return false }
        let demo = otp.demoFallback == nil ? nil : OtpPushHint.demoHint(info)
        if tapped {
            restoreOtpSession?()
            otp.tap(messageId: id, demo: demo)
        } else {
            otp.hint(messageId: id, trigger: .push, demo: demo)
        }
        return true
    }

    func handleEventsForBackgroundURLSession(identifier: String, completionHandler: @escaping () -> Void) -> Bool {
        // The system wants the handler called on the main thread; the uploader dispatches there.
        nonisolated(unsafe) let handler = completionHandler
        return reportUploaders?.handleEvents(identifier: identifier, completionHandler: { handler() }) ?? false
    }

    func handleWillPresentNotification(_ notification: UNNotification) -> UNNotificationPresentationOptions? {
        let content = notification.request.content
        return handleWillPresent(userInfo: content.userInfo,
                                 requestIdentifier: notification.request.identifier,
                                 hasSound: content.sound != nil,
                                 isRemote: notification.request.trigger is UNPushNotificationTrigger,
                                 categoryIdentifier: content.categoryIdentifier,
                                 threadIdentifier: content.threadIdentifier)
    }

    func handleNotificationResponse(_ notificationResponse: UNNotificationResponse) -> IsHandled {
        let request = notificationResponse.notification.request
        return handleResponse(userInfo: request.content.userInfo,
                              requestIdentifier: request.identifier,
                              actionIdentifier: notificationResponse.actionIdentifier,
                              isRemote: request.trigger is UNPushNotificationTrigger,
                              categoryIdentifier: request.content.categoryIdentifier)
    }

    // MARK: - Routing

    private func logPayload(_ payload: [AnyHashable: Any]) {
        if payload[E2eeDecryptor.encKey] != nil || payload[E2eeDecryptor.fetchKey] != nil || isDecryptedPush(payload) {
            Logger.debug(E2eeRuntime.notificationDiagnostics(payload))
        } else if let visible = OtpPushHint.loggable(E2eeRuntime.stripped(payload)) {
            Logger.debug(visible)
        }
    }

    /// Takes the fields of a `UNNotification`, which tests cannot construct. A socket notification is recognised by
    /// its `source` and its category together, so a remote payload claiming `source: socket` stays an APNs push.
    /// `isRemote`: the notification came from APNs (`UNPushNotificationTrigger`). A local notification never feeds the
    /// OTP coordinator, whatever its payload says.
    func handleWillPresent(userInfo: [AnyHashable: Any],
                           requestIdentifier: String,
                           hasSound: Bool,
                           isRemote: Bool = true,
                           categoryIdentifier: String? = nil,
                           threadIdentifier: String? = nil) -> UNNotificationPresentationOptions? {
        // The silent replacement this SDK posted itself comes back here in the foreground: it only updates the entry in the
        // notification centre. No banner, no sound, no host routing (F3).
        guard checkNotificationOwner(userInfo, isRemote: isRemote) else { return [] }
        if !isRemote, LocalDecryptedRequestBuilder.isReplacement(userInfo: userInfo) {
            return [.list]
        }
        logPayload(userInfo)
        if PushMessageIdentity.isSocketSourced(userInfo: userInfo, categoryIdentifier: categoryIdentifier) {
            guard let options = pushNotificationhandler.handleWillPresentNotification(userInfo) else {
                return hasSound ? SocketPresentation.alerting : SocketPresentation.silent
            }
            return hasSound ? options : SocketPresentation.silenced(options)
        }

        let decision = decider.decide(userInfo: userInfo, requestIdentifier: requestIdentifier)

        var effective = userInfo
        var fetchToken: String?
        if isRemote, isSealedPush(userInfo) {
            if decision == .suppress {
                Logger.verbose("notification already delivered over the relay socket, presenting nothing")
                return []
            }
            let step = openSealed(userInfo)
            effective = step.userInfo
            fetchToken = step.hintToken
            if step.opened,
               userInfo[OtpPushHint.kindKey] as? String != OtpPushHint.kindValue,
               effective[OtpPushHint.kindKey] as? String != OtpPushHint.kindValue {
                // The system banner would show the fallback text: this push shows the decrypted one instead, as a local
                // notification that replaces it (same identifier), and the system shows nothing.
                // An earlier callback may have opened the envelope without presenting it.
                let epoch = e2ee?.identityEpoch
                let options = pushNotificationhandler.handleWillPresentNotification(effective)
                if epoch == e2ee?.identityEpoch, options != [],
                   let id = PushMessageIdentity.messageId(userInfo: effective, requestIdentifier: requestIdentifier) {
                    postDecrypted(LocalDecryptedRequestBuilder.makeRequest(
                        messageId: id, requestIdentifier: requestIdentifier, title: step.title, body: step.body, userInfo: effective,
                        categoryIdentifier: categoryIdentifier ?? "", threadIdentifier: threadIdentifier ?? "",
                        passive: false, ownerStamp: e2ee?.notificationOwnerStamp), presentationID: id)
                }
                return []
            }
        }

        // The OTP screen (or the host's delegate) is the UI: no banner, and the push is a hint to list.
        if isRemote, let otp = otpCoordinator, otp.isEnabled, let id = OtpPushHint.messageId(effective) {
            otp.hint(messageId: id, trigger: .push, demo: otp.demoFallback == nil ? nil : OtpPushHint.demoHint(effective))
            return []
        }
        if decision == .suppress {
            Logger.verbose("notification already delivered over the relay socket, presenting nothing")
            return []
        }
        if fetchToken != nil {
            // The fallback banner shows now (the options of the visible map); the content replaces it when it arrives.
            let id = PushMessageIdentity.messageId(userInfo: effective, requestIdentifier: requestIdentifier)
            _ = startFetch(payload: userInfo, replacing: id.map {
                Replacement(messageId: $0, category: categoryIdentifier ?? "", thread: threadIdentifier ?? "")
            })
        }
        return pushNotificationhandler.handleWillPresentNotification(effective)
    }

    func handleResponse(userInfo: [AnyHashable: Any],
                        requestIdentifier: String,
                        actionIdentifier: String,
                        isRemote: Bool = true,
                        categoryIdentifier: String? = nil) -> IsHandled {
        guard checkNotificationOwner(userInfo, isRemote: isRemote) else { return true }
        logPayload(userInfo)
        if PushMessageIdentity.isSocketSourced(userInfo: userInfo, categoryIdentifier: categoryIdentifier) {
            if actionIdentifier == UNNotificationDismissActionIdentifier {
                // Only a dismissal reports. A tap falls through to the host.
                if let id = PushMessageIdentity.socketMessageId(userInfo: userInfo, requestIdentifier: requestIdentifier) {
                    socketManager.reportStatus(messageId: id, status: .dismissed)
                }
                return true
            }
        } else {
            if actionIdentifier == UNNotificationDismissActionIdentifier,
               let id = PushMessageIdentity.messageId(userInfo: userInfo, requestIdentifier: requestIdentifier) {
                socketManager.invalidateNotificationReplacement(messageId: id)
            }
            // A tap after a relaunch: what this app's own APNs path marked in an earlier process is not another channel's
            // copy, or the launch sweep (or a wake) that ran first would keep the content out of the app (R3 of H19).
            let tapped = actionIdentifier == UNNotificationDefaultActionIdentifier
            let decision = decider.decide(userInfo: userInfo, requestIdentifier: requestIdentifier,
                                          countsMarksOfEarlierLaunches: tapped)
            // An inline envelope opens to feed OTP, in-app and host routing; no banner work (3.3). A hint runs today's code
            // on the visible map, then fetches: a tap needs the content in the app.
            var effective = userInfo
            var fetchToken: String?
            if isRemote, isSealedPush(userInfo) {
                let step = openSealed(userInfo)
                effective = step.userInfo
                if tapped || decision != .suppress { fetchToken = step.hintToken }
            }
            if isRemote, let otp = otpCoordinator, otp.isEnabled, let id = OtpPushHint.messageId(effective) {
                // A dismissal does nothing (D18). A tap lists that request now. Always handled.
                if actionIdentifier == UNNotificationDefaultActionIdentifier {
                    restoreOtpSession?()
                    otp.tap(messageId: id, demo: otp.demoFallback == nil ? nil : OtpPushHint.demoHint(effective))
                }
                return true
            }
            let epoch = e2ee?.identityEpoch
            let handled = pushNotificationhandler.handleNotification(payload: effective)
            guard epoch == e2ee?.identityEpoch else { return handled }
            if fetchToken != nil, tapped {
                _ = startFetch(payload: userInfo, replacing: nil, tapped: true)
            }
            // A replacement the foreground sweep made: nothing was routed to the app when it was posted, so the tap does
            // it now, as the tap on the fallback would have (R14 of H19).
            if !isRemote, actionIdentifier == UNNotificationDefaultActionIdentifier,
               LocalDecryptedRequestBuilder.isSwept(userInfo: userInfo) {
                routeDecrypted(effective, explicitTap: true)
            }
            return handled
        }
        return pushNotificationhandler.handleNotification(payload: userInfo)
    }

    func checkPushPermission(completion: @escaping (SinchSDKNotificationStatus) -> Void) {
        pushNotificationhandler.checkIfPermissionIsGranted(completion: completion)
    }

    @available(iOS 13.0, *)
    func checkPushPermission() -> AnyPublisher<SinchSDKNotificationStatus, Never> {

        let subject = PassthroughSubject<SinchSDKNotificationStatus, Never>()

        checkPushPermission { status in
            subject.send(status)
        }

        return subject.eraseToAnyPublisher()
    }

    @available(iOS 13.0, *)
    func askNotificationPermission() -> AnyPublisher<SinchSDKNotificationStatus, Never> {

        let subject = PassthroughSubject<SinchSDKNotificationStatus, Never>()

        askNotificationPermission { status in
            subject.send(status)
        }

        return subject.eraseToAnyPublisher()
    }

    func askNotificationPermission(completion: @escaping (SinchSDKNotificationStatus) -> Void) {
        pushNotificationhandler.askForPermissions { status in
            completion(status)
        }
    }
}

public enum SinchSDKNotificationStatus: Sendable, Equatable {
    /// Notification permission is already granted.
    case granted
    /// Notification permiossion was previously asked but now is denied, user must change it in settings.
    case denied
    /// Notification permission has not been asked yes.
    case notDetermined
}
