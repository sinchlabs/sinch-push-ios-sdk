import Foundation

/// One open (or failed open) of a sealed push, for the host's log and the demo's lab. Carries ids and codes only: never a
/// key, plaintext, envelope text or fetch token.
public struct SinchE2eeEvent: Sendable, Equatable {
    /// Where the open happened.
    public enum Path: String, Sendable {
        /// The notification service extension (reported to the app from its failure file).
        case nse
        /// The app opened an inline envelope (the extension did not run, or failed).
        case app
        /// The relay socket delivered an inline envelope.
        case relay
        /// A hint's envelope was fetched with the push's own token.
        case fetch
    }

    public enum Outcome: Sendable, Equatable {
        case opened
        /// The lowercase code of CONTRACT E17: `no_key`, `unknown_kid`, `decrypt_failed`, `fetch_failed`, ...
        case failed(code: String)
    }

    public let path: Path
    public let outcome: Outcome
    public let messageId: String?
    /// The visible `sinch.push.sid` of a hint, or the envelope's `sid`.
    public let sid: String?
    public let date: Date
}

/// How this installation opens sealed pushes, decided at `initialize` from ``SinchPushInitializeOptions``.
public enum SinchE2eeMode: String, Sendable, Equatable {
    /// No key is registered: sinch-push sends plaintext (preferred) or the fallback-only push (required).
    case off
    /// The notification service extension opens the envelope before the banner shows (`notificationExtensionConfigured`,
    /// with an App Group). The key lives in the App Group container.
    case notificationExtension
    /// No extension (`e2eeWithoutNotificationExtension`): the lock screen shows the fallback text until the app next opens,
    /// and the app opens the envelope when the user taps the notification, when the app comes to the foreground and in the
    /// background wakes it gets. After that the notification centre (lock screen included) shows the real text, unless the
    /// user set "Show Previews: When Unlocked". The key lives in the app's own container.
    case appOnly
}

/// What the SDK knows about its device key.
public struct SinchE2eeStatus: Sendable, Equatable {
    /// Whether the SDK registers a key: `mode` is not `.off`.
    public let registersKey: Bool
    /// How sealed pushes are opened on this installation.
    public let mode: SinchE2eeMode
    public let currentKeyId: String?
    public let pendingKeyId: String?
    public let previousKeyIds: [String]
    /// When the current key was registered; rotation counts from here.
    public let currentRegisteredAt: Date?
    /// `e2ee_registered_once`.
    public let registeredOnce: Bool
    /// `e2ee_withdraw_pending`.
    public let withdrawPending: Bool
}

/// Status and events of end-to-end encrypted pushes: `SinchPushSDK.shared.e2ee`. Read-only for hosts.
public final class SinchE2ee: Sendable {
    private let runtime: E2eeRuntime
    private let resubscribeAction: @Sendable () -> Void

    init(runtime: E2eeRuntime, resubscribe: @escaping @Sendable () -> Void) {
        self.runtime = runtime
        self.resubscribeAction = resubscribe
    }

    public var status: SinchE2eeStatus {
        guard runtime.hasBoundOwner else {
            return SinchE2eeStatus(registersKey: runtime.mode != .off, mode: runtime.mode, currentKeyId: nil,
                                  pendingKeyId: nil, previousKeyIds: [], currentRegisteredAt: nil,
                                  registeredOnce: false, withdrawPending: false)
        }
        let status = runtime.keyManager.status
        return SinchE2eeStatus(registersKey: status.canDecryptInBackground, mode: runtime.mode, currentKeyId: status.currentKeyId,
                               pendingKeyId: status.pendingKeyId, previousKeyIds: status.previousKeyIds,
                               currentRegisteredAt: status.currentRegisteredAt, registeredOnce: status.registeredOnce,
                               withdrawPending: status.withdrawPending)
    }

    /// The key id (11 characters) of the registered key, `nil` before the first Subscribe carrying a key succeeded.
    public var currentKeyId: String? { status.currentKeyId }

    /// Every open the SDK does in the app process, and the failures the extension left. Every call returns a new stream;
    /// a slow reader keeps the newest 100.
    public var events: AsyncStream<SinchE2eeEvent> { runtime.events.stream() }
}

// Dev lab only, not a public contract: `@_spi(E2eeLab) import SinchPushSDK`. Debug builds only.
#if DEBUG || E2EE_LAB
extension SinchE2ee {
    /// Generates a `pending` key now, whatever the current key's age, and subscribes with it.
    @_spi(E2eeLab)
    public func rotateNow() {
        runtime.keyManager.requestRotation()
        resubscribeAction()
    }

    /// Subscribes again, with the current key, bypassing the fingerprint.
    @_spi(E2eeLab)
    public func resubscribe() {
        runtime.keyManager.forceNextSubscribe()
        resubscribeAction()
    }

    /// Wipes the key record and both markers, like a logout (no withdraw is sent).
    @_spi(E2eeLab)
    public func clearKeys() {
        runtime.keyManager.wipe()
    }

    /// Forgets the shared `enc` set.
    @_spi(E2eeLab)
    public func forgetEncSet() {
        runtime.encSet.removeAll()
    }

    /// Sets `e2ee_withdraw_pending` as if the capability had been lost, then subscribes: the withdraw goes out once.
    @_spi(E2eeLab)
    public func withdrawKey() {
        runtime.keyManager.markWithdrawPending()
        resubscribeAction()
    }
}
#endif
