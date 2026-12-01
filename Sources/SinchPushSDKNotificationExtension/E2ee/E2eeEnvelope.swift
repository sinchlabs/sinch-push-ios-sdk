import Foundation

/// Why a sealed push could not be opened (CONTRACT E17). The raw values are the lowercase codes that go to logs and,
/// later, into `FAILED` reports (`e2ee:<code>`); the declaration order is the order the opener checks them in
/// (`fetchFailed` is not an opener code: it is the fetch of a hint that failed).
package enum E2eeFailureCode: String, Error, Sendable, CaseIterable {
    /// Step 1 (text) and step 4 (length / `sid`).
    case badEnvelope = "bad_envelope"
    /// Step 2 (`ver`) and step 3 (`suite`).
    case unsupportedVersion = "unsupported_version"
    /// Step 5: the opener holds no key at all.
    case noKey = "no_key"
    /// Step 5: the header's kid is none of the keys the opener holds.
    case unknownKid = "unknown_kid"
    /// Step 6: `hpke.Open` failed (wrong key, app or installation, tampered header, low-order `enc`).
    case decryptFailed = "decrypt_failed"
    /// Step 7: the AEAD opened but the bytes are not a `SealedContent`.
    case malformedContent = "malformed_content"
    /// Step 8: sealed more than `E2eeEnvelope.maxEnvelopeAgeSeconds` ago.
    case stale
    /// A hint's fetch failed.
    case fetchFailed = "fetch_failed"
}

/// base64url, RFC 4648 section 5, no padding (CONTRACT E5).
package enum E2eeBase64URL {
    private static let alphabet = Array("ABCDEFGHIJKLMNOPQRSTUVWXYZabcdefghijklmnopqrstuvwxyz0123456789-_".utf8)

    package static func encode(_ data: Data) -> String {
        var out = [UInt8]()
        out.reserveCapacity((data.count * 4 + 2) / 3)
        var index = data.startIndex
        while index < data.endIndex {
            let remaining = data.endIndex - index
            let b0 = UInt32(data[index])
            let b1 = remaining > 1 ? UInt32(data[index + 1]) : 0
            let b2 = remaining > 2 ? UInt32(data[index + 2]) : 0
            let chunk = (b0 << 16) | (b1 << 8) | b2
            out.append(alphabet[Int((chunk >> 18) & 0x3F)])
            out.append(alphabet[Int((chunk >> 12) & 0x3F)])
            if remaining > 1 { out.append(alphabet[Int((chunk >> 6) & 0x3F)]) }
            if remaining > 2 { out.append(alphabet[Int(chunk & 0x3F)]) }
            index += 3
        }
        return String(decoding: out, as: UTF8.self)
    }

    /// Decodes strictly: the url alphabet only (no `=`, no whitespace, no `+` or `/`) and a length that is not 1 mod 4.
    /// Trailing bits are not checked (the AEAD covers the bytes, M5). `nil` when the text is not base64url.
    package static func decode(_ text: String) -> Data? {
        let characters = Array(text.utf8)
        guard characters.count % 4 != 1 else { return nil }
        var out = Data()
        out.reserveCapacity(characters.count * 3 / 4)
        var accumulator: UInt32 = 0
        var bits = 0
        for character in characters {
            guard let value = sextet(character) else { return nil }
            accumulator = (accumulator << 6) | value
            bits += 6
            if bits >= 8 {
                bits -= 8
                out.append(UInt8((accumulator >> UInt32(bits)) & 0xFF))
                accumulator &= (1 << UInt32(bits)) - 1
            }
        }
        return out
    }

    private static func sextet(_ character: UInt8) -> UInt32? {
        switch character {
        case UInt8(ascii: "A")...UInt8(ascii: "Z"): UInt32(character - UInt8(ascii: "A"))
        case UInt8(ascii: "a")...UInt8(ascii: "z"): UInt32(character - UInt8(ascii: "a")) + 26
        case UInt8(ascii: "0")...UInt8(ascii: "9"): UInt32(character - UInt8(ascii: "0")) + 52
        case UInt8(ascii: "-"): 62
        case UInt8(ascii: "_"): 63
        default: nil
        }
    }
}

