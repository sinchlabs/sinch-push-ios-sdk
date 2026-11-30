import XCTest
@testable import SinchPushSDK

@MainActor
final class OtpAppearanceTests: XCTestCase {
    func testSharedAppearanceFixtures() throws {
        let fixture = try AppearanceVectors.read()
        for vector in fixture.cases {
            let expectedValues = fixture.defaults.merging(vector.expected) { _, override in override }
            let expected = try JSONDecoder().decode(Expected.self, from: JSONSerialization.data(withJSONObject: expectedValues))
            let appearance = try JSONDecoder().decode(Input.self, from: JSONSerialization.data(withJSONObject: vector.input))
                .appearance
            let screen = model(for: appearance, mode: .code)

            XCTAssertEqual(screen.title, expected.title, vector.name)
            XCTAssertEqual(screen.subtitle, expected.description, vector.name)
            XCTAssertEqual(screen.background, OtpRGB(hex: expected.backgroundColor)?.opaque, vector.name)
            XCTAssertEqual(screen.primary.text, expected.primaryText == "Done" ? InAppBundle.localized("Done") : expected.primaryText, vector.name)
            XCTAssertEqual(screen.primary.style, expected.primaryStyle, vector.name)
            XCTAssertEqual(screen.primary.fill, OtpRGB(hex: expected.primaryFill), vector.name)
            XCTAssertEqual(screen.cancel.text, InAppBundle.localized(expected.cancelText), vector.name)
            XCTAssertEqual(screen.cancel.style, expected.cancelStyle, vector.name)
            XCTAssertEqual(screen.logoURL?.absoluteString, expected.logoUrl, vector.name)
            XCTAssertEqual(screen.imageURL?.absoluteString, expected.imageUrl, vector.name)

            let configuredCancelColor = OtpRGB(hex: appearance.resolved(for: .code).cancelButton.color)
            XCTAssertEqual(screen.cancel.label, expected.cancelNeedsContrastFallback ? screen.text : configuredCancelColor, vector.name)
            let fill = try XCTUnwrap(screen.primary.fill, vector.name).composited(over: screen.background)
            XCTAssertGreaterThanOrEqual(screen.primary.label.contrast(with: fill), 4.5, vector.name)

            let approve = model(for: appearance, mode: .approve)
            let approveLabel = expected.primaryText == "Done" ? InAppBundle.localized("Approve") : expected.primaryText
            XCTAssertEqual(approve.primary.text, approveLabel, vector.name)
        }
    }

    func testUTF16LimitsAndIndependentMediaValidation() {
        let title = String(repeating: "🔒", count: 60)
        let subtitle = String(repeating: "🔒", count: 150)
        let button = String(repeating: "🔒", count: 20)
        let atLimit = OtpAppearance(title: title, description: subtitle, primaryButton: .init(text: button))
            .resolved(for: .approve)
        XCTAssertEqual(atLimit.title, title)
        XCTAssertEqual(atLimit.subtitle, subtitle)
        XCTAssertEqual(atLimit.primaryButton.text, button)

        let tooLong = OtpAppearance(title: title + "a", description: subtitle + "a",
                                    primaryButton: .init(text: button + "a", style: .outlined)).resolved(for: .approve)
        XCTAssertEqual(tooLong.title, OtpTemplate.builtInDefault.title)
        XCTAssertEqual(tooLong.subtitle, OtpTemplate.builtInDefault.subtitle)
        XCTAssertEqual(tooLong.primaryButton.text, InAppBundle.localized("Approve"))
        XCTAssertEqual(tooLong.primaryButton.style, .outlined)

        let appearance = OtpAppearance(logoUrl: "https://user:password@cdn.example.com/logo.png",
                                       imageUrl: "https://cdn.example.com/illustration.png")
        XCTAssertNil(model(for: appearance).logoURL)
        XCTAssertNotNil(model(for: appearance).imageURL)
        let base = "https://cdn.example.com/"
        let exact = base + String(repeating: "x", count: 2048 - base.utf16.count)
        XCTAssertNotNil(OtpAppearance.mediaURL(exact))
        XCTAssertNil(OtpAppearance.mediaURL(exact + "x"))
    }

    private func model(for appearance: OtpAppearance, mode: OtpMode = .approve) -> OtpScreenModel {
        let request = OtpRequest(messageId: "m", mode: mode, code: nil, templateId: nil, expiresAt: Date())
        return OtpScreenModel(content: OtpScreenContent(request: request, template: appearance.resolved(for: mode),
                                                       logoURL: OtpAppearance.mediaURL(appearance.logoUrl)))
    }

    private struct AppearanceVectors {
        let defaults: [String: Any]
        let cases: [(name: String, input: [String: Any], expected: [String: Any])]

        static func read() throws -> Self {
            let raw = try JSONSerialization.jsonObject(with: OtpGolden.data("appearance.v1"))
            let fixture = try XCTUnwrap(raw as? [String: Any])
            let defaults = try XCTUnwrap(fixture["defaults"] as? [String: Any])
            let cases = try XCTUnwrap(fixture["cases"] as? [[String: Any]])
            return try Self(defaults: defaults, cases: cases.map { vector in
                (try XCTUnwrap(vector["name"] as? String),
                 try XCTUnwrap(vector["input"] as? [String: Any]),
                 try XCTUnwrap(vector["expected"] as? [String: Any]))
            })
        }
    }

    private struct Expected: Decodable {
        let title: String
        let description: String?
        let backgroundColor: String
        let primaryText: String
        let primaryStyle: OtpButtonStyle
        let primaryFill: String
        let cancelText: String
        let cancelStyle: OtpButtonStyle
        let cancelNeedsContrastFallback: Bool
        let logoUrl: String?
        let imageUrl: String?
    }

    private struct Input: Decodable {
        struct Button: Decodable {
            var text: String?
            var color: String?
            var style: OtpButtonStyle?

            var value: OtpAppearance.Button { .init(text: text, color: color, style: style) }
        }

        var logoUrl: String?
        var title: String?
        var description: String?
        var imageUrl: String?
        var backgroundColor: String?
        var primaryButton: Button?
        var cancelButton: Button?

        var appearance: OtpAppearance {
            OtpAppearance(logoUrl: logoUrl, title: title, description: description,
                          imageUrl: imageUrl, backgroundColor: backgroundColor,
                          primaryButton: primaryButton?.value, cancelButton: cancelButton?.value)
        }
    }
}
