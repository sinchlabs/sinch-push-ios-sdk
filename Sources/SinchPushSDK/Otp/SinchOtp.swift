import Foundation
import UIKit

/// Feeds every `SinchOtp.events` stream from one source. Thread-safe: the coordinator emits on the main actor, but a
/// stream can be created or ended anywhere.
final class OtpEventBroadcaster: @unchecked Sendable {
    /// A stream that falls behind keeps the newest events.
    static let bufferSize = 100

    private let lock = NSLock()
    private var continuations: [UUID: AsyncStream<OtpEvent>.Continuation] = [:]

    /// A new stream; each call gets its own, and all see every later event.
    func stream() -> AsyncStream<OtpEvent> {
        let id = UUID()
        return AsyncStream(bufferingPolicy: .bufferingNewest(Self.bufferSize)) { continuation in
            lock.withLock { continuations[id] = continuation }
            continuation.onTermination = { [weak self] _ in
                self?.lock.withLock { _ = self?.continuations.removeValue(forKey: id) }
            }
        }
    }

    func emit(_ event: OtpEvent) {
        let targets = lock.withLock { Array(continuations.values) }
        for continuation in targets { continuation.yield(event) }
    }

    var streamCount: Int { lock.withLock { continuations.count } }
}

/// OTP verification for the host app, available at `SinchPushSDK.shared.push.otp`.
///
/// APNs and relay hints prompt the SDK to ask the server for pending requests. The SDK can show its own screen
/// or hand the request to the host's delegate. The host answers through `respond(requestId:result:)`, and the
/// server's outcome arrives as `OtpEvent.answered`. Set the delegate during launch to own the UI.
@MainActor
public final class SinchOtp {
    public static var shared: SinchOtp { SinchPushSDK.shared.otp }

    private let broadcaster: OtpEventBroadcaster
    private let coordinator: () -> OtpCoordinator

    init(broadcaster: OtpEventBroadcaster, coordinator: @escaping @MainActor () -> OtpCoordinator) {
        self.broadcaster = broadcaster
        self.coordinator = coordinator
    }

    /// Assign a delegate to own the UI. The SDK holds it weakly.
    public weak var delegate: SinchOtpDelegate? {
        get { coordinator().delegate }
        set { coordinator().delegate = newValue }
    }

    /// Enabled by default. Disabling OTP routes notifications through the normal push handlers.
    public var isEnabled: Bool {
        get { coordinator().isEnabled }
        set { coordinator().isEnabled = newValue }
    }

    /// Sets the startup appearance for future SDK-owned presentations. Pass `nil` for built-in defaults.
    public func setOtpAppearance(_ appearance: OtpAppearance?) {
        coordinator().appearance = appearance
    }

    /// What the SDK did with OTP traffic. Every call returns a new stream; all of them see every later event. A slow
    /// reader keeps the newest 100.
    public var events: AsyncStream<OtpEvent> { broadcaster.stream() }

    /// Answers a request. `nil` means accepted for sending: only the local checks run here, the server's outcome
    /// arrives as an `OtpEvent.answered`. A result of 0 or more than 1024 bytes is refused, never truncated.
    public func respond(requestId: String, result: String) -> OtpRespondError? {
        coordinator().respond(requestId: requestId, result: result)
    }

    /// Asks the server for the pending requests now, ignoring the 30 s foreground throttle.
    public func refresh() {
        coordinator().refresh()
    }

    /// Whether a payload is a complete OTP hint. Hosts should forward these hints to the SDK's notification hooks.
    nonisolated public static func isOtpNotification(_ userInfo: [AnyHashable: Any]) -> Bool {
        OtpPushHint.messageId(userInfo) != nil
    }

    /// Forgets the cached templates.
    public func clearTemplateCache() {
        coordinator().clearTemplateCache()
    }
}

// Demo apps only, not a public contract (D32): `@_spi(OtpPreview) import SinchPushSDK`. Compiled in Release, unlike
// the lab below: it injects a request the host built itself and reads no code from the server or the pending list.
extension SinchOtp {
    /// A local preview: shown like a real request (the SDK screen, or the delegate), never listed, never sent. The
    /// answer event has the outcome `localOnly`; no job is created. Does nothing while `isEnabled` is `false`.
    ///
    /// The preview shows the local appearance or the supplied legacy template. It loads no remote images.
    /// Supply a bundled `logo` for the aspect-fit slot at the top.
    ///
    /// The id must be host-generated (a UUID), never a real `message_id`: a known id is refused, and a reused one
    /// would shadow the real request.
    @_spi(OtpPreview)
    public func preview(_ request: OtpRequest, template: OtpTemplate? = nil, logo: UIImage? = nil) {
        coordinator().preview(request, template: template, logo: logo)
    }

    /// Demo apps only (D34), off by default: for a server that has no OTP API yet, a real OTP push still shows the
    /// host's template and a device-made random code instead of nothing. See `OtpDemoFallback`. `nil` = today's
    /// behaviour exactly. Never set it in a customer app.
    @_spi(OtpPreview)
    public var demoFallback: OtpDemoFallback? {
        get { coordinator().demoFallback }
        set { coordinator().demoFallback = newValue }
    }
}

// Dev lab only, not a public contract: `@_spi(OtpLab) import SinchPushSDK`. Debug builds only: a shipping SDK has no
// way to read a code from outside.
#if DEBUG
extension SinchOtp {
    /// A local preview: shown or handed to the delegate like a real request, never listed away, never sent. Its
    /// answer event has the outcome `localOnly`.
    @_spi(OtpLab)
    public func simulate(_ request: OtpRequest) {
        coordinator().simulate(request)
    }

    /// Resolves an explicit legacy template (cache, network, stale, default) and emits `templateResolved`.
    @_spi(OtpLab)
    public func fetchTemplate(templateId: String?, version: UInt32?) async -> (OtpTemplate, OtpTemplateSource) {
        await coordinator().fetchTemplate(templateId: templateId, version: version)
    }

    /// The open requests in memory, with their codes.
    @_spi(OtpLab)
    public var pendingRequests: [OtpRequest] { coordinator().pendingRequests }
}
#endif
