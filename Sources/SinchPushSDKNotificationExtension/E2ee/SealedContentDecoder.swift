import Foundation

/// The decrypted content of a sealed push (`sinch.push.e2ee.v1beta1.SealedContent`, CONTRACT E7).
package struct SealedContent: Equatable, Sendable {
    package var title: String
    package var body: String
    package var imageURL: String
    package var metadata: [String: String]
    /// The sealer's clock at sealing time. 0 when the field is absent, which counts as stale (E17 step 8).
    package var sealedAtUnixSeconds: Int64

    package init(title: String = "", body: String = "", imageURL: String = "", metadata: [String: String] = [:],
                 sealedAtUnixSeconds: Int64 = 0) {
        self.title = title
        self.body = body
        self.imageURL = imageURL
        self.metadata = metadata
        self.sealedAtUnixSeconds = sealedAtUnixSeconds
    }
}

/// A strict, hand-written proto3 reader for `SealedContent`: the extension is Foundation and UserNotifications only, so
/// there is no SwiftProtobuf. The rules are CONTRACT E7 (M5, F1) and are the same in every implementation:
///
/// - a string field (1, 2, 3, a map key or a map value) that is not valid UTF-8 is malformed;
/// - field 1, 2, 3 or 5 occurring twice is malformed;
/// - a known field with the wrong wire type is malformed;
/// - wire types 3 and 4 (groups) are malformed anywhere, and so is any wire type above 5;
/// - a length that runs past the end is malformed;
/// - unknown fields with wire types 0, 1, 2 and 5 are skipped, also inside a map entry;
/// - a map entry with a missing key or value decodes as `""` and a duplicate map key is last-wins (F1);
/// - more than `E2eeEnvelope.maxPlaintextBytes` of input is malformed.
package enum SealedContentDecoder {
    /// `nil` means malformed (E17 `malformed_content`).
    package static func decode(_ data: Data) -> SealedContent? {
        let bytes = [UInt8](data)
        guard bytes.count <= E2eeEnvelope.maxPlaintextBytes else { return nil }
        var reader = Reader(bytes: bytes)
        var content = SealedContent()
        var seenTitle = false, seenBody = false, seenImage = false, seenSealedAt = false

        while !reader.atEnd {
            guard let (field, wire) = reader.readTag() else { return nil }
            switch wire {
            case .varint:
                guard let value = reader.readVarint() else { return nil }
                switch field {
                case 5:
                    guard !seenSealedAt else { return nil }
                    seenSealedAt = true
                    content.sealedAtUnixSeconds = Int64(bitPattern: value)
                case 1, 2, 3, 4:
                    return nil
                default:
                    break // unknown field, skipped
                }
            case .fixed64:
                guard reader.skip(8), !(1...5).contains(field) else { return nil }
            case .fixed32:
                guard reader.skip(4), !(1...5).contains(field) else { return nil }
            case .lengthDelimited:
                guard let value = reader.readLengthDelimited() else { return nil }
                switch field {
                case 1:
                    guard !seenTitle, let text = string(value) else { return nil }
                    seenTitle = true
                    content.title = text
                case 2:
                    guard !seenBody, let text = string(value) else { return nil }
                    seenBody = true
                    content.body = text
                case 3:
                    guard !seenImage, let text = string(value) else { return nil }
                    seenImage = true
                    content.imageURL = text
                case 4:
                    guard let (key, entry) = decodeMapEntry(value) else { return nil }
                    content.metadata[key] = entry
                case 5:
                    return nil
                default:
                    break // unknown field, skipped
                }
            }
        }
        return content
    }

    /// One map entry (a key/value message). A missing key or value is `""`; an unknown field is skipped.
    private static func decodeMapEntry(_ bytes: ArraySlice<UInt8>) -> (String, String)? {
        var reader = Reader(bytes: Array(bytes))
        var key = "", value = ""
        while !reader.atEnd {
            guard let (field, wire) = reader.readTag() else { return nil }
            switch wire {
            case .varint:
                guard reader.readVarint() != nil, field != 1, field != 2 else { return nil }
            case .fixed64:
                guard reader.skip(8), field != 1, field != 2 else { return nil }
            case .fixed32:
                guard reader.skip(4), field != 1, field != 2 else { return nil }
            case .lengthDelimited:
                guard let payload = reader.readLengthDelimited() else { return nil }
                switch field {
                case 1:
                    guard let text = string(payload) else { return nil }
                    key = text
                case 2:
                    guard let text = string(payload) else { return nil }
                    value = text
                default:
                    break // unknown field inside the entry, skipped (F1)
                }
            }
        }
        return (key, value)
    }

    /// Strict UTF-8, the same as Go's `utf8.Valid` (H7): `String(decoding:as:)` repairs invalid input with U+FFFD and
    /// the round trip refuses anything it repaired, so only the exact bytes pass. A leading BOM (EF BB BF) is valid
    /// and kept; `String(bytes:encoding:)` would strip it, which is why it is not used here.
    private static func string(_ bytes: ArraySlice<UInt8>) -> String? {
        if bytes.isEmpty { return "" }
        let text = String(decoding: bytes, as: UTF8.self)
        guard text.utf8.elementsEqual(bytes) else { return nil }
        return text
    }

    private enum WireType {
        case varint, fixed64, lengthDelimited, fixed32
    }

    private struct Reader {
        let bytes: [UInt8]
        var position = 0

        init(bytes: [UInt8]) {
            self.bytes = bytes
        }

        var atEnd: Bool { position >= bytes.count }

        /// A tag: `nil` for a bad varint, field number 0 or above 2^29 - 1, a group wire type or an unknown one.
        mutating func readTag() -> (field: Int, wire: WireType)? {
            guard let tag = readVarint(), tag >> 3 > 0, tag >> 3 <= 0x1FFF_FFFF else { return nil }
            let wire: WireType
            switch tag & 7 {
            case 0: wire = .varint
            case 1: wire = .fixed64
            case 2: wire = .lengthDelimited
            case 5: wire = .fixed32
            default: return nil // 3 and 4 are groups; 6 and 7 do not exist
            }
            return (Int(tag >> 3), wire)
        }

        /// A protobuf varint of at most 10 bytes; the 10th may only carry bit 63.
        mutating func readVarint() -> UInt64? {
            var value: UInt64 = 0
            for index in 0..<10 {
                guard position < bytes.count else { return nil }
                let byte = bytes[position]
                position += 1
                if index == 9, byte > 1 { return nil }
                value |= UInt64(byte & 0x7F) << UInt64(7 * index)
                if byte < 0x80 { return value }
            }
            return nil
        }

        mutating func skip(_ count: Int) -> Bool {
            guard bytes.count - position >= count else { return false }
            position += count
            return true
        }

        mutating func readLengthDelimited() -> ArraySlice<UInt8>? {
            guard let length = readVarint(), length <= UInt64(bytes.count - position) else { return nil }
            let start = position
            position += Int(length)
            return bytes[start..<position]
        }
    }
}
