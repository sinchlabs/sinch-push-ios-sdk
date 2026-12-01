import Foundation
import SinchPushSDKNotificationExtension
import XCTest

/// Byte copy of the relay vectors pinned in the E2EE prototype at 182f1fb.
/// Relay commit c996b80, SHA-256 26ba5ea738209dec53bae0a3dcf24c98c40994a67227407cdcf93667f5d62aae.
struct NotificationE2eeVectors: Decodable {
    struct Key: Decodable {
        let name: String
        let skHex: String
        let kidText: String
    }

    struct Case: Decodable {
        private struct WireContent: Decodable {
            let title: String
            let body: String
            let imageUrl: String
            let metadata: [String: String]
            let sealedAtUnixSeconds: Int64
        }

        let name: String
        let appId: String
        let installationId: String
        let recipient: String
        let envelopeText: String
        private let wireContent: WireContent

        private enum CodingKeys: String, CodingKey {
            case name, appId, installationId, recipient, envelopeText
            case wireContent = "content"
        }

        var content: SealedContent {
            SealedContent(title: wireContent.title, body: wireContent.body, imageURL: wireContent.imageUrl,
                          metadata: wireContent.metadata, sealedAtUnixSeconds: wireContent.sealedAtUnixSeconds)
        }
    }

    struct Negative: Decodable {
        let name: String
        let appId: String
        let installationId: String
        let keysHeld: [String]
        let envelopeText: String
        let expect: String
    }

    struct RpcExamples: Decodable {
        struct Fetch: Decodable {
            struct Request: Decodable { let fetchToken: String }
            struct Response: Decodable { let envelope: String }
            let request: Request
            let response: Response
        }
        let getSealedMessage: Fetch
    }

    let nowUnixSeconds: Int64
    let keys: [Key]
    let cases: [Case]
    let negative: [Negative]
    let rpcExamples: RpcExamples

    static func load() throws -> Self {
        let url = try XCTUnwrap(Bundle.module.url(forResource: "vectors.v1", withExtension: "json", subdirectory: "E2eeFixtures"))
        let decoder = JSONDecoder()
        decoder.keyDecodingStrategy = .convertFromSnakeCase
        return try decoder.decode(Self.self, from: Data(contentsOf: url))
    }

    var clock: @Sendable () -> Date {
        let seconds = TimeInterval(nowUnixSeconds)
        return { Date(timeIntervalSince1970: seconds) }
    }

    func keys(_ names: [String], appId: String, installationId: String) throws -> [E2eeKey] {
        try names.map { name in
            let key = try XCTUnwrap(keys.first { $0.name == name })
            let encoded = try XCTUnwrap(key.skHex.utf8.count == 64 ? Array(key.skHex.utf8) : nil, "Invalid key fixture \(name)")
            let bytes = try stride(from: 0, to: encoded.count, by: 2).map { offset in
                let pair = String(decoding: encoded[offset...offset + 1], as: UTF8.self)
                return try XCTUnwrap(UInt8(pair, radix: 16))
            }
            return E2eeKey(kid: try XCTUnwrap(E2eeBase64URL.decode(key.kidText)), privateKey: Data(bytes),
                           appId: appId, installationId: installationId)
        }
    }
}
