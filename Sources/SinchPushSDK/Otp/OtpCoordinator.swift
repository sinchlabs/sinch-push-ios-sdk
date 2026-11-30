import Foundation
import UIKit
import UserNotifications

/// The template source of the coordinator. `OtpTemplateRepository` is the live one.
protocol OtpTemplateResolving: Sendable {
    func resolve(templateId: String?, pushedVersion: UInt32?) async -> (OtpTemplate, OtpTemplateSource)
    func clear()
}

extension OtpTemplateRepository: OtpTemplateResolving {}

/// Removes the delivered system notification of a closed request (D18).
@MainActor
protocol OtpDeliveredNotificationRemoving {
    func removeDelivered(messageId: String)
}

/// `UNUserNotificationCenter`: the delivered notifications whose `userInfo["sinch.push.message_id"]` is the id. The
/// notification's request identifier is the APNs one, not the message id.
struct OtpDeliveredNotificationRemover: OtpDeliveredNotificationRemoving {
    func removeDelivered(messageId: String) {
        // `UNUserNotificationCenter` needs an app or extension bundle (a bare test runner has none).
        guard ["app", "appex"].contains(Bundle.main.bundleURL.pathExtension) else { return }
        let center = UNUserNotificationCenter.current()
        center.getDeliveredNotifications { notifications in
            let identifiers = notifications
                .filter { ($0.request.content.userInfo[OtpPushHint.messageIDKey] as? String) == messageId }
                .map(\.request.identifier)
            guard !identifiers.isEmpty else { return }
            UNUserNotificationCenter.current().removeDeliveredNotifications(withIdentifiers: identifiers)
        }
    }
}

@MainActor
protocol OtpTimerToken: AnyObject {
    func cancel()
}

/// One-shot timers on the main actor, injected so tests fire them by hand.
@MainActor
protocol OtpTimer {
    func schedule(after seconds: TimeInterval, _ fire: @escaping @MainActor () -> Void) -> OtpTimerToken
}

@MainActor
final class TaskOtpTimer: OtpTimer {
    private final class Token: OtpTimerToken {
        var task: Task<Void, Never>?
        func cancel() { task?.cancel() }
    }

    func schedule(after seconds: TimeInterval, _ fire: @escaping @MainActor () -> Void) -> OtpTimerToken {
        let token = Token()
        token.task = Task { @MainActor in
            do { try await Task.sleep(for: .seconds(max(0, seconds))) } catch { return }
            fire()
        }
        return token
    }
}

/// The pull-model OTP coordinator (CONTRACT section 0, P1-P7). A push or a relay frame is only a hint: the coordinator
/// lists the pending requests from the server, keeps them in memory, shows the oldest one on the SDK screen (or hands
/// them to the host's `SinchOtpDelegate`) and answers with `RespondOtp`, retrying transient failures in memory until
/// `expiresAt`. Nothing is persisted. Expiry is local and sends nothing (D12).
///
/// Every asynchronous step captures the `epoch` first and drops its result when `identityChanged()` bumped it, so
/// nothing of one user is shown or sent under another.
///
/// The code and the result are never logged (D16). Threading: main actor.
@MainActor
final class OtpCoordinator {
    enum State { case pending, resolving, shown, handedOff, answered, expired }

    final class Entry {
        let request: OtpRequest
        var state = State.pending
        var timer: OtpTimerToken?
        /// A local preview: never listed away, never sent.
        let simulated: Bool
        /// The host's own template of a `SinchOtp.preview` (sanitised, no image): shown as is, never resolved. `nil`
        /// for a real request, which uses the local appearance at presentation.
        let previewTemplate: OtpTemplate?
        /// The host's logo of a `SinchOtp.preview`, shown in the image slot with no network. Only a preview has one.
        let previewLogo: UIImage?
        /// Made by `OtpDemoFallback`, not listed by the server: a successful list of the same id replaces it.
        let isFallback: Bool

        init(request: OtpRequest, simulated: Bool, previewTemplate: OtpTemplate? = nil, previewLogo: UIImage? = nil,
             isFallback: Bool = false) {
            self.request = request
            self.isFallback = isFallback
            self.simulated = simulated
            self.previewTemplate = previewTemplate
            self.previewLogo = previewLogo
        }

