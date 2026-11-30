import Foundation
import UIKit

/// Answering (screen button or the host's `respond`), the in-memory `RespondOtp` job with its backoff retry, expiry,
/// and the local previews. The result is never logged (D16).
extension OtpCoordinator {
    /// The local checks, then the entry is `answered` at once, the screen closes, the next request is delivered and a
    /// job sends the answer. `nil` = accepted for sending.
    func answer(_ entry: Entry, result: String) -> OtpRespondError? {
        if entry.state == .answered { return .alreadyAnswered }
        guard OtpResultPolicy.isAllowed(result, for: entry.request) else { return .invalidResult }
        if entry.state == .expired || entry.request.expiresAt <= deps.now() {
            expire(entry)
            return .expired
        }
        cancelTimer(entry)
        // Terminal before the screen and the host hear of anything: a callback may answer again.
        entry.state = .answered
        let id = entry.request.messageId
        let epoch = self.epoch
        close(entry, answered: true)
        // The answer is accepted: the notification has nothing left to offer, whatever the server says later.
        dismissNotification(entry)
        // The job exists, under this epoch, before anything can call out: a logout inside a callback drops it.
        let job = entry.simulated ? nil : Job(messageId: id, result: result, expiresAt: entry.request.expiresAt,
                                              epoch: epoch)
        if let job { jobs.append(job) }
        if presentingId == id { dropPresentation(animated: true) }
        guard epoch == self.epoch else { return nil }
        dispatch()
        guard epoch == self.epoch else { return nil }
        guard let job else {
            emit(.answered(requestId: id, result: result, outcome: .localOnly))
            return nil
        }
        attempt(job)
        return nil
    }

    /// The request leaves `entries` for the terminal ids: only its id and expiry stay.
    func close(_ entry: Entry, answered: Bool) {
        entries.removeAll { $0 === entry }
        terminal[entry.request.messageId] = Terminal(expiresAt: entry.request.expiresAt, answered: answered,
                                                     isFallback: entry.isFallback)
    }

    // MARK: - RespondOtp job

    /// One send. A job is dropped by `identityChanged()`; its late result is ignored then.
    private func attempt(_ job: Job) {
        guard jobs.contains(where: { $0 === job }), !job.running, job.epoch == epoch else { return }
        if deps.now() >= job.expiresAt {
            finish(job, .failed("expired_before_sent"))
            return
        }
        job.running = true
        let epoch = job.epoch
        let jobId = ObjectIdentifier(job)
        Task { [self] in
            let outcome: Result<OtpServerOutcome, Error>
            do {
                guard let api = await deps.server() else { throw OtpNoSession() }
                // Never send under another user's session, nor a job a real row superseded while it waited.
                guard isQueued(jobId, epoch: epoch) else { return }
                guard let owner = lastOwner else { throw OtpNoSession() }
                outcome = .success(try await api.respond(
                    messageId: job.messageId, result: job.result, owner: owner, expiresAt: job.expiresAt) { [weak self] in
                        await self?.isQueued(jobId, epoch: epoch) == true })
            } catch {
                outcome = .failure(error)
            }
            job.running = false
            guard epoch == self.epoch, jobs.contains(where: { $0 === job }) else { return }
            switch outcome {
            case .success(let server): finish(job, Self.answerOutcome(server))
            case .failure(let error): failed(job, error)
            }
        }
    }

    /// The job is still the queued one, under the identity it was given under. A supersession (or a logout) removes
    /// it from `jobs` without a new epoch, so the epoch alone does not tell.
    private func isQueued(_ job: ObjectIdentifier, epoch: UInt64) -> Bool {
        epoch == self.epoch && jobs.contains { ObjectIdentifier($0) == job }
    }

    private static func answerOutcome(_ server: OtpServerOutcome) -> OtpAnswerOutcome {
        switch server {
        case .accepted: .accepted
        case .alreadyAnswered: .alreadyAnswered
        case .expired: .expired
        case .unspecified: .failed("unspecified")
        }
    }

    private func failed(_ job: Job, _ error: Error) {
        if GrpcOtpServerAPI.isTransient(error) {
            job.failures += 1
            let backoff = min(Self.retryBase * pow(2, Double(job.failures - 1)), Self.retryMax)
            let left = max(job.expiresAt.timeIntervalSince(deps.now()), 0)
            job.timer = deps.timer.schedule(after: min(backoff, left)) { [weak self] in
                job.timer = nil
                self?.attempt(job)
            }
            return
        }
        if error is OtpExpiredBeforeSent {
            finish(job, .failed("expired_before_sent"))
            return
        }
        if error is OtpIdentityMismatch {
            finish(job, .failed("identity_mismatch"))
            return
        }
        let code = (error as? GrpcWebError)?.grpcStatusCode
        switch code {
        case GrpcWebStatus.invalidArgument:
            Logger.warning("the server rejected the OTP answer")
            finish(job, .rejected("invalid_argument"))
        case GrpcWebStatus.notFound:
            Logger.warning("the server does not know the OTP request")
            finish(job, .rejected("not_found"))
        default:
            finish(job, .failed("rpc_\(code.map(GrpcOtpServerAPI.statusReason) ?? "error")"))
        }
    }

