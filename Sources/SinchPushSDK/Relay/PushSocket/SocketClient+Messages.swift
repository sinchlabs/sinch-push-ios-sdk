import Foundation
import SinchPushSDKNotificationExtension

extension SocketClient {

    /// Handles one pooled message: a `Message` frame, or an entry in a `HelloAck` pool.
    ///
    /// Persist the seen set and cursor, and queue DELIVERED, before publishing or
    /// presenting. A dedupe hit still reports DELIVERED.
    func emitMessage(
        _ pooled: Sinch_Push_Delivery_V1beta1_Ws_PooledMessage,
        ackToken: String
    ) {
        // Keyed by `PooledMessage.message_id`, never `Message.ack_token`, which the relay mints separately.
        let messageId = pooled.messageID
        guard !messageId.isEmpty else {
            log("dropping pooled message with an empty message_id", level: .warning)
            return
        }
        // A hit suppresses presentation only. The relay still waits for DELIVERED, or it
        // re-pushes the message after an ACK_TIMEOUT. The cursor advances only on a newer timestamp.
        guard seen.markSeen(messageId) else {
            advanceLastSeen(
                messageId: messageId, enqueuedAtMs: pooled.enqueuedAtUnixMillis, onHit: true)
            tracker.queue(
                messageId: messageId,
                sinchMessageId: pooled.sinchMessageID,
                status: .delivered)
            flushIfConnected(.all)
            log("duplicate message \(messageId); acked, no event, no notification")
            return
        }
        // The seen set and cursor are persisted before DELIVERED is queued, so a crash
        // after the ack cannot turn a replay into a second DELIVERED.
        advanceLastSeen(messageId: messageId, enqueuedAtMs: pooled.enqueuedAtUnixMillis)
        tracker.queue(
            messageId: messageId,
            sinchMessageId: pooled.sinchMessageID,
            status: .delivered)
        flushIfConnected(.all)

        // Keep the frame as received for pending storage. Opening only changes the host-facing copy.
        var sealed = SocketMessageEvent(
            pooled: pooled, ackToken: ackToken, receivedAt: scheduler.nowMs())
        sealed.metadata.removeValue(forKey: OtpPushHint.codeKey)
        let identityEpoch = e2ee?.identityEpoch
        var event = sealed
        var duplicateEnc = false
        var opened = false
        var hintRuntime: E2eeRuntime?
        if let e2ee, e2ee.mode != .off {
            switch e2ee.openRelay(sealed) {
            case .plain:
                break
            case .opened(let copy, let duplicate):
                event = copy
                duplicateEnc = duplicate
                opened = true
            case .failed(let copy, let code):
                event = copy
                reportE2eeFailure(for: sealed, code: code)
            case .hint(let copy, _):
                event = copy
                if #available(iOS 17, *) {
                    hintRuntime = e2ee
                } else {
                    reportE2eeFailure(for: sealed, code: .noKey)
                }
            }
        }

        guard identityEpoch == e2ee?.identityEpoch else { return }
        let shown = event.forHost
        // Honour the same OTP intake toggle for plain and opened hints.
        if OtpPushHint.isOtp(metadata: shown.metadata), callbacks.consumeOtpHint?(shown) == true { return }

        let hintPresentation = hintRuntime.map { _ in
            HintPresentation(replacement: trackFallbackReplacement(messageId: messageId))
        }
        // An enabled hint keeps its fetch token in the runtime's protected file. UserDefaults holds the fallback frame.
        var stored = hintRuntime?.forStorage(sealed) ?? sealed
        stored.metadata.removeValue(forKey: E2eeDecryptor.fetchKey)
        storePending(stored)
        callbacks.onMessage?(shown)

