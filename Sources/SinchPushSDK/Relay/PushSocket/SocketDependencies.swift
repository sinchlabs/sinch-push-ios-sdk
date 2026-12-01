import Foundation

protocol ScheduledTask: AnyObject, Sendable {
    func cancel()
}

/// Serialises work onto one execution context and provides time.
///
/// Every ``SocketClient`` entry point runs through ``perform(_:)``, so client state
/// is only touched from one context.
protocol Scheduler: AnyObject, Sendable {
    /// Wall-clock milliseconds since the Unix epoch, for `reported_at_unix_millis` and `rate_limited` deadlines.
    func nowMs() -> Int64

    /// Run `work` on the scheduler's context. The live scheduler always enqueues,
    /// even when already on that context.
    func perform(_ work: @escaping @Sendable () -> Void)

    /// Run `work` once after `delayMs`. A zero delay still goes through the scheduler.
    func schedule(after delayMs: Int, _ work: @escaping @Sendable () -> Void) -> ScheduledTask
}

/// The only source of randomness the backoff uses. Controllable so tests can pin jitter.
protocol RandomSource: AnyObject, Sendable {
    func nextUnitDouble() -> Double
}

/// Why a socket went away, as the transport sees it.
struct SocketTransportClose: Sendable {
    /// WebSocket close code. 1000 is a normal closure, used for backgrounding.
    var code: Int
    var reason: String?
}

/// One WebSocket connection. Binary messages only; text frames are dropped by the transport.
protocol SocketTransport: AnyObject, Sendable {
    func connect(to url: URL)

    /// Send one binary frame. Ignored when the socket is not open.
    func send(_ data: Data)

    /// Close with a code (1000 means "the app backgrounded").
    func close(code: Int, reason: String?)

    var isOpen: Bool { get }

    /// The client clears these before every ``close(code:reason:)``, so a replaced
    /// socket cannot deliver a second close.
    var onOpen: (@Sendable () -> Void)? { get set }
    var onBinary: (@Sendable (Data) -> Void)? { get set }
    var onClose: (@Sendable (SocketTransportClose) -> Void)? { get set }
}

/// Creates a socket per attempt, so a reconnect can ask for a new one.
protocol SocketTransportFactory: AnyObject, Sendable {
    func makeTransport() -> SocketTransport
}

/// Foreground/background transitions.
///
/// `didEnterBackground` closes with 1000 and cancels the backoff. The foreground
/// transition reconnects; the `HelloAck` then triggers the immediate `Poll`.
@MainActor
protocol AppLifecycleObserving: AnyObject {
    var onBackground: (() -> Void)? { get set }
    var onForeground: (() -> Void)? { get set }
    func startObserving()
    func stopObserving()
}

/// Captured when the message was opened. Checked again where the notification is presented.
struct SocketPresentationScope: Sendable {
    let isCurrent: @Sendable () -> Bool
    let ownerStamp: String?
    let isCurrentOwner: @Sendable () -> Bool
}

/// Posts the local notification for a socket message.
protocol NotificationPresenting: AnyObject, Sendable {
    /// Post a notification for `message`. The completion reports whether the
    /// post was accepted; DISPLAYED is queued only on success.
    ///
    /// `alerting == false` posts silently, for a replay burst.
    func post(
        _ message: SocketMessageEvent,
        alerting: Bool,
        scope: SocketPresentationScope,
        completion: @escaping @Sendable (Bool) -> Void)

    /// Whether the host app has registered an in-app handler.
    var handlerRegistered: Bool { get set }

    /// Replaces the notification `delivered` (found in the notification centre) with the content of `message`,
    /// silently and under its own identifier, keeping its category and thread (F7).
    /// Recheck eligibility on the main actor after any asynchronous lookup, immediately before submitting the request.
    /// The original presentation already accounted for any DISPLAYED report. The default posts nothing.
    func replaceDelivered(_ delivered: DeliveredNotificationMatch, with message: SocketMessageEvent,
                          scope: SocketPresentationScope, canReplace: @escaping @MainActor @Sendable () -> Bool)
}

extension NotificationPresenting {
    func replaceDelivered(_ delivered: DeliveredNotificationMatch, with message: SocketMessageEvent,
                          scope: SocketPresentationScope, canReplace: @escaping @MainActor @Sendable () -> Bool) {}
}

/// Covers messages APNs delivered while the app was in the background, which the
/// seen set never saw.
///
/// The request identifier of a notification the SDK posted itself is the message id. The system's own APNs notification
/// has the `apns-collapse-id` as its identifier when sinch-push sets one (it does for installation subscribers: the
/// tracking id, which is the message id), else a system UUID; it carries the message id in
/// `userInfo["sinch.push.message_id"]` either way. So the lookup answers with the delivered notification that belongs to a
/// message, whichever of the two it is, and says who posted it (`source`), because an identifier equal to the message id
/// does not tell the relay's own notification from an APNs copy with the collapse id.
protocol DeliveredNotificationLookup: AnyObject, Sendable {
    /// The delivered notification of `messageId`, `nil` when none is in the notification centre.
    /// A notification whose `userInfo["sinch.push.message_id"]` is `messageId` is found first, one whose request identifier
    /// is `messageId` next. The answer arrives on an arbitrary queue.
    func deliveredNotification(forMessageId messageId: String, completion: @escaping @Sendable (DeliveredNotificationMatch?) -> Void)