        var isOpen: Bool { state != .answered && state != .expired }
    }

    /// One RespondOtp job: retried in memory until the request expires. It keeps what the answer needs and nothing
    /// else: never the request or its code.
    final class Job {
        let messageId: String
        let result: String
        let expiresAt: Date
        /// The identity the answer was given under: a job of an older epoch is never sent.
        let epoch: UInt64
        var failures = 0
        var timer: OtpTimerToken?
        var running = false

        init(messageId: String, result: String, expiresAt: Date, epoch: UInt64) {
            self.messageId = messageId
            self.result = result
            self.expiresAt = expiresAt
            self.epoch = epoch
        }
    }

    /// An answered or expired request, kept as an id only (no `OtpRequest`, no code), so a later list does not adopt
    /// it again and `respond` still tells `.alreadyAnswered` from `.expired`.
    struct Terminal {
        let expiresAt: Date
        let answered: Bool
        /// Left by a demo-fallback request: a successful list of the id forgets it.
        var isFallback = false
    }

    struct Dependencies {
        /// The server API of the current session; `nil` while there is no session.
        var server: @MainActor () async -> OtpServerAPI?
        var templates: OtpTemplateResolving
        var presenter: OtpPresenting
        var notifications: OtpDeliveredNotificationRemoving
        var now: @MainActor () -> Date
        var isAppActive: @MainActor () -> Bool
        var emit: @MainActor (OtpEvent) -> Void
        var timer: OtpTimer
        var notificationCenter: NotificationCenter = .default
        /// The subscriber id of the current subscription (the Subscribe response), `nil` when unknown. Only the demo
        /// fallback reads it, to tell a notification of this user from one of another.
        var subscriberId: @MainActor () -> String? = { nil }
        var onEnabledChanged: @MainActor (Bool) -> Void = { _ in }
    }

    /// An unfiltered list runs at most this often on app-active (a hint, a tap or `refresh` ignores it).
    static let foregroundListInterval: TimeInterval = 30
    /// Backoff of the answer retry: 2 s doubling, at most 30 s.
    static let retryBase: TimeInterval = 2
    static let retryMax: TimeInterval = 30
    /// Answered and expired entries are kept this long past `expiresAt`, so a later list does not show them again.
    static let terminalKeep: TimeInterval = 300

    /// App-owned UI (D17), held weakly and evaluated at delivery time.
    weak var delegate: SinchOtpDelegate?
    /// `false`: OTP pushes take the normal path and nothing is listed.
    var isEnabled = true {
        didSet {
            guard isEnabled != oldValue else { return }
            deps.onEnabledChanged(isEnabled)
            if isEnabled { appDidBecomeActive() } else { dropPresentation(animated: false) }
        }
    }
    /// Applied to future SDK presentations only.
    var appearance: OtpAppearance?

