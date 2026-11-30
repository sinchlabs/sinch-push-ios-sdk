import Foundation
import UIKit

/// A hint or a tap that found no session yet.
struct OtpWaitingHint: Equatable {
    let messageId: String
    var trigger: OtpTrigger
    /// What the hint carried for the demo fallback; kept only while the list waits for a session.
    var demo: OtpDemoHint?
}

extension OtpRequest {
    /// The request as events show it: never with the code (D16).
    var withoutCode: OtpRequest {
        OtpRequest(messageId: messageId, mode: mode, code: nil, templateId: templateId, expiresAt: expiresAt,
                   templateVersion: templateVersion, templateHash: templateHash)
    }
}

/// How requests come in: every channel ends in a `ListPendingOtpRequests` call (the push and the relay frame are
/// hints only).
extension OtpCoordinator {
    /// An APNs push or a relay frame names a message. Active: a filtered list now. Not active: the next foreground
    /// lists (unfiltered, ignoring the throttle).
    /// `demo` (the payload's mode and subscriber id) goes only to the filtered list: an inactive hint drops it.
    func hint(messageId: String, trigger: OtpTrigger, demo: OtpDemoHint? = nil) {
        guard isEnabled else { return }
        if deps.isAppActive() {
            startList(messageId: messageId, trigger: trigger, demo: demo)
        } else {
            hintWhileInactive = true
        }
    }

    /// The user tapped the OTP notification (also on a cold launch): a filtered list now, ignoring the throttle and
    /// the activity. Without a session the id waits for it.
    func tap(messageId: String, demo: OtpDemoHint? = nil) {
        guard isEnabled else { return }
        startList(messageId: messageId, trigger: .tap, demo: demo)
    }

    /// The app became active: deliver what is open, list when due, and send the answers that waited.
    func appDidBecomeActive() {
        guard isEnabled else { return }
        dispatch()
        if hintWhileInactive || isForegroundListDue { startList(messageId: nil, trigger: .foreground) }
        retryWaitingJobs()
    }

    /// The SDK has a session (login, cold-launch restore, a token refresh). `ownerKey` is `appId|projectId|userId`.
    /// Another owner than the last one is another user: everything of the old one goes first.
    func sessionSet(ownerKey: String?, isCurrent: () -> Bool = { true }) {
        if let ownerKey, let lastOwner, lastOwner != ownerKey {
            let expectedEpoch = epoch + 1
            identityChanged()
            guard epoch == expectedEpoch else { return }
        }
        guard isCurrent() else { return }
        if let ownerKey { lastOwner = ownerKey }
        guard isEnabled else { return }
        let waiting = waitingHints
        waitingHints = []
        if !waiting.isEmpty {
            for hint in waiting { startList(messageId: hint.messageId, trigger: hint.trigger, demo: hint.demo) }
        } else if deps.isAppActive(), isForegroundListDue {
            // A token refresh sets the session again: the throttle keeps it from listing every time.
            startList(messageId: nil, trigger: .session)
        }
    }

    /// No unfiltered list yet (or since the last user change), or the last one is at least 30 s old.
    var isForegroundListDue: Bool {
        lastListAt.map { deps.now().timeIntervalSince($0) >= Self.foregroundListInterval } ?? true
    }

    // MARK: - List

    /// `ListPendingOtpRequests`; `messageId` filters to one request, `nil` lists all.
    func startList(messageId: String?, trigger: OtpTrigger, demo: OtpDemoHint? = nil) {
        if let messageId {
            guard listsInFlight.insert(messageId).inserted else {
                // A tap that joins a list in flight keeps its intent: that list ends as a tap.
                if trigger == .tap { tapsInFlight.insert(messageId) }
                return
            }
        } else {
            lastListAt = deps.now()
            hintWhileInactive = false
        }
        let epoch = self.epoch
        listSeq += 1
        let seq = listSeq
        Task { await self.runList(messageId: messageId, trigger: trigger, demo: demo, epoch: epoch, seq: seq) }
    }

