import XCTest

@testable import SinchPushSDK

@MainActor
final class FakeOtpPresenter: OtpPresenting {
    private(set) var isPresenting = false
    private(set) var presented: [OtpScreenContent] = []
    private(set) var dismissCount = 0
    private var onAction: (@MainActor (OtpUserAction) -> Void)?

    func present(_ content: OtpScreenContent, onAction: @escaping @MainActor (OtpUserAction) -> Void) {
        guard !isPresenting else { return }
        isPresenting = true
        presented.append(content)
        self.onAction = onAction
    }

    func dismiss(animated: Bool) {
        guard isPresenting else { return }
        isPresenting = false
        dismissCount += 1
        onAction = nil
    }

    /// The user taps a button on the screen.
    func tap(_ action: OtpUserAction) {
        onAction?(action)
    }

    var shownId: String? { isPresenting ? presented.last?.request.messageId : nil }
}

/// The server: records the calls, answers what the test scripted, and can hold a call until the test releases it.
final class FakeOtpServer: OtpServerAPI, @unchecked Sendable {
    private let lock = NSLock()
    private var lists: [String?] = []
    private var responds: [(id: String, result: String)] = []
    private var listWaiters: [(call: Int, continuation: CheckedContinuation<Void, Never>)] = []
    private var listQueue: [Result<[OtpRequest], Error>] = []
    private var respondWaiters: [CheckedContinuation<Void, Never>] = []
    private var respondScript: [Result<OtpServerOutcome, Error>] = []
    private var storedListResult: Result<[OtpRequest], Error> = .success([])
    private var holdsLists = false
    private var holdsResponds = false

    var listCalls: [String?] { lock.withLock { lists } }
    var respondCalls: [(id: String, result: String)] { lock.withLock { responds } }

    func setList(_ result: Result<[OtpRequest], Error>) { lock.withLock { storedListResult = result } }
    func setList(_ requests: [OtpRequest]) { setList(.success(requests)) }

    /// Each respond takes the next outcome; the last one repeats. Default: accepted.
    func script(_ outcomes: Result<OtpServerOutcome, Error>...) { lock.withLock { respondScript = outcomes } }

    func holdLists(_ hold: Bool) { lock.withLock { holdsLists = hold } }
    func holdResponds(_ hold: Bool) { lock.withLock { holdsResponds = hold } }

    /// The next list calls take these results in order (each call decides its result when it starts).
    func queueLists(_ results: [OtpRequest]...) { lock.withLock { listQueue = results.map { .success($0) } } }

    /// The next list call takes this result, failure included (decided when the call starts).
    func queueList(_ result: Result<[OtpRequest], Error>) { lock.withLock { listQueue.append(result) } }

    func releaseLists() {
        let waiting = lock.withLock { () -> [CheckedContinuation<Void, Never>] in
            defer { listWaiters = [] }
            return listWaiters.map(\.continuation)
        }
        waiting.forEach { $0.resume() }
    }

    /// Releases one held list call (0-based, in the order the calls started).
    func releaseList(call index: Int) {
        let waiting = lock.withLock { () -> CheckedContinuation<Void, Never>? in
            guard let position = listWaiters.firstIndex(where: { $0.call == index }) else { return nil }
            return listWaiters.remove(at: position).continuation
        }
        waiting?.resume()
    }

    func releaseResponds() {
        let waiting = lock.withLock { () -> [CheckedContinuation<Void, Never>] in
            defer { respondWaiters = [] }
            return respondWaiters
        }
        waiting.forEach { $0.resume() }
    }

    func listPending(messageId: String?, owner: String,
                     isCurrent: @escaping @Sendable () async -> Bool) async throws -> [OtpRequest] {
        var queued: Result<[OtpRequest], Error>?
        await withCheckedContinuation { continuation in
            let held = lock.withLock {
                let call = lists.count
                lists.append(messageId)
                queued = listQueue.isEmpty ? nil : listQueue.removeFirst()
                // A recorded call is ready to release as soon as a test sees it.
                if holdsLists { listWaiters.append((call, continuation)) }
                return holdsLists
            }
            if !held { continuation.resume() }
        }
        return try (queued ?? lock.withLock { storedListResult }).get()
    }

