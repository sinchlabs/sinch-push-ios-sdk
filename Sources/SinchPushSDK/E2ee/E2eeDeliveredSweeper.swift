import Foundation
import SinchPushSDKNotificationExtension
import UIKit
import UserNotifications

/// The foreground half of the mode without a notification service extension (H19).
///
/// Without an extension a sealed push reaches the notification centre with its fallback text, and the envelope (or the
/// fetch token) stays in its `userInfo`. When the app comes to the foreground, and at launch, this opens every such
/// notification and replaces it, silently and under its own request identifier, with the decrypted content: the same
/// request the foreground fetch of a hint posts (`LocalDecryptedRequestBuilder`, `passive`), which `willPresent` answers
/// `[.list]` to, so the replacement never shows a second banner. Category and thread stay.
///
/// - What it does not do: route the content to the in-app UI or the host (the user has not opened anything; a tap does
///   that), or touch a notification that is not a sealed Sinch push.
/// - What the user sees: the lock screen and the banner show the fallback text until the app next opens. After that the
///   notification centre, the lock screen included, shows the real text (unless the user chose "Show Previews: When
///   Unlocked" or "Never" in the system settings). A replaced entry carries the time of the replacement.
/// - Order (CONTRACT M8): the decider reports DELIVERED first, then the open; a failure leaves the fallback text and is
///   reported once per message id by the ledger the other paths share. Oldest delivered first.
/// - H12: a decrypted copy replaces the entry even when its `enc` is in the shared set (another path routed it already, as a
///   background wake does). A silent update of the one entry is not the second banner H12 forbids.
/// - One listing of the notification centre opens the batch and one more closes it (what the user dismissed meanwhile is not
///   brought back, I5). The opens run off the main actor and the hints are fetched three at a time.
/// - What it leaves alone, before DELIVERED or any open: an entry addressed to another subscriber, one sealed to a key the
///   device does not hold, and one that failed for good already (a definitive failure, no retry waiting). A failure that
///   may pass (`no_key` from a key file not readable yet, a fetch that may succeed later) is looked at again; nothing is
///   swept at all while the protected data is unavailable (R6).
/// - The identity epoch is read at the start and after every suspension: a logout or a user switch retires the rest.
@MainActor
final class E2eeDeliveredSweeper {
    /// Hints fetched at the same time.
    static let fetchConcurrency = 3

    private let runtime: E2eeRuntime
    private let lookup: () -> DeliveredNotificationLookup
    private let decide: (_ userInfo: [AnyHashable: Any], _ requestIdentifier: String) -> PushPresentationDecision
    private let routeOtp: ([AnyHashable: Any]) -> Bool
    private let currentSubscriberId: () -> String?
    private let post: @MainActor (UNNotificationRequest) -> Void
    private let isProtectedDataAvailable: @MainActor () -> Bool
    private var running = false

    /// - Parameters:
    ///   - lookup: The notification centre. Made on first use, so a test that never sweeps does not touch it.
    ///   - decide: The cross-channel decider: it reports DELIVERED for a message nobody saw yet.
    ///   - routeOtp: Hands an opened OTP push to the OTP coordinator; `true` when it was one (it is then never rewritten).
    ///   - currentSubscriberId: The subscriber of the current identity; `nil` when it is not known yet.
    ///   - post: Adds a local notification request.
    ///   - isProtectedDataAvailable: `false` while the device has not been unlocked since boot: the key file cannot be read
    ///     then, so every open would fail as `no_key` (R6). Nothing is swept; the next foreground does it.
    init(runtime: E2eeRuntime,
         lookup: @escaping () -> DeliveredNotificationLookup,
         decide: @escaping (_ userInfo: [AnyHashable: Any], _ requestIdentifier: String) -> PushPresentationDecision,
         routeOtp: @escaping ([AnyHashable: Any]) -> Bool,
         currentSubscriberId: @escaping () -> String? = { nil },
         post: @escaping @MainActor (UNNotificationRequest) -> Void,
         isProtectedDataAvailable: @escaping @MainActor () -> Bool = { UIApplication.shared.isProtectedDataAvailable }) {
        self.runtime = runtime
        self.lookup = lookup
        self.decide = decide
        self.routeOtp = routeOtp
        self.currentSubscriberId = currentSubscriberId
        self.post = post
        self.isProtectedDataAvailable = isProtectedDataAvailable
    }

    /// Starts one sweep unless one runs. Only the mode without an extension sweeps: with the extension, the banner already
    /// shows the opened text. Nothing is swept while the protected data is unavailable (R6).
    @discardableResult
    func sweep() -> Task<Void, Never>? {
        guard runtime.canOpen, runtime.mode == .appOnly, !running, isProtectedDataAvailable() else { return nil }
        running = true
        return Task { @MainActor [weak self] in
            await self?.run()
            self?.running = false
        }
    }

