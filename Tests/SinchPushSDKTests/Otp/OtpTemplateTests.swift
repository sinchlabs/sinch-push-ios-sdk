import UIKit
import XCTest

@testable import SinchPushSDK

final class OtpTemplateTests: XCTestCase {
    private func golden() throws -> OtpTemplate {
        try JSONDecoder().decode(OtpTemplate.self, from: OtpGolden.data("template.v1"))
    }

    func testTheGoldenDecodes() throws {
        let template = try golden()
        XCTAssertEqual(template.templateId, "default")
        XCTAssertEqual(template.version, 1)
        XCTAssertEqual(template.backgroundColor, "#FFFFFF")
        XCTAssertEqual(template.title, "Verification")
        XCTAssertEqual(template.subtitle, "Confirm it is you")
        XCTAssertEqual(template.imageUrl, "")
        XCTAssertEqual(template.primaryButton, .init(color: "#0B5FFF", text: "Confirm", style: .filled))
        XCTAssertEqual(template.cancelButton, .init(color: "#6B7280", text: "Cancel", style: .outlined))
    }

    func testTheBuiltInDefaultIsTheGolden() throws {
        XCTAssertEqual(OtpTemplate.builtInDefault, try golden())
    }

    func testTheDefaultSurvivesAnEncodeDecodeRoundTripInGoldenKeys() throws {
        let data = try JSONEncoder().encode(OtpTemplate.builtInDefault)
        let json = try XCTUnwrap(JSONSerialization.jsonObject(with: data) as? [String: Any])
        XCTAssertEqual(
            Set(json.keys),
            ["templateId", "version", "backgroundColor", "title", "subtitle", "imageUrl", "primaryButton", "cancelButton"])
        XCTAssertEqual(try JSONDecoder().decode(OtpTemplate.self, from: data), .builtInDefault)
    }

    func testAnUnknownButtonStyleDecodesToFilled() throws {
        let json = ##"{"color":"#000000","text":"Go","style":"glass"}"##
        let button = try JSONDecoder().decode(OtpTemplate.Button.self, from: Data(json.utf8))
        XCTAssertEqual(button.style, .filled)
        for (raw, style) in [("filled", OtpButtonStyle.filled), ("outlined", .outlined), ("text", .text)] {
            let decoded = try JSONDecoder().decode(OtpButtonStyle.self, from: Data("\"\(raw)\"".utf8))
            XCTAssertEqual(decoded, style)
        }
    }

    // MARK: - sanitized()

    func testAValidTemplateIsUnchanged() throws {
        var template = OtpTemplate.builtInDefault
        template.templateId = "dark"
        template.version = 7
        template.backgroundColor = "#11223380"
        template.imageUrl = "https://cdn.example.com/a.png"
        XCTAssertEqual(template.sanitized(), template)
    }

    func testAnInvalidColourFallsBackForThatFieldOnly() {
        var template = OtpTemplate.builtInDefault
        template.title = "Custom"
        template.backgroundColor = "red"
        template.primaryButton.color = "#12345"
        template.cancelButton.color = "#GGGGGG"
        let clean = template.sanitized()
        XCTAssertEqual(clean.title, "Custom")
        XCTAssertEqual(clean.backgroundColor, OtpTemplate.builtInDefault.backgroundColor)
        XCTAssertEqual(clean.primaryButton.color, OtpTemplate.builtInDefault.primaryButton.color)
        XCTAssertEqual(clean.cancelButton.color, OtpTemplate.builtInDefault.cancelButton.color)
    }

    func testEmptyTitleAndButtonTextFallBackButAnEmptySubtitleIsKept() {
        var template = OtpTemplate.builtInDefault
        template.title = ""
        template.subtitle = ""
        template.primaryButton.text = ""
        template.cancelButton.text = String(repeating: "x", count: 41)
        let clean = template.sanitized()
        XCTAssertEqual(clean.title, "Verification")
        XCTAssertEqual(clean.subtitle, "")
        XCTAssertEqual(clean.primaryButton.text, "Confirm")
        XCTAssertEqual(clean.cancelButton.text, "Cancel")
    }

    func testImageUrlRules() {
        let allowed = [
            "", "https://example.com/a.png", "HTTPS://example.com/a.png", "http://localhost:8080/a.png",
            "http://127.0.0.1/a.png", "http://10.0.2.2:9000/a.png"
        ]
        let refused = [
            "http://example.com/a.png", "ftp://example.com/a.png", "javascript:alert(1)", "not a url",
            "https:///no-host", "file:///etc/passwd", "//example.com/a.png"
        ]
        for url in allowed {
            var template = OtpTemplate.builtInDefault
            template.imageUrl = url
            XCTAssertEqual(template.sanitized().imageUrl, url, url)
        }
        for url in refused {
            var template = OtpTemplate.builtInDefault
            template.imageUrl = url
            XCTAssertEqual(template.sanitized().imageUrl, "", url)
        }
    }

