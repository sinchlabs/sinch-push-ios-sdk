import Foundation
import UIKit

/// What the SDK screen shows: the request (mode, code, expiry) and the resolved, sanitised template.
/// The UI derives colours and button looks itself from the template (CONTRACT D5, D7).
struct OtpScreenContent: Equatable {
    let request: OtpRequest
    let template: OtpTemplate
    /// The bundled image of an offline preview or synthetic lab request.
    var hostLogo: UIImage?
    /// The app-supplied logo is independent of the template's illustration.
    var logoURL: URL?
}

/// The clock the countdown reads. Injected so tests can pin the time.
typealias OtpNow = @MainActor () -> Date

/// Shows the SDK-owned full-screen OTP screen (part 3 §3.1, D18). The coordinator owns the flow: it presents one
/// request at a time and dismisses on an answer or on expiry.
@MainActor
protocol OtpPresenting: AnyObject {
    /// `true` from `present` until `dismiss`, including while waiting for a foreground-active scene.
    var isPresenting: Bool { get }
    /// Shows the full-screen SDK screen. `onAction` is called once with .primary or .cancel.
    func present(_ content: OtpScreenContent, onAction: @escaping @MainActor (OtpUserAction) -> Void)
    func dismiss(animated: Bool)
}
