import Foundation

/// The OTP hint push (CONTRACT section 0, P1): `owner == "sinch"`, `sinch.push.kind == "otp"`, `sinch.push.message_id`
/// and a non-empty `sinch.push.subscriber_id`. A payload without the owner or the subscriber id is not an OTP hint and
/// takes the normal path. Nothing else in the payload is read; the request itself comes from the server.
enum OtpPushHint {
    static let kindKey = "sinch.push.kind"
    static let kindValue = "otp"
    static let messageIDKey = "sinch.push.message_id"
    static let subscriberIDKey = "sinch.push.subscriber_id"
    static let ownerKey = "owner"
    static let ownerValue = "sinch"
    /// Read only for `OtpDemoFallback`, never otherwise (and never the code next to it).
    static let modeKey = "sinch.push.otp.mode"

    /// The payload key a demo sender may put a code in. Never read; only stripped from the logs.
    static let codeKey = "sinch.push.otp.code"

    /// The payload for the debug log: `nil` for an OTP hint (not logged), else the payload without any code key, so an
    /// OTP-marked payload that is not a complete hint (no subscriber id) never logs its code either.
    static func loggable(_ payload: [AnyHashable: Any]) -> [AnyHashable: Any]? {
        guard !isOtp(payload) else { return nil }
        var shown = payload
        shown.removeValue(forKey: codeKey)
        return shown
    }

    /// The mode a demo sender put in the payload: "approve" is `.approve`, any other present value `.code`, absent
    /// `nil`. Only `OtpDemoFallback` uses it; the real request comes from the server.
    static func demoMode(_ userInfo: [AnyHashable: Any]) -> OtpMode? {
        demoMode(userInfo[modeKey] as? String)
    }

    /// The same for the string metadata of a relay frame.
    static func demoMode(metadata: [String: String]) -> OtpMode? {
        demoMode(metadata[modeKey])
    }

    /// What `OtpDemoFallback` needs of a hint, read only when the fallback is on: the mode and the subscriber the
    /// push was addressed to.
    static func demoHint(_ userInfo: [AnyHashable: Any]) -> OtpDemoHint {
        OtpDemoHint(mode: demoMode(userInfo), subscriberId: userInfo[subscriberIDKey] as? String)
    }

    /// The same for the string metadata of a relay frame.
    static func demoHint(metadata: [String: String]) -> OtpDemoHint {
        OtpDemoHint(mode: demoMode(metadata: metadata), subscriberId: metadata[subscriberIDKey])
    }

    private static func demoMode(_ value: String?) -> OtpMode? {
        guard let value else { return nil }
        return value == OtpMode.approve.rawValue ? .approve : .code
    }

    /// Whether `userInfo` is a complete OTP hint: kind, owner and a non-empty subscriber id (the message id is checked
    /// by `messageId`). The payload log filter uses the looser check to avoid logging incomplete hints.
    static func isOtp(_ userInfo: [AnyHashable: Any]) -> Bool {
        isOtp(kind: userInfo[kindKey] as? String, owner: userInfo[ownerKey] as? String,
              subscriberId: userInfo[subscriberIDKey] as? String)
    }

    /// The same rule for the string metadata of a relay frame.
    static func isOtp(metadata: [String: String]) -> Bool {
        isOtp(kind: metadata[kindKey], owner: metadata[ownerKey], subscriberId: metadata[subscriberIDKey])
    }

    private static func isOtp(kind: String?, owner: String?, subscriberId: String?) -> Bool {
        kind == kindValue && owner == ownerValue && !(subscriberId ?? "").isEmpty
    }

    static func messageId(metadata: [String: String]) -> String? {
        guard isOtp(metadata: metadata), let id = metadata[messageIDKey], !id.isEmpty else { return nil }
        return id
    }

    /// The message id of an OTP push; `nil` for any other push, or an OTP push without one.
    static func messageId(_ userInfo: [AnyHashable: Any]) -> String? {
        guard isOtp(userInfo), let id = userInfo[messageIDKey] as? String, !id.isEmpty else { return nil }
        return id
    }
}
