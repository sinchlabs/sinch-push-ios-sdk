import UIKit

/// A view whose content UIKit leaves out of screenshots, screen recordings, AirPlay and mirroring (CONTRACT D31).
/// iOS has no `FLAG_SECURE`; the standard equivalent is the private canvas view inside a secure text field, which
/// renders in a protected layer. This relies on UIKit internals, so the lookup can fail on a future iOS release:
/// `make()` then returns `nil` and the caller falls back to a plain view.
enum OtpSecureContainer {
    @MainActor
    static func make() -> UIView? {
        let field = UITextField()
        field.isSecureTextEntry = true
        // The canvas exists once the field has a text layout; a text forces it on every iOS version seen so far.
        field.text = " "
        field.layoutIfNeeded()
        guard let canvas = field.subviews.first(where: { NSStringFromClass(type(of: $0)).contains("CanvasView") })
        else { return nil }
        canvas.subviews.forEach { $0.removeFromSuperview() }
        canvas.removeFromSuperview()
        canvas.isUserInteractionEnabled = true
        canvas.translatesAutoresizingMaskIntoConstraints = false
        return canvas
    }
}
