import Foundation

/// What the user did on the OTP screen.
enum OtpUserAction: Sendable {
    case primary, cancel
}

/// The one place that decides which string a user action becomes (CONTRACT D11) and which strings may be sent (D10).
/// Never logs a result (D16).
enum OtpResultPolicy {
    static let maxBytes = 1024

    /// Cancel is `CANCELLED`. Primary is `APPROVED` in approve mode and `CONFIRMED` in code mode (D11). The code
    /// text never travels back, so a code-mode request without a code still answers `CONFIRMED`.
    static func value(for action: OtpUserAction, request: OtpRequest) -> String {
        switch action {
        case .cancel: return OtpResult.cancelled
        case .primary: return request.mode == .approve ? OtpResult.approved : OtpResult.confirmed
        }
    }

    /// 1...1024 UTF-8 bytes and no NUL (D10). Callers refuse an invalid result; it is never truncated.
    static func isValid(_ result: String) -> Bool {
        let bytes = result.utf8
        return !bytes.isEmpty && bytes.count <= maxBytes && !bytes.contains(0)
    }

    /// The values a request may be answered with (X1): `CANCELLED` always; the primary value (`APPROVED` in approve
    /// mode, `CONFIRMED` in code mode) and nothing else; the code text is invalid. `EXPIRED` is never sent by the app (D12).
    static func isAllowed(_ result: String, for request: OtpRequest) -> Bool {
        guard isValid(result) else { return false }
        return result == OtpResult.cancelled || result == value(for: .primary, request: request)
    }

    static func validate(_ result: String) -> Bool { isValid(result) }
}