    func respond(messageId: String, result: String, owner: String, expiresAt: Date,
                 isCurrent: @escaping @Sendable () async -> Bool) async throws -> OtpServerOutcome {
        lock.withLock { responds.append((messageId, result)) }
        if lock.withLock({ holdsResponds }) {
            await withCheckedContinuation { continuation in lock.withLock { respondWaiters.append(continuation) } }
        }
        let next = lock.withLock { () -> Result<OtpServerOutcome, Error> in
            guard let first = respondScript.first else { return .success(.accepted) }
            if respondScript.count > 1 { respondScript.removeFirst() }
            return first
        }
        return try next.get()
    }
}

final class FakeOtpTemplates: OtpTemplateResolving, @unchecked Sendable {
    private let lock = NSLock()
    private var calls: [(String?, UInt32?)] = []
    private(set) var clearCount = 0
    var result: (OtpTemplate, OtpTemplateSource) = (OtpTemplate.builtInDefault, .network)
    /// `true`: `resolve` waits until ``release()``.
    var holds = false
    private var waiting: [CheckedContinuation<Void, Never>] = []
    var resolveCount: Int { lock.withLock { calls.count } }
    var lastVersion: UInt32?? { lock.withLock { calls.last?.1 } }

    func release() {
        let continuations = lock.withLock { () -> [CheckedContinuation<Void, Never>] in
            defer { waiting = [] }
            return waiting
        }
        continuations.forEach { $0.resume() }
    }

    func resolve(templateId: String?, pushedVersion: UInt32?) async -> (OtpTemplate, OtpTemplateSource) {
        lock.withLock { calls.append((templateId, pushedVersion)) }
        if holds { await withCheckedContinuation { continuation in lock.withLock { waiting.append(continuation) } } }
        return result
    }

    func clear() { lock.withLock { clearCount += 1 } }
}

@MainActor
final class FakeOtpRemover: OtpDeliveredNotificationRemoving {
    private(set) var removed: [String] = []
    func removeDelivered(messageId: String) { removed.append(messageId) }
}

@MainActor
final class FakeOtpTimer: OtpTimer {
    final class Token: OtpTimerToken {
        let seconds: TimeInterval
        let fire: @MainActor () -> Void
        private(set) var cancelled = false
        private(set) var fired = false
        init(seconds: TimeInterval, fire: @escaping @MainActor () -> Void) {
            self.seconds = seconds
            self.fire = fire
        }
        func cancel() { cancelled = true }
        func run() {
            fired = true
            fire()
        }
    }

    private(set) var tokens: [Token] = []

    func schedule(after seconds: TimeInterval, _ fire: @escaping @MainActor () -> Void) -> OtpTimerToken {
        let token = Token(seconds: seconds, fire: fire)
        tokens.append(token)
        return token
    }

    var live: [Token] { tokens.filter { !$0.cancelled && !$0.fired } }

    /// Fires the newest timer that was not cancelled.
    func fireLatest() {
        live.last?.run()
    }

    /// Fires the oldest timer that was not cancelled (the expiry of the first adopted request).
    func fireOldest() {
        live.first?.run()
    }
}

@MainActor
final class FakeOtpDelegate: SinchOtpDelegate {
    private(set) var received: [OtpRequest] = []
    private(set) var closed: [String] = []
    func otpRequestReceived(_ request: OtpRequest) { received.append(request) }
    private(set) var expired: [String] = []
    func otpRequestClosed(requestId: String) { closed.append(requestId) }
    func otpRequestExpired(requestId: String) { expired.append(requestId) }
}

/// The coordinator over fakes, with a notification center of its own.
@MainActor
final class OtpRig {
    static let t0 = Date(timeIntervalSince1970: 1_763_460_000)

