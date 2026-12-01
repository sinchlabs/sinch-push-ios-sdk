import Foundation
import SinchPushSDKNotificationExtension
import UserNotifications

/// The local notification the app posts for a decrypted APNs push (CONTRACT R3-11).
///
/// It is not the relay's `SocketNotificationPresenter.makeRequest`: that one stamps `source = "socket"` and the
/// `sinchpush.socket` category, which `handleWillPresent` and `handleResponse` route to the socket branch (a tap would
/// reach the host with socket `userInfo`, a swipe would report DISMISSED as a relay message). This builder keeps the
/// push an APNs one: the message id is the identifier (so it replaces the delivered APNs entry), `userInfo` is the
/// normalised map without any `source`, `messageId` or `sinchMessageId` key, and the original category and thread stay.
enum LocalDecryptedRequestBuilder {
    /// The `userInfo` keys that mark a socket notification (`SocketNotificationUserInfoKey`). Never copied.
    private static let socketKeys: Set<String> = [
        SocketNotificationUserInfoKey.source, SocketNotificationUserInfoKey.messageId,
        SocketNotificationUserInfoKey.sinchMessageId, OtpPushHint.codeKey
    ]

    /// The private `userInfo` mark of a silent replacement. Posting one in the foreground makes the system ask
    /// `willPresent` about it again: a non-remote request carrying the mark is answered with `[.list]` and nothing else (no
    /// banner, no sound, no host routing, no event), see `DefaultSinchPush.handleWillPresent`.
    static let replacementMarkKey = "sinch.push.e2ee.replacement"

    /// Whether `userInfo` is the one of a silent replacement built here.
    static func isReplacement(userInfo: [AnyHashable: Any]) -> Bool {
        (userInfo[replacementMarkKey] as? String) == "1"
    }

    /// The private `userInfo` mark of a replacement the foreground sweep made (H19). Nothing was routed to the app when it
    /// was posted, so a tap on it routes its content to the in-app UI, as a tap on the fallback does.
    static let sweptMarkKey = "sinch.push.e2ee.swept"

    /// Whether `userInfo` is the one of a replacement the foreground sweep made.
    static func isSwept(userInfo: [AnyHashable: Any]) -> Bool {
        (userInfo[sweptMarkKey] as? String) == "1"
    }

    /// - Parameters:
    ///   - title: The decrypted title; `nil` or empty leaves the system's default (the app name).
    ///   - passive: A silent replacement of an entry already in the notification centre: `.passive`, no sound, and the
    ///     ``replacementMarkKey`` mark. The banner of a foreground push already played its sound, so neither case sets one.
    ///   - swept: The replacement is the foreground sweep's: it also carries ``sweptMarkKey``.
    ///   - requestIdentifier: The identifier to post under, for a replacement of a notification that has another one (the
    ///     system's APNs notification has a UUID, or the message id when sinch-push sets the `apns-collapse-id`). `nil`
    ///     posts under `messageId`, as the SDK's own notifications do.
    static func makeRequest(messageId: String, requestIdentifier: String? = nil, title: String?, body: String?,
                            userInfo: [AnyHashable: Any], categoryIdentifier: String, threadIdentifier: String,
                            passive: Bool, swept: Bool = false, ownerStamp: String? = nil) -> UNNotificationRequest {
        let content = UNMutableNotificationContent()
        if let title, !title.isEmpty { content.title = title }
        if let body, !body.isEmpty { content.body = body }
        content.sound = nil
        content.categoryIdentifier = categoryIdentifier
        content.threadIdentifier = threadIdentifier
        if passive { content.interruptionLevel = .passive }
        var info: [AnyHashable: Any] = [:]
        for (key, value) in userInfo {
            if let name = key as? String, socketKeys.contains(name) { continue }
            info[key] = value
        }
        if let ownerStamp { info[E2eeRuntime.notificationOwnerKey] = ownerStamp }
        if passive { info[replacementMarkKey] = "1" }
        if swept { info[sweptMarkKey] = "1" }
        content.userInfo = info
        return UNNotificationRequest(
            identifier: requestIdentifier ?? SocketNotificationPresenter.identifier(messageId: messageId),
            content: content, trigger: nil)
    }
}


/// Matches decrypted requests by their owner stamp, with subscriber matching for requests predating the stamp.
struct E2eeNotificationOwner: Sendable {
    let subscriber: String?
    let stamp: String?

    func matches(_ userInfo: [AnyHashable: Any]) -> Bool {
        guard userInfo[E2eeDecryptor.decKey] as? String == "1" else { return false }
        let requestSubscriber = PushMessageIdentity.subscriberId(userInfo: userInfo)
        if let requestStamp = userInfo[E2eeRuntime.notificationOwnerKey] as? String {
            return requestStamp == stamp
        }
        guard let subscriber else { return false }
        return requestSubscriber == subscriber
    }

    func removeNotifications(identifier: String? = nil, center: UNUserNotificationCenter = .current()) {
        guard subscriber != nil || stamp != nil else { return }
        center.getPendingNotificationRequests { requests in
            let ids = matchingIDs(requests, identifier: identifier)
            if !ids.isEmpty { center.removePendingNotificationRequests(withIdentifiers: ids) }
        }
        center.getDeliveredNotifications { notifications in
            let ids = matchingIDs(notifications.map(\.request), identifier: identifier)
            if !ids.isEmpty { center.removeDeliveredNotifications(withIdentifiers: ids) }
        }
    }

    private func matchingIDs(_ requests: [UNNotificationRequest], identifier: String?) -> [String] {
        requests.filter {
            (identifier == nil || identifier == $0.identifier) && matches($0.content.userInfo)
        }.map(\.identifier)
    }
}
