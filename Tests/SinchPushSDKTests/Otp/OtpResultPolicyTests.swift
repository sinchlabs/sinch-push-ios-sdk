import XCTest

@testable import SinchPushSDK

final class OtpResultPolicyTests: XCTestCase {
    private func request(_ mode: OtpMode, code: String? = nil) -> OtpRequest {
        OtpRequest(messageId: "m", mode: mode, code: code, templateId: nil, expiresAt: Date(timeIntervalSince1970: 1))
    }

    func testApproveMode() {
        XCTAssertEqual(OtpResultPolicy.value(for: .primary, request: request(.approve)), "APPROVED")
        XCTAssertEqual(OtpResultPolicy.value(for: .cancel, request: request(.approve)), "CANCELLED")
    }

    func testCodeModePrimaryIsConfirmedNeverTheCodeText() {
        XCTAssertEqual(OtpResultPolicy.value(for: .primary, request: request(.code, code: "0042")), "CONFIRMED")
        XCTAssertEqual(OtpResultPolicy.value(for: .cancel, request: request(.code, code: "0042")), "CANCELLED")
    }

    func testACodeModeRequestWithoutACodeStillAnswersConfirmed() {
        XCTAssertEqual(OtpResultPolicy.value(for: .primary, request: request(.code)), "CONFIRMED")
    }

    func testCodeModeAllowsOnlyConfirmedAndCancelled() {
        let code = request(.code, code: "0042")
        XCTAssertTrue(OtpResultPolicy.isAllowed("CONFIRMED", for: code))
        XCTAssertTrue(OtpResultPolicy.isAllowed("CANCELLED", for: code))
        XCTAssertFalse(OtpResultPolicy.isAllowed("0042", for: code))
        XCTAssertFalse(OtpResultPolicy.isAllowed("APPROVED", for: code))
    }

    func testApproveModeRejectsConfirmed() {
        let approve = request(.approve)
        XCTAssertFalse(OtpResultPolicy.isAllowed("CONFIRMED", for: approve))
        XCTAssertTrue(OtpResultPolicy.isAllowed("APPROVED", for: approve))
    }

    func testTheFixedConstants() {
        XCTAssertEqual(OtpResult.approved, "APPROVED")
        XCTAssertEqual(OtpResult.confirmed, "CONFIRMED")
        XCTAssertEqual(OtpResult.cancelled, "CANCELLED")
    }

    func testLengthBoundsAreInUtf8Bytes() {
        XCTAssertTrue(OtpResultPolicy.isValid("x"))
        XCTAssertTrue(OtpResultPolicy.isValid(String(repeating: "a", count: 1024)))
        XCTAssertFalse(OtpResultPolicy.isValid(String(repeating: "a", count: 1025)))
        XCTAssertFalse(OtpResultPolicy.isValid(""))
    }

    func testMultiByteCharactersCountTheirBytes() {
        // 512 two-byte characters are 1024 bytes (512 characters, 512 UTF-16 units): valid.
        XCTAssertTrue(OtpResultPolicy.isValid(String(repeating: "é", count: 512)))
        XCTAssertFalse(OtpResultPolicy.isValid(String(repeating: "é", count: 513)))
        // 341 three-byte characters = 1023 bytes; 342 = 1026.
        XCTAssertTrue(OtpResultPolicy.isValid(String(repeating: "€", count: 341)))
        XCTAssertFalse(OtpResultPolicy.isValid(String(repeating: "€", count: 342)))
        // Four-byte emoji: 256 = 1024 bytes, 257 = 1028.
        XCTAssertTrue(OtpResultPolicy.isValid(String(repeating: "😀", count: 256)))
        XCTAssertFalse(OtpResultPolicy.isValid(String(repeating: "😀", count: 257)))
    }

    func testNulIsInvalidAnywhere() {
        XCTAssertFalse(OtpResultPolicy.isValid("\u{0}"))
        XCTAssertFalse(OtpResultPolicy.isValid("12\u{0}34"))
        XCTAssertFalse(OtpResultPolicy.isValid("1234\u{0}"))
    }

    func testValidateIsTheSameAsIsValid() {
        XCTAssertTrue(OtpResultPolicy.validate("APPROVED"))
        XCTAssertFalse(OtpResultPolicy.validate(""))
    }
}