    func testBadTemplateIdAndVersionZeroFallBack() {
        var template = OtpTemplate.builtInDefault
        template.templateId = "bad id"
        template.version = 0
        let clean = template.sanitized()
        XCTAssertEqual(clean.templateId, "default")
        XCTAssertEqual(clean.version, 1)
    }

    func testStyleSurvivesSanitising() {
        var template = OtpTemplate.builtInDefault
        template.primaryButton.style = .text
        template.cancelButton.style = .filled
        let clean = template.sanitized()
        XCTAssertEqual(clean.primaryButton.style, .text)
        XCTAssertEqual(clean.cancelButton.style, .filled)
    }

    // MARK: - gRPC response

    func testAResponseConvertsAndAnUnknownStyleBecomesFilled() {
        var response = Sinch_Push_Sdk_V1beta1_GetOtpTemplateResponse()
        response.templateID = "dark"
        response.version = 4
        response.backgroundColor = "#000000"
        response.title = "Hi"
        response.subtitle = "There"
        response.imageURL = ""
        response.primaryButton = .with { $0.color = "#FFFFFF"; $0.text = "Yes"; $0.style = "text" }
        response.cancelButton = .with { $0.color = "#CCCCCC"; $0.text = "No"; $0.style = "weird" }
        let template = OtpTemplate(response: response)
        XCTAssertEqual(template.templateId, "dark")
        XCTAssertEqual(template.version, 4)
        XCTAssertEqual(template.primaryButton, .init(color: "#FFFFFF", text: "Yes", style: .text))
        XCTAssertEqual(template.cancelButton.style, .filled)
        XCTAssertEqual(template.sanitized(), template)
    }

    func testAResponseWithoutButtonsSanitisesToTheDefaultButtons() {
        var response = Sinch_Push_Sdk_V1beta1_GetOtpTemplateResponse()
        response.templateID = "x"
        response.version = 2
        response.backgroundColor = "#101010"
        response.title = "T"
        let clean = OtpTemplate(response: response).sanitized()
        XCTAssertEqual(clean.primaryButton.color, OtpTemplate.builtInDefault.primaryButton.color)
        XCTAssertEqual(clean.primaryButton.text, OtpTemplate.builtInDefault.primaryButton.text)
        XCTAssertEqual(clean.cancelButton.text, "Cancel")
        XCTAssertEqual(clean.backgroundColor, "#101010")
    }

    // MARK: - Colour

    func testColourParsing() throws {
        let opaque = try XCTUnwrap(OtpColor.parse("#FF8000"))
        XCTAssertEqual(opaque.red, 1, accuracy: 0.001)
        XCTAssertEqual(opaque.green, 128.0 / 255, accuracy: 0.001)
        XCTAssertEqual(opaque.blue, 0, accuracy: 0.001)
        XCTAssertEqual(opaque.alpha, 1)
        let translucent = try XCTUnwrap(OtpColor.parse("#00ff0080"))
        XCTAssertEqual(translucent.green, 1, accuracy: 0.001)
        XCTAssertEqual(translucent.alpha, 128.0 / 255, accuracy: 0.001)
        for bad in ["", "FF8000", "#FF80", "#FF80000", "#FF800000FF", "#GG0000", "#FF 000", "#ÄÄÄÄÄÄ"] {
            XCTAssertNil(OtpColor.parse(bad), bad)
        }
    }

    func testUIColorFromHex() throws {
        let color = try XCTUnwrap(UIColor(otpHex: "#0B5FFF"))
        var red: CGFloat = 0, green: CGFloat = 0, blue: CGFloat = 0, alpha: CGFloat = 0
        color.getRed(&red, green: &green, blue: &blue, alpha: &alpha)
        XCTAssertEqual(red, 11.0 / 255, accuracy: 0.002)
        XCTAssertEqual(blue, 1, accuracy: 0.002)
        XCTAssertEqual(alpha, 1)
        XCTAssertNil(UIColor(otpHex: "blue"))
    }

    func testTextColourFollowsTheLuminanceOfTheBackground() {
        XCTAssertTrue(OtpColor.prefersDarkText(onHex: "#FFFFFF"))
        XCTAssertTrue(OtpColor.prefersDarkText(onHex: "#FFEB3B"))
        XCTAssertFalse(OtpColor.prefersDarkText(onHex: "#000000"))
        XCTAssertFalse(OtpColor.prefersDarkText(onHex: "#0B5FFF"))
        XCTAssertFalse(OtpColor.prefersDarkText(onHex: "#6B7280"))
        XCTAssertTrue(OtpColor.prefersDarkText(onHex: "#FFFFFF00"), "alpha is ignored")
        XCTAssertTrue(OtpColor.prefersDarkText(onHex: "garbage"), "an invalid colour is the white default")
    }
}
