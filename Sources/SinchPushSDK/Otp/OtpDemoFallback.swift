import Foundation
import UIKit

/// Demo apps only (D34), never a customer app: `@_spi(OtpPreview) import SinchPushSDK`, then
/// `SinchOtp.shared.demoFallback = OtpDemoFallback(template: ...)`. Off by default; `nil` is today's behaviour exactly.
///
/// For a server that has no OTP API yet (`ListPendingOtpRequests` returns `UNIMPLEMENTED`), so a real
/// OTP push still shows something in a demo build:
/// - a filtered list of a hint's message id that fails with `UNIMPLEMENTED` (only that code) adopts a real request for
///   it: the mode comes from the payload's `sinch.push.otp.mode` ("approve", else code), a code-mode request gets a
///   random 6-digit code made on the device (the payload's `sinch.push.otp.code` is never read), valid for 120 s.
///   `listFailed` is still emitted first, so the log shows it was a fallback;
/// - the supplied template and logo are captured when that synthetic request is adopted;
/// - the answer goes through `RespondOtp` as usual (today `rpc_unimplemented`, as an `answered` event).
///
/// Once the server implements the calls, the list succeeds and none of this runs. The random code is shown only because
/// the server has no OTP API yet.
@_spi(OtpPreview)
public struct OtpDemoFallback: Sendable {
    /// The host template and the optional host logo for the fallback; called on the main actor at adoption.
    public let template: @MainActor @Sendable () -> (OtpTemplate, UIImage?)

    public init(template: @escaping @MainActor @Sendable () -> (OtpTemplate, UIImage?)) {
        self.template = template
    }
}

/// What a hint carries for the demo fallback, passed with the hint itself and kept only by a filtered list that runs
/// or waits for a session (never stored for an inactive hint).
struct OtpDemoHint: Equatable {
    /// The payload's `sinch.push.otp.mode`.
    var mode: OtpMode?
    /// The payload's `sinch.push.subscriber_id`: the fallback runs only when it is the current subscription's.
    var subscriberId: String?
}

extension OtpCoordinator {
    /// How long a fallback request lives.
    static let demoFallbackLifetime: TimeInterval = 120

    /// The hint was addressed to the subscriber this device is subscribed as now. A notification of another user (a
    /// logout and login in between), or a device that does not know its subscriber id, gets no fallback.
    func isForCurrentSubscriber(_ demo: OtpDemoHint?) -> Bool {
        guard let hinted = demo?.subscriberId, !hinted.isEmpty, let current = deps.subscriberId() else { return false }
        return hinted == current
    }

    /// A real (not simulated) request for a message id the server cannot list. A known or answered id is not adopted
    /// again (`adopt` refuses it); the caller checks the epoch afterwards.
    func adoptDemoFallback(messageId: String, mode: OtpMode?, trigger: OtpTrigger) {
        guard let demoFallback, entry(messageId) == nil, terminal[messageId] == nil else { return }
        let epoch = self.epoch
        let (hosted, logo) = demoFallback.template()
        guard epoch == self.epoch, isEnabled else { return }
        var template = hosted.sanitized()
        template.imageUrl = ""
        let mode = mode ?? .code
        var generator = SystemRandomNumberGenerator()
        let code = mode == .code ? String(Int.random(in: 100_000...999_999, using: &generator)) : nil
        let request = OtpRequest(messageId: messageId, mode: mode, code: code, templateId: nil,
                                 expiresAt: deps.now().addingTimeInterval(Self.demoFallbackLifetime))
        guard adopt(request, simulated: false, previewTemplate: template, previewLogo: logo,
                    isFallback: true, trigger: trigger) != nil, epoch == self.epoch else { return }
        dispatch()
    }
}