    private func runList(messageId: String?, trigger: OtpTrigger, demo: OtpDemoHint?, epoch: UInt64,
                         seq: Int) async {
        defer {
            if let messageId, epoch == self.epoch {
                listsInFlight.remove(messageId)
                tapsInFlight.remove(messageId)
            }
        }
        // No owner yet (a session exists but `sessionSet` has not arrived) counts as no session.
        let session = await deps.server()
        guard isEnabled, epoch == self.epoch else { return }
        guard let api = session, let owner = lastOwner else {
            if let messageId {
                let waiting = intent(trigger, messageId)
                if let index = waitingHints.firstIndex(where: { $0.messageId == messageId }) {
                    // A tap keeps its intent over a push; a waiting tap is never downgraded.
                    if waiting == .tap { waitingHints[index].trigger = .tap }
                } else {
                    waitingHints.append(OtpWaitingHint(messageId: messageId, trigger: waiting, demo: demo))
                }
            } else {
                lastListAt = nil
            }
            return
        }
        let rows: [OtpRequest]
        do {
            rows = try await api.listPending(messageId: messageId, owner: owner) { [weak self] in await self?.epoch == epoch }
        } catch {
            guard isEnabled, epoch == self.epoch else { return }
            Logger.warning("listing pending OTP requests failed")
            emit(.listFailed(reason: Self.reason(of: error)))
            guard epoch == self.epoch else { return }
            if let messageId, demoFallback != nil, Self.isUnimplemented(error), listSucceededEpoch != epoch,
               isForCurrentSubscriber(demo) {
                adoptDemoFallback(messageId: messageId, mode: demo?.mode, trigger: intent(trigger, messageId))
            }
            return
        }
        guard isEnabled, epoch == self.epoch else { return }
        listSucceededEpoch = epoch
        apply(rows, filter: messageId, trigger: intent(trigger, messageId), seq: seq)
    }

    /// A list ends as a tap when a tap joined it while it was in flight.
    private func intent(_ trigger: OtpTrigger, _ messageId: String?) -> OtpTrigger {
        messageId.map { tapsInFlight.contains($0) } == true ? .tap : trigger
    }

    /// The server has no OTP API yet (`UNIMPLEMENTED`): the only error the demo fallback answers.
    static func isUnimplemented(_ error: Error) -> Bool {
        (error as? GrpcWebError)?.grpcStatusCode == GrpcWebStatus.unimplemented
    }

    /// A short reason for `listFailed`; never carries a code or a result.
    static func reason(of error: Error) -> String {
        if error is OtpIdentityMismatch { return "identity_mismatch" }
        if let error = error as? GrpcWebError {
            if let code = error.grpcStatusCode { return "rpc_\(GrpcOtpServerAPI.statusReason(code))" }
            if case .missingStatus = error { return "missing_grpc_status" }
        }
        return "failed"
    }