    /// Settles the job once: the event.
    private func finish(_ job: Job, _ outcome: OtpAnswerOutcome) {
        guard let index = jobs.firstIndex(where: { $0 === job }) else { return }
        jobs.remove(at: index)
        job.timer?.cancel()
        job.timer = nil
        emit(.answered(requestId: job.messageId, result: job.result, outcome: outcome))
    }

    /// The app is active again: the answers that wait for a backoff go at once.
    func retryWaitingJobs() {
        for job in jobs where !job.running && job.timer != nil {
            job.timer?.cancel()
            job.timer = nil
            attempt(job)
        }
    }

    // MARK: - Expiry

    func armExpiry(_ entry: Entry) {
        let seconds = entry.request.expiresAt.timeIntervalSince(deps.now())
        entry.timer = deps.timer.schedule(after: seconds) { [weak self, weak entry] in
            guard let self, let entry else { return }
            entry.timer = nil
            guard entry.isOpen else { return }
            if entry.request.expiresAt <= deps.now() { expire(entry) } else { armExpiry(entry) }
        }
    }

    /// Local only: the screen closes, the host is told, the notification goes, nothing is sent (D12). Stops at once
    /// when a callback logged out.
    func expire(_ entry: Entry) {
        let epoch = self.epoch
        guard let wasHandedOff = settleExpiry(entry) else { return }
        guard epoch == self.epoch else { return }
        announceExpiry(entry.request.messageId, wasHandedOff: wasHandedOff)
        guard epoch == self.epoch else { return }
        dispatch()
    }

    /// The state change of an expiry, with no callout. `nil`: the entry was not open; else whether it was handed off.
    func settleExpiry(_ entry: Entry) -> Bool? {
        guard entry.isOpen else { return nil }
        let wasHandedOff = entry.state == .handedOff
        cancelTimer(entry)
        entry.state = .expired
        close(entry, answered: false)
        dismissNotification(entry)
        if presentingId == entry.request.messageId { dropPresentation(animated: true) }
        return wasHandedOff
    }

    /// The host's delegate and the event of an expiry; the caller checks the epoch afterwards.
    func announceExpiry(_ id: String, wasHandedOff: Bool) {
        let epoch = self.epoch
        if wasHandedOff { delegate?.otpRequestExpired(requestId: id) }
        guard epoch == self.epoch else { return }
        emit(.expired(requestId: id))
    }

    // MARK: - Local preview (all builds) and lab (Debug)

    /// The lab's preview (Debug): shown or handed off like a real request, never listed away, never sent (the event
    /// outcome is `localOnly`). It renders the local appearance without media downloads.
    func simulate(_ request: OtpRequest) {
        guard isEnabled else { return }
        let epoch = self.epoch
        adopt(request, simulated: true, trigger: .local)
        guard epoch == self.epoch else { return }
        dispatch()
    }

    /// An offline preview with optional legacy appearance and bundled logo.
    func preview(_ request: OtpRequest, template: OtpTemplate? = nil, logo: UIImage? = nil) {
        guard isEnabled else { return }
        var shown = template?.sanitized()
        shown?.imageUrl = ""
        let epoch = self.epoch
        adopt(request, simulated: true, previewTemplate: shown, previewLogo: logo, trigger: .local)
        guard epoch == self.epoch else { return }
        dispatch()
    }

    #if DEBUG
    /// The open requests, with their codes.
    var pendingRequests: [OtpRequest] {
        entries.filter(\.isOpen).map(\.request)
    }

    func fetchTemplate(templateId: String?, version: UInt32?) async -> (OtpTemplate, OtpTemplateSource) {
        let epoch = self.epoch
        let resolved = await deps.templates.resolve(templateId: templateId, pushedVersion: version)
        guard epoch == self.epoch else { return (.builtInDefault, .defaultAfterFailure("identity_changed")) }
        emit(.templateResolved(templateId: templateId, version: resolved.0.version, source: resolved.1))
        return resolved
    }
    #endif
}

/// There is no session to send with: transient, the job tries again.
struct OtpNoSession: Error {}
