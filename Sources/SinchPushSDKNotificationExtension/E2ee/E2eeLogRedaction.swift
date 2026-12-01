import Foundation

/// The payload keys that never reach a log (CONTRACT E2, R3-10): the envelope text, the fetch token (a bearer
/// credential for one stored ciphertext) and the key id. The visible `sinch.push.sid` and the message id may be logged.
package enum E2eeLogRedaction {
    package static let enc = "sinch.push.enc"
    package static let fetch = "sinch.push.fetch"
    package static let kid = "sinch.push.kid"

    package static let redactedKeys: Set<String> = [enc, fetch, kid]

    /// `payload` without the three keys, for a debug log.
    package static func redacted(_ payload: [AnyHashable: Any]) -> [AnyHashable: Any] {
        var shown = payload
        for key in redactedKeys { shown.removeValue(forKey: key) }
        return shown
    }

    /// The same for the string metadata of a relay frame or the normalised map.
    package static func redacted(_ payload: [String: String]) -> [String: String] {
        payload.filter { !redactedKeys.contains($0.key) }
    }
}
