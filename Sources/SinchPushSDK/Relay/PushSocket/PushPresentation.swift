import Foundation
import os

/// How a Sinch push names its message.
enum PushMessageIdentity {
    /// The metadata key sinch-push sets. Its value is the relay's `PooledMessage.message_id`.
    static let metadataKey = "sinch.push.message_id"

    /// The metadata key sinch-push sets for the subscriber the push was addressed to.
    static let subscriberIdKey = "sinch.push.subscriber_id"

    /// Every key sinch-push adds to the metadata starts with this.
    static let metadataKeyPrefix = "sinch.push."

    /// The id to dedupe on, or `nil` for no dedupe.
    ///
    /// Falls back to the request identifier, but only for a recognisable Sinch push
    /// whose identifier is not a UUID. A missed dedupe costs a duplicate banner, while
    /// a wrong one costs a lost message.
    static func messageId(
        userInfo: [AnyHashable: Any], requestIdentifier: String?
    ) -> String? {
        if let id = userInfo[metadataKey] as? String, !id.isEmpty { return id }
        guard let identifier = requestIdentifier, !identifier.isEmpty,
              UUID(uuidString: identifier) == nil,
              userInfo.keys.contains(where: { ($0 as? String)?.hasPrefix(metadataKeyPrefix) == true })
        else { return nil }
        return identifier
    }

    /// A local notification the socket posted itself (`userInfo["source"]`).
    static func isSocketOriginated(userInfo: [AnyHashable: Any]) -> Bool {
        (userInfo["source"] as? String) == "socket"
    }

    /// The subscriber the push was addressed to, or `nil` when the push does not name one.
    static func subscriberId(userInfo: [AnyHashable: Any]) -> String? {
        guard let id = userInfo[subscriberIdKey] as? String, !id.isEmpty else { return nil }
        return id
    }
}

enum PushPresentationDecision: Equatable {
    /// Hand it to the host or show the content.
    case present
    /// A copy of a message another channel already delivered.
    case suppress
}

/// The ids the app's own APNs path marked first, kept across launches (H19). The decider's in-memory set forgets them with
/// the process; the foreground sweep of the mode without an extension looks at pushes an earlier process saw (a background
/// wake, a failed fetch), and must not take its own mark for another channel's copy. Bounded, oldest first, in `UserDefaults`.
final class AppApnsMarks: @unchecked Sendable {
    /// The seen registry's capacity, never less (R1): an id the registry still remembers must still have its mark, or an old
    /// fallback would be taken for another channel's copy and removed by the sweep.
    static let capacity = SeenSet.capacity
    private static let key = "com.sinch.push.apnsMarkedIds"

    private let defaults: UserDefaults
    private let lock = NSLock()

    init(defaults: UserDefaults = .standard) {
        self.defaults = defaults
    }

    func insert(_ id: String) {
        guard !id.isEmpty else { return }
        lock.withLock {
            var ids = defaults.stringArray(forKey: Self.key) ?? []
            guard !ids.contains(id) else { return }
            ids.append(id)
            if ids.count > Self.capacity { ids.removeFirst(ids.count - Self.capacity) }
            defaults.set(ids, forKey: Self.key)
        }
    }

    func contains(_ id: String) -> Bool {
        lock.withLock { (defaults.stringArray(forKey: Self.key) ?? []).contains(id) }
    }

    func removeAll() {
        lock.withLock { defaults.removeObject(forKey: Self.key) }
    }
}

/// The `willPresent` and `didReceiveRemoteNotification` rules over the shared registry.
///
/// iOS gives no order between the two paths for a foreground content-available push,
/// so each path suppresses only what *another channel* already delivered. The same
/// push never suppresses itself. Known limit: a second APNs delivery of the same id
/// in the same process is not suppressed.
final class PushPresentationDecider: Sendable {
    /// Ids first marked by the APNs path, bounded by ``SeenSet``.
    private let apnsMarked = OSAllocatedUnfairLock(initialState: SeenSet())
    /// The same marks across launches, when the host keeps them (the sweep of the mode without an extension asks for them).
    private let persistedMarks: AppApnsMarks?
    let registry: SeenMessageRegistry
    /// Told about the first APNs delivery of a message no other channel delivered before.
    private let deliveryReporter: DeliveryReporting?

    init(registry: SeenMessageRegistry, deliveryReporter: DeliveryReporting? = nil, persistedMarks: AppApnsMarks? = nil) {
        self.registry = registry
        self.deliveryReporter = deliveryReporter
        self.persistedMarks = persistedMarks
    }

    /// Whether an APNs notification is presented or is a copy another channel delivered.
    /// No id means `.present`. The caller must exclude socket-originated notifications first.
    ///
    /// - Parameter countsMarksOfEarlierLaunches: A mark the app's APNs path made in an earlier process is the app's own too
    ///   (R1 of H19: a sweep after a relaunch). `false` keeps the rule of the live paths: an id from an earlier process is
    ///   a copy, which only the registry remembers.
    func decide(
        userInfo: [AnyHashable: Any], requestIdentifier: String?, countsMarksOfEarlierLaunches: Bool = false
    ) -> PushPresentationDecision {
        guard
            let id = PushMessageIdentity.messageId(
                userInfo: userInfo, requestIdentifier: requestIdentifier)
        else { return .present }
        let (isNew, isCopy) = check(id, countsMarksOfEarlierLaunches: countsMarksOfEarlierLaunches)
        if isNew { reportDelivery(userInfo: userInfo) }
        return isCopy ? .suppress : .present
    }

    /// Checks and marks the id in the registry.
    func isCopyFromOtherChannel(_ id: String) -> Bool {
        check(id, countsMarksOfEarlierLaunches: false).isCopy
    }

    private func check(_ id: String, countsMarksOfEarlierLaunches: Bool) -> (isNew: Bool, isCopy: Bool) {
        apnsMarked.withLock { marked in
            if registry.markSeen(id) {
                _ = marked.insert(id)
                persistedMarks?.insert(id)
                return (true, false)
            }
            // The extension's mark belongs to this APNs delivery. The relay still treats it as a dedupe hit.
            let isOwnPush = marked.contains(id) || registry.channel(of: id) == .apns
                || (countsMarksOfEarlierLaunches && persistedMarks?.contains(id) == true)
            return (false, !isOwnPush)
        }
    }

    /// Reports the delivery of a push that names both its message and its subscriber.
    private func reportDelivery(userInfo: [AnyHashable: Any]) {
        guard let reporter = deliveryReporter,
              let messageID = userInfo[PushMessageIdentity.metadataKey] as? String, !messageID.isEmpty,
              let subscriberID = PushMessageIdentity.subscriberId(userInfo: userInfo)
        else { return }
        reporter.reportDelivery(messageID: messageID, subscriberID: subscriberID)
    }
}