    // MARK: One sweep

    /// One notification the sweep is to look at: the entry and the message id it is known by.
    private struct Candidate: @unchecked Sendable {
        var notification: DeliveredNotificationMatch
        var messageId: String
    }

    /// An opened push, ready to replace its entry.
    private struct Ready {
        var candidate: Candidate
        var merged: [AnyHashable: Any]
        var title: String?
        var body: String?
    }

    /// The result of the synchronous open of one candidate, carried across the hop off the main actor.
    private struct Prepared: @unchecked Sendable {
        var candidate: Candidate
        var result: E2eeAppOpen
    }

    private func run() async {
        let epoch = runtime.identityEpoch
        let lookup = self.lookup()
        let delivered = await all(lookup)
        guard runtime.canOpen, runtime.identityEpoch == epoch else { return }

        // Oldest delivered first (a replaced entry shows the time of its replacement).
        let sealed = delivered.enumerated()
            .filter { isSealedSinchPush($0.element) }
            .sorted { lhs, rhs in
                let left = lhs.element.date ?? .distantPast, right = rhs.element.date ?? .distantPast
                return left == right ? lhs.offset < rhs.offset : left < right
            }
            .map { entry in
                Candidate(notification: entry.element,
                          messageId: PushMessageIdentity.messageId(userInfo: entry.element.userInfo,
                                                                   requestIdentifier: entry.element.identifier)
                              ?? entry.element.identifier)
            }
        guard !sealed.isEmpty else { return }

        // Before DELIVERED and before any open: not this user's, not a key we hold, already over (R6, R7).
        let subscriber = currentSubscriberId()
        let runtime = self.runtime
        let eligible = await Self.offMain { Self.eligible(sealed, runtime: runtime, subscriber: subscriber) }
        guard runtime.canOpen, runtime.identityEpoch == epoch, !eligible.isEmpty else { return }

        // DELIVERED first, from the visible keys (M8). A message another channel delivered already is that channel's: its
        // copy is the one with the real text, so the fallback goes (R13).
        var survivors: [Candidate] = []
        var superseded: [String] = []
        for candidate in eligible {
            if decide(E2eeRuntime.stripped(candidate.notification.userInfo), candidate.notification.identifier) == .suppress {
                superseded.append(candidate.notification.identifier)
            } else {
                survivors.append(candidate)
            }
        }
        if !superseded.isEmpty { lookup.removeDelivered(identifiers: superseded) }
        guard !survivors.isEmpty else { return }

        // The opens of inline envelopes (HPKE) run off the main actor.
        let toOpen = survivors
        let prepared = await Self.offMain { Self.prepareAll(toOpen, runtime: runtime) }
        guard runtime.canOpen, runtime.identityEpoch == epoch else { return }

        var ready: [Int: Ready] = [:]
        var hints: [(index: Int, candidate: Candidate)] = []
        for (index, entry) in prepared.enumerated() {
            switch entry.result {
            case .plain:
                continue
            case .opened(let info, _, let opened):
                ready[index] = Ready(candidate: entry.candidate, merged: info, title: opened.content.title,
                                     body: opened.content.body)
            case .failed(let info, _):
                // The fallback stays; the ledger reports the failure once per message id, after the DELIVERED above.
                runtime.reportFailure(userInfo: info)
            case .hint:
                hints.append((index, entry.candidate))
            }
        }

        // Hints are fetched on the fetch executor, a few at a time (B1). `fetchHint` reports a failure itself and queues it.
        var fetched: [Int: E2eeHintResult] = [:]
        if !hints.isEmpty {
            fetched = await fetchHints(hints.map { ($0.index, E2eeRuntime.stringPayload($0.candidate.notification.userInfo)) })
            guard runtime.canOpen, runtime.identityEpoch == epoch else { return }
        }
        var fetchedIds: [String] = []
        for (index, candidate) in hints {
            guard let result = fetched[index] else { continue }
            switch result {
            case .opened(let map, _, _):
                ready[index] = Ready(candidate: candidate, merged: E2eeRuntime.merged(candidate.notification.userInfo, with: map),
                                     title: map["title"], body: map["body"])
                fetchedIds.append(candidate.messageId)
            case .failed:
                continue
            case .cancelled:
                return
            }
        }

        // In the order of the notification centre; the OTP branch only after the decrypt (K11): its screen is the UI, and a
        // code never stays in the notification centre. The delivered fallback of one is removed, so it is not hinted again
        // at every foreground (R11).
        var postable: [Ready] = []
        var handedToOtp: [String] = []
        for index in ready.keys.sorted() {
            guard let entry = ready[index] else { continue }
            if routeOtp(entry.merged) {
                handedToOtp.append(entry.candidate.notification.identifier)
            } else if entry.candidate.notification.userInfo[OtpPushHint.kindKey] as? String != OtpPushHint.kindValue,
                      entry.merged[OtpPushHint.kindKey] as? String != OtpPushHint.kindValue {
                postable.append(entry)
            }
        }
        if !handedToOtp.isEmpty { lookup.removeDelivered(identifiers: handedToOtp) }

        // The hints that opened are done: their retry entry goes (R4). The retry file is sealed: off the main actor.
        if !fetchedIds.isEmpty {
            let done = fetchedIds
            await Self.offMain { for id in done { runtime.hintFetchedBySweep(messageId: id, epoch: epoch) } }
            guard runtime.canOpen, runtime.identityEpoch == epoch else { return }
        }
        guard !postable.isEmpty else { return }

        // An entry may have been dismissed, or tapped (the system removes it), while the opens ran (I5): one listing for
        // the whole batch.
        let stillThere = Set(await all(lookup).map(\.identifier))
        guard runtime.canOpen, runtime.identityEpoch == epoch else { return }
        for entry in postable where stillThere.contains(entry.candidate.notification.identifier) {
            post(LocalDecryptedRequestBuilder.makeRequest(
                messageId: entry.candidate.messageId, requestIdentifier: entry.candidate.notification.identifier,
                title: entry.title, body: entry.body, userInfo: entry.merged,
                categoryIdentifier: entry.candidate.notification.categoryIdentifier,
                threadIdentifier: entry.candidate.notification.threadIdentifier, passive: true, swept: true,
                ownerStamp: runtime.notificationOwnerStamp))
        }
    }