        let shouldPost = shouldDisplayNotification && !duplicateEnc
        if shouldPost {
            let epoch = sessionEpoch
            let scope = presentationScope(identityEpoch: identityEpoch, opened: opened)
            // A copy APNs already showed is not posted again. The event above still went out.
            deliveredNotifications.deliveredNotification(forMessageId: messageId) { [weak self] delivered in
                guard let self else { return }
                self.scheduler.perform {
                    guard !self.stopped, epoch == self.sessionEpoch, scope.isCurrent() else {
                        hintPresentation?.fallbackFinished()
                        return
                    }
                    if delivered != nil {
                        self.markShown(messageId: messageId)
                        self.log("message \(messageId) is already in the notification centre; not posting")
                        hintPresentation?.fallbackFinished()
                    } else if hintPresentation?.consumedByOtp == true {
                        hintPresentation?.fallbackFinished()
                    } else {
                        self.post(shown, scope: scope, onCompletion: hintPresentation.map { pending in
                            { @Sendable in pending.fallbackFinished() }
                        })
                    }
                }
            }
        } else {
            hintPresentation?.fallbackFinished()
        }
        // Start after sending the fallback to the host and requesting any local presentation.
        if let hintRuntime, let identityEpoch {
            startHintFetch(sealed, e2ee: hintRuntime, epoch: identityEpoch, presentation: hintPresentation)
        }
    }

    private func presentationScope(identityEpoch: Int?, opened: Bool) -> SocketPresentationScope {
        let ownerStamp = opened ? e2ee?.notificationOwnerStamp : nil
        let isCurrentOwner: @Sendable () -> Bool = { [e2ee] in
            guard let ownerStamp else { return true }
            return e2ee?.ownsNotificationStamp(ownerStamp) == true
        }
        return SocketPresentationScope(isCurrent: { [e2ee] in
            identityEpoch == e2ee?.identityEpoch && (!opened || (e2ee?.canOpen == true && isCurrentOwner()))
        }, ownerStamp: ownerStamp, isCurrentOwner: isCurrentOwner)
    }

    private func post(_ event: SocketMessageEvent, scope: SocketPresentationScope,
                      onCompletion: (@Sendable () -> Void)? = nil) {
        let messageId = event.id
        presenter.post(event, alerting: takeAlertSlot(), scope: scope) { [weak self] posted in
            guard let self else { return }
            self.scheduler.perform {
                // A retired client shares its store with its replacement, so it writes nothing.
                guard !self.retired, scope.isCurrent() else { return }
                if posted {
                    self.markShown(messageId: messageId)
                    // DISPLAYED survives a disconnected socket.
                    self.tracker.queue(
                        messageId: messageId,
                        sinchMessageId: event.sinchMessageId,
                        status: .displayed)
                    self.flushIfConnected(.all)
                }
                onCompletion?()
            }
        }
    }

    /// `FAILED` with reason `e2ee:<code>`, queued after the DELIVERED of the same message (CONTRACT E17). The tracker keeps
    /// one `FAILED` per message, so a failure is reported once.
    private func reportE2eeFailure(for event: SocketMessageEvent, code: E2eeFailureCode) {
        tracker.queue(messageId: event.id, sinchMessageId: event.sinchMessageId, status: .failed,
                      reason: "e2ee:\(code.rawValue)")
        flushIfConnected(.all)
    }

    /// Joins the initial notification attempt and the fetch on the socket scheduler. The update always looks up what is
    /// still delivered after the initial attempt has finished.
    private final class HintPresentation: @unchecked Sendable {
        private var fallbackPending = true
        private var update: (@Sendable () -> Void)?
        private(set) var consumedByOtp = false
        let replacement: FallbackReplacement

        init(replacement: FallbackReplacement) {
            self.replacement = replacement
        }

        func afterFallback(consumedByOtp: Bool, _ update: @escaping @Sendable () -> Void) {
            self.consumedByOtp = consumedByOtp
            if fallbackPending {
                self.update = update
            } else {
                update()
            }
        }

        func fallbackFinished() {
            fallbackPending = false
            let ready = update
            update = nil
            ready?()
        }
    }

    /// The fetch runs off the scheduler. Its result stays valid across reconnects for the same identity.
    private func startHintFetch(_ sealed: SocketMessageEvent, e2ee: E2eeRuntime, epoch: Int,
                                presentation: HintPresentation?) {
        guard e2ee.identityEpoch == epoch else { return }
        e2ee.fetchRelayHint(sealed) { [weak self] result in
            guard let self else { return }
            self.scheduler.perform { [self] in
                guard !self.retired, e2ee.identityEpoch == epoch, e2ee.mode != .off else { return }
                switch result {
                case .opened(let copy, let duplicate):
                    let shown = copy.forHost
                    let consumedByOtp = OtpPushHint.isOtp(metadata: shown.metadata)
                        && self.callbacks.consumeOtpHint?(shown) == true
                    if consumedByOtp {
                        self.removePendingHint(messageId: shown.id)
                    } else {
                        // The same message id again, now with content the host can use to update its message.
                        self.callbacks.onMessage?(shown)
                    }
                    guard consumedByOtp || !duplicate else { return }
                    let scope = self.presentationScope(identityEpoch: epoch, opened: true)
                    guard let presentation else { return }
                    presentation.afterFallback(consumedByOtp: consumedByOtp) { [weak self, replacement = presentation.replacement] in
                        self?.updateDeliveredFallback(shown, scope: scope, replacement: replacement, remove: consumedByOtp)
                    }
                case .failed(let code):
                    self.reportE2eeFailure(for: sealed, code: code)
                case .cancelled:
                    return
                }
            }
        }
    }

    private func updateDeliveredFallback(_ copy: SocketMessageEvent, scope: SocketPresentationScope,
                                         replacement: FallbackReplacement, remove: Bool) {
        guard !retired, !stopped, shouldDisplayNotification, scope.isCurrent(), remove || replacement.isCurrent else {
            return
        }
        let messageId = copy.id
        deliveredNotifications.deliveredNotification(forMessageId: messageId) { [weak self] delivered in
            guard let self else { return }
            self.scheduler.perform {
                guard !self.retired, !self.stopped, self.shouldDisplayNotification, scope.isCurrent() else { return }
                guard let delivered else {
                    self.log("message \(messageId) is no longer in the notification centre; not posting its content")
                    return
                }
                if remove {
                    self.deliveredNotifications.removeDelivered(identifiers: [delivered.identifier])
                } else {
                    guard replacement.isCurrent else { return }
                    self.presenter.replaceDelivered(delivered, with: copy, scope: scope) { replacement.isCurrent }
                }
            }
        }
    }

    private func removePendingHint(messageId: String) {
        let remaining = shared.withLock {
            $0.pendingMessages.removeAll { $0.id == messageId }
            return $0.pendingMessages
        }
        store.savePendingMessages(remaining)
        e2ee?.fetched.retain(only: Set(remaining.map(\.id)))
    }

    func storePending(_ event: SocketMessageEvent) {
        guard !retired else { return }
        // Append and trim in one critical section, so a reader never sees capacity + 1.
        let (snapshot, dropped): ([SocketMessageEvent], SocketMessageEvent?) = shared.withLock {
            $0.pendingMessages.append(event)
            let dropped =
                $0.pendingMessages.count > SocketClient.pendingMessageCapacity
                ? $0.pendingMessages.removeFirst() : nil
            return ($0.pendingMessages, dropped)
        }
        if let dropped {
            log("pending message store full; dropped \(dropped.id)", level: .warning)
            // A fetched envelope leaves with its pending entry (R3-8).
            e2ee?.fetched.retain(only: Set(snapshot.map(\.id)))
        }
        store.savePendingMessages(snapshot)
    }

    /// Advances the cursor to the newest received message.
    ///
    /// Relay ids are opaque, so "newest" comes from `enqueued_at_unix_millis`. The
    /// cursor moves only for a message enqueued at or after the one it names. With no
    /// timestamps, arrival order decides. A dedupe hit (`onHit`) moves it only on a
    /// known, strictly newer timestamp.
    func advanceLastSeen(messageId: String, enqueuedAtMs: Int64, onHit: Bool = false) {
        guard !retired else { return }
        if onHit && !(enqueuedAtMs > 0 && (lastSeenEnqueuedAtMs == 0 || enqueuedAtMs > lastSeenEnqueuedAtMs)) {
            return
        }
        let known = enqueuedAtMs > 0 && lastSeenEnqueuedAtMs > 0
        if known && enqueuedAtMs < lastSeenEnqueuedAtMs {
            return
        }
        lastSeenMessageID = messageId
        lastSeenEnqueuedAtMs = max(enqueuedAtMs, 0)
        store.saveLastSeen(id: lastSeenMessageID, enqueuedAtMs: lastSeenEnqueuedAtMs)
    }

    /// Whether the next notification may alert. Only the first in each window alerts.
    /// The slot is taken when the post is attempted, so a burst cannot all alert.
    func takeAlertSlot() -> Bool {
        let now = scheduler.nowMs()
        if let last = lastAlertAtMs, now - last < SocketClient.notificationAlertWindowMs {
            return false
        }
        lastAlertAtMs = now
        return true
    }

    var shouldDisplayNotification: Bool {
        let rule = configuration?.displayNotifications ?? .whenUnhandled
        switch rule {
        case .never: return false
        case .always: return true
        case .whenUnhandled: return !presenter.handlerRegistered
        }
    }

    func markShown(messageId: String) {
        if let index = pendingMessages.firstIndex(where: { $0.id == messageId }) {
            pendingMessages[index].shown = true
            store.savePendingMessages(pendingMessages)
        }
    }

    func sinchMessageId(for messageId: String) -> String {
        pendingMessages.first(where: { $0.id == messageId })?.sinchMessageId
            ?? tracker.sinchMessageId(for: messageId)
            ?? ""
    }
}

extension SocketMessageEvent {
    /// Sealed transport fields and legacy OTP codes stay out of callbacks, pending reads and notifications.
    var forHost: SocketMessageEvent {
        var copy = self
        copy.metadata = E2eeLogRedaction.redacted(metadata)
        copy.metadata.removeValue(forKey: OtpPushHint.codeKey)
        copy.metadata.removeValue(forKey: E2eeRuntime.notificationOwnerKey)
        return copy
    }
}
