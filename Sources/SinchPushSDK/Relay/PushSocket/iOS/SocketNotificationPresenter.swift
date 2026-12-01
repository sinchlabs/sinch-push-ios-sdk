import Foundation

#if os(iOS)
import UserNotifications
import os

/// The `userInfo` keys a socket notification carries.
enum SocketNotificationUserInfoKey {
    static let messageId = "messageId"
    static let sinchMessageId = "sinchMessageId"
    static let source = "source"
    static let socketSource = "socket"
}

/// Posts socket notifications.
///
/// `@unchecked Sendable` because it subclasses `NSObject`. Response routing lives in
/// `DefaultSinchPush`. `post` is deliberately not `@MainActor`, since the client's
/// sequencing depends on its completion.
final class SocketNotificationPresenter: NSObject, NotificationPresenting, @unchecked Sendable {
    /// The category of socket notifications. It carries the dismiss action.
    static let category = "sinchpush.socket"

    /// The request identifier of a socket notification, which is the message id itself.
    ///
    /// It matches the `apns-collapse-id`, so an APNs copy and the local copy replace each other.
    static func identifier(messageId: String) -> String { messageId }

    private let registration = OSAllocatedUnfairLock(initialState: false)

    var handlerRegistered: Bool {
        get { registration.withLock { $0 } }
        set { registration.withLock { $0 = newValue } }
    }

    private let center: UNUserNotificationCenter?
    private let deliveredNotifications: DeliveredNotificationLookup
    private let addRequest: (@Sendable (UNNotificationRequest, @escaping @Sendable (Error?) -> Void) -> Void)?

    init(center: UNUserNotificationCenter = .current()) {
        self.center = center
        self.deliveredNotifications = SystemDeliveredNotificationLookup(center: center)
        self.addRequest = nil
        super.init()
    }

    init(deliveredNotifications: DeliveredNotificationLookup,
         addRequest: @escaping @Sendable (UNNotificationRequest, @escaping @Sendable (Error?) -> Void) -> Void) {
        self.center = nil
        self.deliveredNotifications = deliveredNotifications
        self.addRequest = addRequest
        super.init()
    }

    func post(_ message: SocketMessageEvent, alerting: Bool, scope: SocketPresentationScope,
              completion: @escaping @Sendable (Bool) -> Void) {
        registerCategory()
        let request = Self.makeRequest(for: message, alerting: alerting, ownerStamp: scope.ownerStamp)
        add(request, scope: scope, completion: completion)
    }

    func replaceDelivered(_ delivered: DeliveredNotificationMatch, with message: SocketMessageEvent,
                          scope: SocketPresentationScope, canReplace: @escaping @MainActor @Sendable () -> Bool) {
        deliveredNotifications.allDelivered { [weak self] notifications in
            guard notifications.contains(where: {
                $0.identifier == delivered.identifier && (delivered.date == nil || $0.date == delivered.date)
            }) else { return }
            let request = Self.makeReplacementRequest(replacing: delivered, with: message, ownerStamp: scope.ownerStamp)
            // Session changes and observed dismissals are ordered on main. The system's lookup and add are separate calls.
            DispatchQueue.main.async { [weak self] in
                guard let self, canReplace() else { return }
                self.add(request, scope: scope)
            }
        }
    }

    private func add(_ request: UNNotificationRequest, scope: SocketPresentationScope,
                     completion: @escaping @Sendable (Bool) -> Void = { _ in }) {
        guard scope.isCurrent() else { completion(false); return }
        let didAdd: @Sendable (Error?) -> Void = { [weak self, identifier = request.identifier] error in
            guard error == nil else { completion(false); return }
            if scope.isCurrent() {
                completion(true)
            } else {
                if let stamp = scope.ownerStamp, !scope.isCurrentOwner() {
                    self?.removeStaleRequest(identifier: identifier, ownerStamp: stamp)
                }
                completion(false)
            }
        }
        if let addRequest {
            addRequest(request, didAdd)
        } else if let center {
            center.add(request, withCompletionHandler: didAdd)
        }
    }

    /// The system can accept a request after logout. Match its old stamp so a newer owner's request is left alone.
    private func removeStaleRequest(identifier: String, ownerStamp: String) {
        let matches: @Sendable (UNNotificationRequest) -> Bool = { request in
            request.identifier == identifier
                && (request.content.userInfo[E2eeRuntime.notificationOwnerKey] as? String) == ownerStamp
        }
        center?.getPendingNotificationRequests { [weak self] pending in
            if pending.contains(where: matches) {
                self?.center?.removePendingNotificationRequests(withIdentifiers: [identifier])
            }
        }
        center?.getDeliveredNotifications { [weak self] delivered in
            if delivered.contains(where: { matches($0.request) }) {
                self?.center?.removeDeliveredNotifications(withIdentifiers: [identifier])
            }
        }
    }