/// A parsed envelope (CONTRACT E5). Parsing checks steps 1 to 4 of E17; the kid lookup, the AEAD and the rest belong to
/// the opener.
package struct E2eeEnvelope: Equatable, Sendable {
    package static let version: UInt8 = 0x01
    package static let suite: UInt8 = 0x01
    package static let kidLength = 8
    package static let encLength = 32
    package static let tagLength = 16
    package static let maxSidLength = 64
    /// 72 h plus 10 min of clock skew (E8). Hard-coded, not a server value.
    package static let maxEnvelopeAgeSeconds: Int64 = 259_800
    /// `E2EE_MAX_PLAINTEXT_BYTES` (E8): the largest serialized `SealedContent`.
    package static let maxPlaintextBytes = 32_768
    /// The largest binary envelope: 32768 B of plaintext with a 64-byte `sid` (`budget` row `max_plaintext_32768_sid64`).
    /// A fetched envelope above it is `bad_envelope` before any parsing (H6); the fetch RPC could otherwise hand the
    /// extension megabytes.
    package static let maxBinaryEnvelopeBytes = 32_891

    /// `ver, suite, kid, lp8(sid)`: bound into the HPKE `info` (E6).
    package let header: Data
    package let kid: Data
    package let sid: String
    /// The HPKE encapsulated key, an X25519 public key.
    package let enc: Data
    /// AEAD ciphertext followed by its tag.
    package let ciphertext: Data

    /// Steps 1 to 4 of E17 on the text form.
    package static func parse(text: String) -> Result<E2eeEnvelope, E2eeFailureCode> {
        // Step 1: not empty, url alphabet, not 1 mod 4 (`decode` checks the last two), at least 2 decoded bytes (F3).
        guard !text.isEmpty, let bytes = E2eeBase64URL.decode(text), bytes.count >= 2 else {
            return .failure(.badEnvelope)
        }
        return parse(bytes: bytes)
    }

    /// Steps 2 to 4 of E17 on the binary form (also what the fetch RPC returns).
    package static func parse(bytes input: Data) -> Result<E2eeEnvelope, E2eeFailureCode> {
        let bytes = [UInt8](input) // zero-based indices whatever slice the caller passed
        guard bytes.count >= 2 else { return .failure(.badEnvelope) }
        guard bytes[0] == version else { return .failure(.unsupportedVersion) }
        guard bytes[1] == suite else { return .failure(.unsupportedVersion) }
        let sidLengthOffset = 2 + kidLength
        guard bytes.count > sidLengthOffset else { return .failure(.badEnvelope) }
        let sidLength = Int(bytes[sidLengthOffset])
        guard (1...maxSidLength).contains(sidLength) else { return .failure(.badEnvelope) }
        let headerEnd = sidLengthOffset + 1 + sidLength
        guard bytes.count >= headerEnd + encLength + tagLength else { return .failure(.badEnvelope) }
        let sidBytes = bytes[(sidLengthOffset + 1)..<headerEnd]
        guard sidBytes.allSatisfy(isSidCharacter) else { return .failure(.badEnvelope) }
        let encEnd = headerEnd + encLength
        return .success(E2eeEnvelope(
            header: Data(bytes[0..<headerEnd]),
            kid: Data(bytes[2..<(2 + kidLength)]),
            sid: String(decoding: sidBytes, as: UTF8.self),
            enc: Data(bytes[headerEnd..<encEnd]),
            ciphertext: Data(bytes[encEnd...])))
    }

    /// `[A-Za-z0-9_.~-]`.
    package static func isSidCharacter(_ byte: UInt8) -> Bool {
        switch byte {
        case UInt8(ascii: "A")...UInt8(ascii: "Z"), UInt8(ascii: "a")...UInt8(ascii: "z"),
             UInt8(ascii: "0")...UInt8(ascii: "9"), UInt8(ascii: "_"), UInt8(ascii: "."), UInt8(ascii: "~"),
             UInt8(ascii: "-"):
            true
        default:
            false
        }
    }

    private init(header: Data, kid: Data, sid: String, enc: Data, ciphertext: Data) {
        self.header = header
        self.kid = kid
        self.sid = sid
        self.enc = enc
        self.ciphertext = ciphertext
    }

    /// The HPKE `info` (E6): `"sinch.push.e2ee.v1" || 0x00 || lp16(app_id) || lp16(installation_id) || header`.
    /// `appId` and `installationId` come from the key record the device stores, never from the push; they are used
    /// byte for byte (the opener never normalises). `nil` when one is longer than a 2-byte length can carry.
    package static func info(appId: String, installationId: String, header: Data) -> Data? {
        let app = Data(appId.utf8)
        let installation = Data(installationId.utf8)
        guard app.count <= Int(UInt16.max), installation.count <= Int(UInt16.max) else { return nil }
        var info = Data("sinch.push.e2ee.v1".utf8)
        info.append(0x00)
        info.append(UInt8(app.count >> 8))
        info.append(UInt8(app.count & 0xFF))
        info.append(app)
        info.append(UInt8(installation.count >> 8))
        info.append(UInt8(installation.count & 0xFF))
        info.append(installation)
        info.append(header)
        return info
    }
}