    let center = NotificationCenter()
    let presenter = FakeOtpPresenter()
    let server = FakeOtpServer()
    let templates = FakeOtpTemplates()
    let remover = FakeOtpRemover()
    let timer = FakeOtpTimer()
    var now = OtpRig.t0
    var isActive = true
    /// The subscriber id of the rig's current subscription.
    var subscriberId: String? = "sub-1"
    /// `false`: there is no session, `server` is unavailable.
    var hasSession = true
    /// How often the coordinator asked for the session (a restore would follow): a preview must not.
    private(set) var sessionLookups = 0
    /// `true`: a session lookup waits until ``releaseSessionLookups()``, as a restore that waits for a connection does.
    var gatesSessionLookups = false
    private var gatedLookups: [CheckedContinuation<Void, Never>] = []

    func releaseSessionLookups() {
        let waiting = gatedLookups
        gatedLookups = []
        waiting.forEach { $0.resume() }
    }
    private(set) var events: [OtpEvent] = []
    var onEvent: ((OtpEvent) -> Void)?
    private(set) var coordinator: OtpCoordinator!

    /// `routed` builds the presenter the coordinator uses around the rig's fake (its window): the default is the fake.
    init(routed: (FakeOtpPresenter) -> OtpPresenting = { $0 }) {
        coordinator = OtpCoordinator(OtpCoordinator.Dependencies(
            server: { [unowned self] in
                sessionLookups += 1
                if gatesSessionLookups {
                    await withCheckedContinuation { gatedLookups.append($0) }
                }
                return hasSession ? server : nil
            },
            templates: templates,
            presenter: routed(presenter),
            notifications: remover,
            now: { [unowned self] in now },
            isAppActive: { [unowned self] in isActive },
            emit: { [unowned self] event in
                events.append(event)
                onEvent?(event)
            },
            timer: timer,
            notificationCenter: center,
            subscriberId: { [unowned self] in subscriberId }))
        coordinator.lastOwner = OtpRig.owner
    }

    /// The owner of the session the rig starts with.
    static let owner = "app|project|user-a"

    func request(_ id: String = "m-1", mode: OtpMode = .code, code: String? = "123456", expiresIn: TimeInterval = 300,
                 templateId: String? = nil, version: UInt32? = nil) -> OtpRequest {
        OtpRequest(messageId: id, mode: mode, code: mode == .code ? code : nil, templateId: templateId,
                   expiresAt: now.addingTimeInterval(expiresIn), templateVersion: version)
    }

    /// The app becomes active.
    func foreground() {
        isActive = true
        center.post(name: UIApplication.didBecomeActiveNotification, object: nil)
    }

    func waitForScreen(count: Int = 1, file: StaticString = #filePath, line: UInt = #line) async {
        await waitUntil(file: file, line: line) { presenter.presented.count >= count }
    }

    func waitForLists(_ count: Int, file: StaticString = #filePath, line: UInt = #line) async {
        await waitUntil(file: file, line: line) { server.listCalls.count >= count }
    }

    func waitForResponds(_ count: Int, file: StaticString = #filePath, line: UInt = #line) async {
        await waitUntil(file: file, line: line) { server.respondCalls.count >= count }
    }

    /// Lets the tasks the coordinator started run to their end. A negative assertion is made after this barrier.
    func settle() async {
        for _ in 0..<10 { await Task.yield() }
        try? await Task<Never, Never>.sleep(for: .milliseconds(30))
    }

    /// The names of the events, without payloads (never the code).
    var eventNames: [String] { events.map(Self.name) }

    static func name(_ event: OtpEvent) -> String {
        switch event {
        case .received(_, let trigger): "received(\(trigger.rawValue))"
        case .templateResolved: "templateResolved"
        case .shown: "shown"
        case .delegated: "delegated"
        case .expired: "expired"
        case .withdrawn: "withdrawn"
        case .answered(_, _, let outcome): "answered(\(outcome))"
        case .listFailed: "listFailed"
        }
    }
}
