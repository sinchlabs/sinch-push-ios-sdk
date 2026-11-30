import Foundation

/// How the user answers an OTP request (CONTRACT D2, D23).
public enum OtpMode: String, Sendable, Codable {
    /// The screen shows the code; the primary button answers `CONFIRMED`; the code text is never sent back (D11).
    case code
    /// The screen asks to approve or cancel; no code.
    case approve
}

/// One OTP request as the SDK and a custom handler see it.
public struct OtpRequest: Sendable, Equatable, Codable {
    /// Equal to `messageId` (D2): the message id is the correlation key.
    public var requestId: String { messageId }
    public let messageId: String
    public let mode: OtpMode
    /// 4-10 ASCII digits in `code` mode, `nil` in `approve` mode.
    public let code: String?
    /// Template ID reported by a legacy lab server.
    public let templateId: String?
    public let expiresAt: Date
    /// Template version reported by a legacy lab server.
    public let templateVersion: UInt32?
    /// The server's optional template fingerprint. It does not affect SDK appearance.
    public let templateHash: String?

    public init(messageId: String, mode: OtpMode, code: String?, templateId: String?, expiresAt: Date,
                templateVersion: UInt32? = nil, templateHash: String? = nil) {
        self.messageId = messageId
        self.mode = mode
        self.code = code
        self.templateId = templateId
        self.expiresAt = expiresAt
        self.templateVersion = templateVersion
        self.templateHash = templateHash
    }
}

/// Why `respond(requestId:result:)` refused an answer (D23).
public enum OtpRespondError: Error, Sendable, Equatable {
    case unknownRequest, alreadyAnswered, invalidResult, expired
}

/// The fixed result strings (D11).
public enum OtpResult {
    public static let approved = "APPROVED"
    /// Code mode: the user confirmed. The code text itself is never sent.
    public static let confirmed = "CONFIRMED"
    public static let cancelled = "CANCELLED"
}

/// What made the SDK ask the server for pending requests.
public enum OtpTrigger: String, Sendable, Equatable {
    /// The hint push (APNs).
    case push
    /// The hint frame of the relay socket.
    case relay
    /// The user tapped the OTP notification.
    case tap
    /// The app became active.
    case foreground
    /// A session was set (login, cold-launch restore).
    case session
    /// `SinchOtp.refresh()`.
    case refresh
    /// A local preview (`simulate`).
    case local
}

/// What the server (or the local state) said about an answer.
public enum OtpAnswerOutcome: Sendable, Equatable {
    case accepted, alreadyAnswered, expired
    /// The server refused the answer for good (`INVALID_ARGUMENT`, `NOT_FOUND`).
    case rejected(String)
    /// The answer could not be delivered (retries ran out at the expiry, or an unexpected server code).
    case failed(String)
    /// A local preview: nothing was sent.
    case localOnly
}

/// Where the template of a request came from (D7).
public enum OtpTemplateSource: Sendable, Equatable {
    case network, cache, defaultTemplate
    /// The fetch failed; the cached entry of that id was used. The associated value is the failure reason.
    case staleAfterFailure(String)
    /// The fetch failed and there was no cached entry; the built-in default was used.
    case defaultAfterFailure(String)
}

/// What the SDK tells the host about OTP traffic (the demo log, tests). Never carries a code.
public enum OtpEvent: Sendable {
    /// A request was adopted from the server's list. The request has `code: nil`.
    case received(OtpRequest, trigger: OtpTrigger)
    /// Emitted by explicit lab fetches. SDK presentation emits `shown`.
    case templateResolved(templateId: String?, version: UInt32?, source: OtpTemplateSource)
    case shown(requestId: String)
    /// Handed to the `SinchOtpDelegate`.
    case delegated(requestId: String)
    /// Local only, nothing is sent (D12).
    case expired(requestId: String)
    /// The server no longer lists the request: its screen closed.
    case withdrawn(requestId: String)
    case answered(requestId: String, result: String, outcome: OtpAnswerOutcome)
    /// A list call failed. The next hint or foreground lists again.
    case listFailed(reason: String)
}

/// A host that owns the OTP UI (D17): no template fetch, no SDK screen. The host answers with
/// `SinchOtp.respond(requestId:result:)`.
@MainActor
public protocol SinchOtpDelegate: AnyObject {
    func otpRequestReceived(_ request: OtpRequest)
    /// The request expired (its time ran out on the device; nothing was sent). Close your UI. Optional, default does
    /// nothing.
    func otpRequestExpired(requestId: String)
    /// The request was withdrawn (the server no longer lists it: answered elsewhere or expired there) or the user
    /// changed. Close your UI. Optional, default does nothing.
    func otpRequestClosed(requestId: String)
}

extension SinchOtpDelegate {
    public func otpRequestExpired(requestId: String) {}
    public func otpRequestClosed(requestId: String) {}
}