    /// Every notification in the notification centre (the foreground sweep of sealed pushes, H19). The answer arrives on an
    /// arbitrary queue. A lookup that cannot list answers with none.
    func allDelivered(completion: @escaping @Sendable ([DeliveredNotificationMatch]) -> Void)

    /// Takes the notifications with these request identifiers out of the notification centre (the sweep removes the APNs
    /// copy of a message the relay delivered, and an opened OTP push, H19). A lookup that cannot remove does nothing.
    func removeDelivered(identifiers: [String])
}

extension DeliveredNotificationLookup {
    func allDelivered(completion: @escaping @Sendable ([DeliveredNotificationMatch]) -> Void) {
        completion([])
    }

    func removeDelivered(identifiers: [String]) {}
}

/// A notification found in the notification centre: what a replacement needs to post under its identifier and keep its
/// category, thread and `userInfo`.
struct DeliveredNotificationMatch: @unchecked Sendable {
    var identifier: String
    var userInfo: [AnyHashable: Any]
    var categoryIdentifier: String = ""
    var threadIdentifier: String = ""
    /// When the system delivered it; the time of the replacement for an entry that was replaced. `nil` when unknown.
    var date: Date?

    /// The relay's own notification (`SocketNotificationPresenter.makeRequest` stamps `source = "socket"`). Anything else is
    /// an APNs copy, whatever its identifier is.
    var isSocketPosted: Bool { PushMessageIdentity.isSocketOriginated(userInfo: userInfo) }
}

extension DeliveredNotificationLookup {
    /// Chooses the notification of `messageId` among `delivered`, the rule of
    /// ``DeliveredNotificationLookup/deliveredNotification(forMessageId:completion:)``.
    static func match(forMessageId messageId: String, among delivered: [DeliveredNotificationMatch]) -> DeliveredNotificationMatch? {
        if let byMetadata = delivered.first(where: {
            ($0.userInfo[PushMessageIdentity.metadataKey] as? String) == messageId
        }) {
            return byMetadata
        }
        return delivered.first { $0.identifier == messageId }
    }
}

/// How a socket notification is styled, separated from `UNNotificationContent` so it is testable.
struct SocketNotificationStyle: Equatable, Sendable {
    /// The thread for a message without a `trigger`.
    static let fallbackThread = "sinchpush"

    /// The message's non-empty `trigger`, else ``fallbackThread``.
    let threadIdentifier: String
    /// `false` for the silent post of a replay burst.
    let playsSound: Bool
    /// `true` for the silent post, using `.passive` where available.
    let passive: Bool

    init(alerting: Bool, trigger: String?) {
        if let trigger, !trigger.isEmpty {
            threadIdentifier = trigger
        } else {
            threadIdentifier = SocketNotificationStyle.fallbackThread
        }
        playsSound = alerting
        passive = !alerting
    }
}

/// Everything the client keeps across a restart. The auth token is not here; it
/// lives in ``AuthTokenStore``.
protocol SocketStateStore: AnyObject, Sendable {
    // Seen set, oldest first; the order the LRU evicts in.
    func loadSeenMessageIDs() -> [String]
    func saveSeenMessageIDs(_ ids: [String])

    // "id:statusNumber" keys already reported.
    func loadReportedKeys() -> [String]
    func saveReportedKeys(_ keys: [String])

    // Newest received `message_id`, echoed in `Hello`, and its `enqueued_at_unix_millis`
    // (0 = unknown). An older replayed message must not move the cursor back.
    func loadLastSeenMessageID() -> String
    func saveLastSeenMessageID(_ id: String)
    func loadLastSeenEnqueuedAtMs() -> Int64
    func saveLastSeenEnqueuedAtMs(_ ms: Int64)
    func saveLastSeen(id: String, enqueuedAtMs: Int64)

    func loadOutbox() -> [PendingReport]
    func saveOutbox(_ reports: [PendingReport])

    /// Messages the host has not consumed yet, recoverable after a background.
    func loadPendingMessages() -> [SocketMessageEvent]
    func savePendingMessages(_ messages: [SocketMessageEvent])

    func loadConfiguration() -> PersistedSocketConfiguration?
    func saveConfiguration(_ configuration: PersistedSocketConfiguration)
    func clearConfiguration()
}

extension SocketStateStore {
    /// Two `UserDefaults` writes; a store with a real transaction can override this.
    func saveLastSeen(id: String, enqueuedAtMs: Int64) {
        saveLastSeenMessageID(id)
        saveLastSeenEnqueuedAtMs(enqueuedAtMs)
    }
}

/// The credential, kept apart from ``SocketStateStore`` so only the Keychain store holds a JWT.
protocol AuthTokenStore: AnyObject, Sendable {
    func loadToken() -> String?
    func saveToken(_ token: String)
    func clearToken()
}

/// How visible a diagnostic line should be. A line without a level is `.verbose`.
enum SocketLogLevel: Sendable, Equatable {
    case verbose
    case warning
    case error
}

protocol SocketLogger: AnyObject, Sendable {
    func log(_ line: String, level: SocketLogLevel)
}

extension SocketLogger {
    func log(_ line: String) {
        log(line, level: .verbose)
    }
}