    let deps: Dependencies
    /// Bumped by `identityChanged()`; a step that started under an older one drops its result.
    var epoch: UInt64 = 0
    /// Insertion order = oldest first.
    var entries: [Entry] = []
    /// Answered and expired ids, pruned at `expiresAt + terminalKeep`.
    var terminal: [String: Terminal] = [:]
    var jobs: [Job] = []
    /// Numbers the lists in the order they start. A response adopts an id only if no newer response that covered
    /// the id found it absent.
    var listSeq = 0
    /// The newest completed unfiltered list: it covers every id.
    var newestFull: (seq: Int, ids: Set<String>)?
    /// Per id: the newest filtered response, if newer than the last unfiltered one.
    var filteredCoverage: [String: (seq: Int, present: Bool, at: Date)] = [:]
    var simulatedSeq = 0
    var lastListAt: Date?
    var hintWhileInactive = false
    /// Hints and taps that found no session: listed as soon as the session is set.
    var waitingHints: [OtpWaitingHint] = []
    /// Omitted by a list, settled, but whose close or expired callout has not been made yet. A logout during an
    /// earlier callout closes the handed-off ones among them.
    var unannounced: [(id: String, wasHandedOff: Bool, expired: Bool)] = []
    /// Filtered lists in flight, so the same hint arriving twice (`didReceive` and `willPresent`) lists once.
    var listsInFlight: Set<String> = []
    /// The ids of `listsInFlight` that a tap joined: their list ends as a tap.
    var tapsInFlight: Set<String> = []
    /// The demo fallback (`SinchOtp.demoFallback`, D34); `nil` = off, the default.
    var demoFallback: OtpDemoFallback?
    /// The epoch in which a list last succeeded. The server has the OTP API then, so a slower list that failed with
    /// `UNIMPLEMENTED` must not adopt a fallback the successful one may have omitted.
    var listSucceededEpoch: UInt64?
    /// The owner key of the last session, to tell another user's session from a token refresh.
    var lastOwner: String?
    /// The request the SDK screen has now (or is preparing).
    var presentingId: String?
    /// Bumped whenever the screen is taken away; a late action from an older screen is dropped.
    var presentGen = 0
    private nonisolated(unsafe) var observer: NSObjectProtocol?
    private let center: NotificationCenter

    init(_ dependencies: Dependencies) {
        deps = dependencies
        center = dependencies.notificationCenter
        // Posted on the main thread by UIKit; no queue, so a test's post runs the handler before it returns.
        observer = center.addObserver(forName: UIApplication.didBecomeActiveNotification, object: nil,
                                      queue: nil) { [weak self] _ in
            MainActor.assumeIsolated { self?.appDidBecomeActive() }
        }
    }

    deinit {
        if let observer { center.removeObserver(observer) }
    }

    // MARK: - Public API (through SinchOtp)

    /// Unfiltered list now, ignoring the throttle.
    func refresh() {
        guard isEnabled else { return }
        startList(messageId: nil, trigger: .refresh)
    }

    /// Answers a request: the local checks only; the server's outcome arrives as an event. `nil` = accepted for sending.
    func respond(requestId: String, result: String) -> OtpRespondError? {
        guard let entry = entry(requestId) else {
            switch terminal[requestId] {
            case .some(let known): return known.answered ? .alreadyAnswered : .expired
            case .none: return .unknownRequest
            }
        }
        return answer(entry, result: result)
    }

    func clearTemplateCache() {
        deps.templates.clear()
    }

    /// The logout or a change of user: everything of the old one is forgotten and its in-flight work is dropped.
    func identityChanged() {
        epoch += 1
        for job in jobs { job.timer?.cancel() }
        jobs = []
        let dropped = entries
        entries = []
        terminal = [:]
        newestFull = nil
        filteredCoverage = [:]
        dropPresentation(animated: false)
        var handedOff: [String] = []
        for entry in dropped {
            entry.timer?.cancel()
            entry.timer = nil
            guard entry.isOpen else { continue }
            if entry.state == .handedOff { handedOff.append(entry.request.messageId) }
            if !entry.simulated { deps.notifications.removeDelivered(messageId: entry.request.messageId) }
        }
        for item in unannounced where item.wasHandedOff && !handedOff.contains(item.id) { handedOff.append(item.id) }
        unannounced = []
        lastListAt = nil
        hintWhileInactive = false
        waitingHints = []
        listsInFlight = []
        tapsInFlight = []
        lastOwner = nil
        // Last: the host may call back into the SDK (a new `setIdentity`) and finds the reset complete.
        for id in handedOff { delegate?.otpRequestClosed(requestId: id) }
    }

    // MARK: - Helpers shared by the extensions

    func entry(_ id: String) -> Entry? {
        entries.first { $0.request.messageId == id }
    }

    func emit(_ event: OtpEvent) {
        deps.emit(event)
    }

    /// Forgets the delivered notification of a real request.
    func dismissNotification(_ entry: Entry) {
        guard !entry.simulated else { return }
        deps.notifications.removeDelivered(messageId: entry.request.messageId)
    }

    func cancelTimer(_ entry: Entry) {
        entry.timer?.cancel()
        entry.timer = nil
    }
}