    private func isSealedSinchPush(_ notification: DeliveredNotificationMatch) -> Bool {
        guard !notification.isSocketPosted, !LocalDecryptedRequestBuilder.isReplacement(userInfo: notification.userInfo) else {
            return false
        }
        return E2eeDecryptor.isSealed(E2eeRuntime.stringPayload(notification.userInfo))
    }

    private func all(_ lookup: DeliveredNotificationLookup) async -> [DeliveredNotificationMatch] {
        await withCheckedContinuation { continuation in
            lookup.allDelivered { continuation.resume(returning: $0) }
        }
    }

    /// Fetches the hints `jobs` carry, at most ``fetchConcurrency`` at a time, and answers by the index of the job.
    private func fetchHints(_ jobs: [(Int, [String: String])]) async -> [Int: E2eeHintResult] {
        let runtime = self.runtime
        var results: [Int: E2eeHintResult] = [:]
        await withTaskGroup(of: (Int, E2eeHintResult).self) { group in
            var iterator = jobs.makeIterator()
            for _ in 0..<Self.fetchConcurrency {
                guard let job = iterator.next() else { break }
                group.addTask { (job.0, await runtime.fetchHint(payload: job.1)) }
            }
            while let (index, result) = await group.next() {
                results[index] = result
                if let job = iterator.next() {
                    group.addTask { (job.0, await runtime.fetchHint(payload: job.1)) }
                }
            }
        }
        return results
    }

    // MARK: Off the main actor

    /// Runs `work` away from the main actor: the key store, the retry file and the HPKE open all read files or take time.
    private nonisolated static func offMain<T: Sendable>(_ work: @escaping @Sendable () -> T) async -> T {
        await Task.detached(priority: .userInitiated) { work() }.value
    }

    /// The entries the sweep opens: not addressed to another subscriber, sealed to a key the device holds (an inline envelope
    /// names it in `sinch.push.kid`; a hint does not), and not failed for good (R6, R7).
    private nonisolated static func eligible(_ candidates: [Candidate], runtime: E2eeRuntime, subscriber: String?) -> [Candidate] {
        let held = Set(runtime.keyStore.heldKeys().map { E2eeBase64URL.encode($0.kid) })
        let terminal = runtime.terminalFailures(among: candidates.map(\.messageId))
        return candidates.filter { candidate in
            let info = candidate.notification.userInfo
            let target = PushMessageIdentity.subscriberId(userInfo: info)
            guard runtime.acceptsSubscriber(target) else { return false }
            if let subscriber, let target, target != subscriber { return false }
            if let kid = info[E2eeDecryptor.kidKey] as? String, !held.contains(kid) { return false }
            return !terminal.contains(candidate.messageId)
        }
    }

    private nonisolated static func prepareAll(_ candidates: [Candidate], runtime: E2eeRuntime) -> [Prepared] {
        candidates.map { Prepared(candidate: $0, result: runtime.prepare($0.notification.userInfo)) }
    }
}
