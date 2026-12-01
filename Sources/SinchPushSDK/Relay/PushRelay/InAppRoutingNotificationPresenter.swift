import Foundation

/// Offers relay messages to the in-app UI on the main actor, and posts the rest through `inner`.
/// A message shown in the app counts as DISPLAYED.
final class InAppRoutingNotificationPresenter: NotificationPresenting, @unchecked Sendable {
    private let inner: NotificationPresenting
    private let showInApp: @MainActor @Sendable ([String: String]) -> Bool
    private let isCurrentClient: @MainActor @Sendable () -> Bool

    init(inner: NotificationPresenting, showInApp: @escaping @MainActor @Sendable ([String: String]) -> Bool,
         isCurrentClient: @escaping @MainActor @Sendable () -> Bool) {
        self.inner = inner
        self.showInApp = showInApp
        self.isCurrentClient = isCurrentClient
    }

    var handlerRegistered: Bool {
        get { inner.handlerRegistered }
        set { inner.handlerRegistered = newValue }
    }

    func replaceDelivered(_ delivered: DeliveredNotificationMatch, with message: SocketMessageEvent,
                          scope: SocketPresentationScope, canReplace: @escaping @MainActor @Sendable () -> Bool) {
        let isEligible: @MainActor @Sendable () -> Bool = { [isCurrentClient] in
            isCurrentClient() && canReplace()
        }
        DispatchQueue.main.async { [inner] in
            guard isEligible(), scope.isCurrent() else { return }
            inner.replaceDelivered(delivered, with: message, scope: scope, canReplace: isEligible)
        }
    }

    func post(_ message: SocketMessageEvent, alerting: Bool, scope: SocketPresentationScope,
              completion: @escaping @Sendable (Bool) -> Void) {
        DispatchQueue.main.async { [inner, showInApp, isCurrentClient] in
            guard isCurrentClient(), scope.isCurrent() else { completion(false); return }
            if showInApp(message.metadata) {
                completion(true)
            } else if isCurrentClient(), scope.isCurrent() {
                inner.post(message, alerting: alerting, scope: scope, completion: completion)
            } else {
                completion(false)
            }
        }
    }
}