    private func apply(_ rows: [OtpRequest], filter messageId: String?, trigger: OtpTrigger, seq: Int) {
        // A callback may log out: nothing of the old identity goes on after that.
        let epoch = self.epoch
        let now = deps.now()
        terminal = terminal.filter { $0.value.expiresAt.addingTimeInterval(Self.terminalKeep) >= now }
        filteredCoverage = filteredCoverage.filter { $0.value.at.addingTimeInterval(Self.terminalKeep) >= now }
        let returned = Set(rows.map(\.messageId))
        if let messageId {
            if seq > (latestCoverage(for: messageId)?.seq ?? 0) {
                let present = returned.contains(messageId)
                filteredCoverage[messageId] = (seq, present, now)
                // A tapped notification can come back for a terminal request. An open entry is removed by withdrawal.
                if trigger == .tap, !present, entry(messageId) == nil {
                    deps.notifications.removeDelivered(messageId: messageId)
                }
            }
        } else if seq > (newestFull?.seq ?? 0) {
            newestFull = (seq, returned)
            filteredCoverage = filteredCoverage.filter { $0.value.seq > seq }
        }
        // Phase 1 settles every omission without a callout; phase 2 tells the host. So no callback sees another
        // omission unreconciled, and no dispatch hands off a request this list takes back.
        for entry in entries where entry.isOpen && !entry.simulated {
            let id = entry.request.messageId
            let gone = messageId.map { $0 == id && !returned.contains(id) } ?? !returned.contains(id)
            guard gone, latestCoverage(for: id)?.seq == seq else { continue }
            // Past its deadline the list omits it because it ran out, not because it was taken back.
            if entry.request.expiresAt <= now {
                unannounced.append((id, settleExpiry(entry) ?? false, true))
            } else {
                unannounced.append((id, settleWithdrawal(entry), false))
            }
        }
        // Each item leaves the queue before its callout, so a logout inside one closes only the rest, once each.
        while !unannounced.isEmpty {
            let item = unannounced.removeFirst()
            if item.expired {
                announceExpiry(item.id, wasHandedOff: item.wasHandedOff)
            } else {
                announceWithdrawal(item.id, wasHandedOff: item.wasHandedOff)
            }
            guard epoch == self.epoch else { return }
        }
        for row in rows {
            if let coverage = latestCoverage(for: row.messageId), coverage.seq > seq, !coverage.present { continue }
            // The server lists it after all: a demo fallback of the same id, and what it left, make way.
            if supersedeFallback(row.messageId) {
                delegate?.otpRequestClosed(requestId: row.messageId)
                guard epoch == self.epoch else { return }
            }
            adopt(row, simulated: false, trigger: trigger)
            guard epoch == self.epoch else { return }
        }
        dispatch()
    }

    private func latestCoverage(for id: String) -> (seq: Int, present: Bool)? {
        if let filtered = filteredCoverage[id] { return (filtered.seq, filtered.present) }
        return newestFull.map { ($0.seq, $0.ids.contains(id)) }
    }

    /// Takes a request in unless it is known (open or terminal, so an answered one does not come back) or already
    /// expired. The `received` event may reach host code: the caller checks the epoch afterwards.
    @discardableResult
    func adopt(_ request: OtpRequest, simulated: Bool, previewTemplate: OtpTemplate? = nil,
               previewLogo: UIImage? = nil, isFallback: Bool = false, trigger: OtpTrigger) -> Entry? {
        guard entry(request.messageId) == nil, terminal[request.messageId] == nil,
              request.expiresAt > deps.now() else { return nil }
        let entry = Entry(request: request, simulated: simulated, previewTemplate: previewTemplate,
                          previewLogo: previewLogo, isFallback: isFallback)
        entries.append(entry)
        armExpiry(entry)
        emit(.received(request.withoutCode, trigger: trigger))
        return entry
    }

    /// A request the server lists replaces a demo-fallback one of the same id: its open entry, its terminal record
    /// (answered or expired locally) and its queued answer go, with no event. Returns whether the open entry had been
    /// handed to the host, which the caller tells; the caller checks the epoch afterwards.
    private func supersedeFallback(_ id: String) -> Bool {
        var wasHandedOff = false
        if let entry = entry(id), entry.isFallback {
            wasHandedOff = settleWithdrawal(entry)
            dropJobs(for: id)
        }
        if terminal[id]?.isFallback == true {
            terminal[id] = nil
            dropJobs(for: id)
        }
        return wasHandedOff
    }

    private func dropJobs(for id: String) {
        for job in jobs where job.messageId == id { job.timer?.cancel() }
        jobs.removeAll { $0.messageId == id }
    }

    /// The state change of a withdrawal, with no callout: whether the entry was handed off.
    private func settleWithdrawal(_ entry: Entry) -> Bool {
        let wasHandedOff = entry.state == .handedOff
        cancelTimer(entry)
        entries.removeAll { $0 === entry }
        dismissNotification(entry)
        if presentingId == entry.request.messageId { dropPresentation(animated: true) }
        return wasHandedOff
    }

    /// The server no longer lists an open request: the host is told; the caller checks the epoch afterwards.
    private func announceWithdrawal(_ id: String, wasHandedOff: Bool) {
        let epoch = self.epoch
        if wasHandedOff { delegate?.otpRequestClosed(requestId: id) }
        guard epoch == self.epoch else { return }
        emit(.withdrawn(requestId: id))
    }
}
