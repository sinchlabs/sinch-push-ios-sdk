import CryptoKit
import Foundation

/// The X25519 `enc` values the opener refuses before it calls HPKE (CONTRACT E4, E17 step 6, F2): the low-order points
/// and their non-canonical encodings. CryptoKit may not reject an all-zero shared secret on its own, so this check is
/// load-bearing whatever CryptoKit does.
///
/// Seven u-coordinates, little-endian as RFC 7748: `0`, `1` (order 4), the two points of order 8, `p-1`, `p`, `p+1`.
/// RFC 7748 masks bit 255 of `u`, so an encoding that differs only in that bit is the same point and is refused too.
package enum E2eeLowOrderPoints {
    package static let denyList: [Data] = [
        littleEndian("0000000000000000000000000000000000000000000000000000000000000000"), // 0
        littleEndian("0100000000000000000000000000000000000000000000000000000000000000"), // 1, order 4
        littleEndian("e0eb7a7c3b41b8ae1656e3faf19fc46ada098deb9c32b1fd866205165f49b800"), // order 8
        littleEndian("5f9c95bca3508c24b1d0b1559c83ef5b04445cc4581c8e86d8224eddd09f1157"), // order 8
        littleEndian("ecffffffffffffffffffffffffffffffffffffffffffffffffffffffffffff7f"), // p - 1
        littleEndian("edffffffffffffffffffffffffffffffffffffffffffffffffffffffffffff7f"), // p
        littleEndian("eeffffffffffffffffffffffffffffffffffffffffffffffffffffffffffff7f") // p + 1
    ]

    /// Whether `enc` (32 bytes, bit 255 ignored) is one of the seven points.
    package static func isDenied(_ enc: Data) -> Bool {
        guard enc.count == 32 else { return false }
        var masked = [UInt8](enc)
        masked[31] &= 0x7F
        return denyList.contains { $0.elementsEqual(masked) }
    }

    private static func littleEndian(_ hex: String) -> Data {
        var data = Data()
        var index = hex.startIndex
        while index < hex.endIndex {
            let next = hex.index(index, offsetBy: 2)
            data.append(UInt8(hex[index..<next], radix: 16)!)
            index = next
        }
        return data
    }
}

/// HPKE (RFC 9180) base mode, KEM `DHKEM(X25519, HKDF-SHA256)`, KDF `HKDF-SHA256`, AEAD `ChaCha20-Poly1305`, one-shot
/// open with sequence number 0 (CONTRACT E4). CryptoKit's own implementation, no hand-written key schedule (K1, M9).
/// The envelope header is bound through `info` and the AAD is empty (E6).
///
/// CryptoKit's HPKE is iOS 17 / macOS 14; the package keeps `.macOS(.v13)`, hence the availability.
@available(iOS 17, macOS 14, *)
package enum E2eeHpke {
    package enum Failure: Error, Equatable {
        /// `enc` is one of the seven low-order points (F2).
        case lowOrderEnc
        /// CryptoKit refused the key, the encapsulated key or the ciphertext.
        case openFailed
    }

    private static let suite = HPKE.Ciphersuite(kem: .Curve25519_HKDF_SHA256, kdf: .HKDF_SHA256, aead: .chaChaPoly)

    /// Opens `ciphertext` (AEAD ciphertext followed by its 16-byte tag) sent to `privateKey` under `enc`.
    ///
    /// The low-order deny list is checked before CryptoKit is called. `aad` is empty for our envelopes; it exists so
    /// RFC 9180 appendix A.2, whose ciphertexts carry an AAD, can run against the same code.
    package static func open(privateKey: Data, enc: Data, ciphertext: Data, info: Data,
                             aad: Data = Data()) throws(Failure) -> Data {
        guard !E2eeLowOrderPoints.isDenied(enc) else { throw .lowOrderEnc }
        do {
            let key = try Curve25519.KeyAgreement.PrivateKey(rawRepresentation: privateKey)
            var recipient = try HPKE.Recipient(privateKey: key, ciphersuite: suite, info: info, encapsulatedKey: enc)
            return try recipient.open(ciphertext, authenticating: aad)
        } catch {
            throw .openFailed
        }
    }
}
