import Foundation
import SinchPushSDKNotificationExtension
import XCTest

@testable import SinchPushSDK

final class E2eeWireTests: XCTestCase {
    func testSubscribeDistinguishesOmittedKeyFromWithdrawal() throws {
        var subscribe = Sinch_Push_Sdk_V1beta1_SubscribeRequest()
        XCTAssertEqual(try subscribe.serializedData(), Data())

        subscribe.encryptionKey = Sinch_Push_Sdk_V1beta1_DeviceEncryptionKey()
        XCTAssertEqual(try subscribe.serializedData(), Data([0x62, 0x00])) // Field 12, empty message.
        XCTAssertTrue(try Sinch_Push_Sdk_V1beta1_SubscribeRequest(serializedBytes: subscribe.serializedData()).hasEncryptionKey)

        subscribe.encryptionKey.publicKey = Data(repeating: 1, count: 32)
        subscribe.encryptionKey.keyID = "kid"
        subscribe.encryptionKey.createdAtUnixSeconds = 123
        let decoded = try Sinch_Push_Sdk_V1beta1_SubscribeRequest(serializedBytes: subscribe.serializedData())
        XCTAssertEqual(decoded.encryptionKey, subscribe.encryptionKey)
    }

    func testGeneratedFetchMessagesMatchTheExtensionEncoding() throws {
        let vector = try NotificationE2eeVectors.load().rpcExamples.getSealedMessage
        var request = Sinch_Push_Sdk_V1beta1_GetSealedMessageRequest()
        request.fetchToken = vector.request.fetchToken
        let requestBody = GRPCWebGetSealedMessage.body(token: request.fetchToken)
        XCTAssertEqual(requestBody.dropFirst(5), try request.serializedData())

        var response = Sinch_Push_Sdk_V1beta1_GetSealedMessageResponse()
        response.envelope = try XCTUnwrap(Data(base64Encoded: vector.response.envelope))
        response.expiresAtUnixSeconds = 123
        let bytes = try response.serializedData()
        var frame = Data([0x00])
        withUnsafeBytes(of: UInt32(bytes.count).bigEndian) { frame.append(contentsOf: $0) }
        frame.append(bytes)
        XCTAssertEqual(GRPCWebGetSealedMessage.classify(httpStatus: 200, headerGrpcStatus: "0", body: frame),
                       .envelope(response.envelope))
    }

    func testE2eeEventNumbers() {
        XCTAssertEqual(Sinch_Push_Events_V1beta1_PushEventType.e2EeDecryptFailed.rawValue, 700)
        XCTAssertEqual(Sinch_Push_Events_V1beta1_PushEventType.e2EeSkippedNoKey.rawValue, 701)
    }
}