    /// The silent replacement keeps the delivered entry's identifier, category, thread and source.
    static func makeReplacementRequest(
        replacing delivered: DeliveredNotificationMatch, with message: SocketMessageEvent, ownerStamp: String? = nil
    ) -> UNNotificationRequest {
        if delivered.isSocketPosted {
            let content = makeContent(for: message, alerting: false, ownerStamp: ownerStamp)
            content.categoryIdentifier = delivered.categoryIdentifier
            content.threadIdentifier = delivered.threadIdentifier
            content.userInfo[LocalDecryptedRequestBuilder.replacementMarkKey] = "1"
            return UNNotificationRequest(identifier: delivered.identifier, content: content, trigger: nil)
        }
        var userInfo = E2eeRuntime.merged(delivered.userInfo, with: message.metadata)
        userInfo.removeValue(forKey: OtpPushHint.codeKey)
        userInfo[E2eeRuntime.notificationOwnerKey] = ownerStamp
        return LocalDecryptedRequestBuilder.makeRequest(
            messageId: message.id, requestIdentifier: delivered.identifier, title: message.title, body: message.body,
            userInfo: userInfo,
            categoryIdentifier: delivered.categoryIdentifier, threadIdentifier: delivered.threadIdentifier, passive: true)
    }

    /// The request for `message`. The thread, sound and passive rules come from ``SocketNotificationStyle``.
    static func makeRequest(for message: SocketMessageEvent, alerting: Bool, ownerStamp: String? = nil) -> UNNotificationRequest {
        // The identifier is also the APNs collapse id, so the two copies replace each other.
        return UNNotificationRequest(identifier: identifier(messageId: message.id),
                                     content: makeContent(for: message, alerting: alerting, ownerStamp: ownerStamp), trigger: nil)
    }

    private static func makeContent(for message: SocketMessageEvent, alerting: Bool,
                                    ownerStamp: String?) -> UNMutableNotificationContent {
        let content = UNMutableNotificationContent()
        // An absent title leaves the system's default, which shows the app name.
        if let title = message.title { content.title = title }
        if let body = message.body { content.body = body }
        let style = SocketNotificationStyle(alerting: alerting, trigger: message.trigger)
        content.threadIdentifier = style.threadIdentifier
        if style.playsSound {
            content.sound = .default
        } else {
            content.sound = nil
        }
        if style.passive {
            content.interruptionLevel = .passive
        }
        content.categoryIdentifier = SocketNotificationPresenter.category
        var userInfo: [String: Any] = message.metadata
        userInfo[SocketNotificationUserInfoKey.messageId] = message.id
        userInfo[SocketNotificationUserInfoKey.sinchMessageId] = message.sinchMessageId
        userInfo[SocketNotificationUserInfoKey.source] = SocketNotificationUserInfoKey.socketSource
        userInfo[E2eeRuntime.notificationOwnerKey] = ownerStamp
        content.userInfo = userInfo
        return content
    }

    /// Registers `sinchpush.socket`, keeping the host's existing categories.
    func registerCategory() {
        center?.getNotificationCategories { [weak self] existing in
            guard let center = self?.center else { return }
            let category = UNNotificationCategory(
                identifier: SocketNotificationPresenter.category,
                actions: [],
                intentIdentifiers: [],
                // Without this, the system never reports a swipe, so DISMISSED cannot be sent.
                options: [.customDismissAction])
            var merged = existing.filter { $0.identifier != SocketNotificationPresenter.category }
            merged.insert(category)
            center.setNotificationCategories(merged)
        }
    }
}

/// Finds the notification of a message in the notification centre: by `sinch.push.message_id` in its `userInfo` (the
/// system's APNs notification, whose identifier is a UUID or the `apns-collapse-id`), else by its request identifier (one
/// the SDK posted).
final class SystemDeliveredNotificationLookup: DeliveredNotificationLookup, @unchecked Sendable {
    private let center: UNUserNotificationCenter

    init(center: UNUserNotificationCenter = .current()) {
        self.center = center
    }

    func deliveredNotification(forMessageId messageId: String, completion: @escaping @Sendable (DeliveredNotificationMatch?) -> Void) {
        allDelivered { completion(Self.match(forMessageId: messageId, among: $0)) }
    }

    func allDelivered(completion: @escaping @Sendable ([DeliveredNotificationMatch]) -> Void) {
        center.getDeliveredNotifications { delivered in
            completion(delivered.map {
                DeliveredNotificationMatch(
                    identifier: $0.request.identifier, userInfo: $0.request.content.userInfo,
                    categoryIdentifier: $0.request.content.categoryIdentifier,
                    threadIdentifier: $0.request.content.threadIdentifier, date: $0.date)
            })
        }
    }

    func removeDelivered(identifiers: [String]) {
        guard !identifiers.isEmpty else { return }
        center.removeDeliveredNotifications(withIdentifiers: identifiers)
    }
}
#endif
