import Foundation

#if canImport(UIKit)
import UIKit
#endif

/// How a template button is drawn (CONTRACT D5). An unknown string decodes to `.filled`.
public enum OtpButtonStyle: String, Sendable, Codable, Equatable {
    case filled, outlined, text

    public init(from decoder: any Swift.Decoder) throws {
        let raw = try decoder.singleValueContainer().decode(String.self)
        self = OtpButtonStyle(rawValue: raw) ?? .filled
    }
}

/// The OTP screen template (CONTRACT D5): the JSON of the golden `template.v1.json`, camelCase keys.
/// Colours are `#RRGGBB` or `#RRGGBBAA`. There are no text colours: the UI derives them from the luminance.
public struct OtpTemplate: Sendable, Codable, Equatable {
    public struct Button: Sendable, Codable, Equatable {
        public var color: String
        public var text: String
        public var style: OtpButtonStyle

        public init(color: String, text: String, style: OtpButtonStyle) {
            self.color = color
            self.text = text
            self.style = style
        }
    }

    public var templateId: String
    public var version: UInt32
    public var backgroundColor: String
    public var title: String
    public var subtitle: String
    /// Empty (no image), https, or http for localhost only.
    public var imageUrl: String
    public var primaryButton: Button
    public var cancelButton: Button

    public init(
        templateId: String, version: UInt32, backgroundColor: String, title: String, subtitle: String,
        imageUrl: String, primaryButton: Button, cancelButton: Button
    ) {
        self.templateId = templateId
        self.version = version
        self.backgroundColor = backgroundColor
        self.title = title
        self.subtitle = subtitle
        self.imageUrl = imageUrl
        self.primaryButton = primaryButton
        self.cancelButton = cancelButton
    }

    /// The built-in template, used whole when there is neither a cache entry nor a network, and field by field
    /// when a fetched template has an invalid field. Equal to the golden `template.v1.json`.
    public static let builtInDefault = OtpTemplate(
        templateId: "default", version: 1, backgroundColor: "#FFFFFF", title: "Verification",
        subtitle: "Confirm it is you", imageUrl: "",
        primaryButton: Button(color: "#0B5FFF", text: "Confirm", style: .filled),
        cancelButton: Button(color: "#6B7280", text: "Cancel", style: .outlined))

    /// Each invalid field falls back to `builtInDefault`, the valid ones stay (part 3 section 2.2).
    /// Invalid: a colour that is not `#RRGGBB[AA]`, an empty or too long title / button text, a template id outside
    /// `[A-Za-z0-9_.~-]{1,64}`, version 0, an image URL that is not empty, https, or http to a local host.
    /// An empty subtitle is valid.
    public func sanitized() -> OtpTemplate {
        let base = OtpTemplate.builtInDefault
        return OtpTemplate(
            templateId: Self.isTemplateId(templateId) ? templateId : base.templateId,
            version: version >= 1 ? version : base.version,
            backgroundColor: OtpColor.parse(backgroundColor) != nil ? backgroundColor : base.backgroundColor,
            title: Self.text(title, 1, 120, base.title),
            subtitle: Self.text(subtitle, 0, 300, base.subtitle),
            imageUrl: Self.isAllowedImageUrl(imageUrl) ? imageUrl : base.imageUrl,
            primaryButton: Self.sanitize(primaryButton, fallback: base.primaryButton),
            cancelButton: Self.sanitize(cancelButton, fallback: base.cancelButton))
    }

    private static func sanitize(_ button: Button, fallback: Button) -> Button {
        Button(
            color: OtpColor.parse(button.color) != nil ? button.color : fallback.color,
            text: text(button.text, 1, 40, fallback.text), style: button.style)
    }

    private static func text(_ value: String, _ min: Int, _ max: Int, _ fallback: String) -> String {
        (min...max).contains(value.utf16.count) ? value : fallback
    }

    private static func isTemplateId(_ value: String) -> Bool {
        guard (1...64).contains(value.utf8.count) else { return false }
        return value.utf8.allSatisfy { byte in
            (byte >= 0x30 && byte <= 0x39) || (byte >= 0x41 && byte <= 0x5A) || (byte >= 0x61 && byte <= 0x7A)
                || byte == 0x5F || byte == 0x2E || byte == 0x7E || byte == 0x2D
        }
    }

    /// Hosts allowed to serve an image over plain http: the local stub only.
    private static let plainHttpHosts: Set<String> = ["localhost", "127.0.0.1", "10.0.2.2"]

    static func isAllowedImageUrl(_ value: String) -> Bool {
        if value.isEmpty { return true }
        guard value.utf16.count <= 2048, let components = URLComponents(string: value),
            let scheme = components.scheme?.lowercased(), let host = components.host?.lowercased(), !host.isEmpty
        else { return false }
        switch scheme {
        case "https": return true
        case "http": return plainHttpHosts.contains(host)
        default: return false
        }
    }
}

extension OtpTemplate {
    /// The template of a `GetOtpTemplate` response as it came, unvalidated: call `sanitized()` before use.
    /// A button the response lacks becomes empty, so `sanitized()` replaces its colour and text.
    init(response: Sinch_Push_Sdk_V1beta1_GetOtpTemplateResponse) {
        func button(_ source: Sinch_Push_Sdk_V1beta1_OtpButton) -> Button {
            Button(color: source.color, text: source.text, style: OtpButtonStyle(rawValue: source.style) ?? .filled)
        }
        self.init(
            templateId: response.templateID, version: response.version, backgroundColor: response.backgroundColor,
            title: response.title, subtitle: response.subtitle, imageUrl: response.imageURL,
            primaryButton: button(response.primaryButton), cancelButton: button(response.cancelButton))
    }
}

/// Colour helpers for the template. Pure; the UIKit conversion is below.
enum OtpColor {
    struct RGBA: Equatable, Sendable {
        let red: Double
        let green: Double
        let blue: Double
        let alpha: Double
    }

    /// `#RRGGBB` or `#RRGGBBAA` (any case) to components in 0...1; `nil` for anything else.
    static func parse(_ hex: String) -> RGBA? {
        let bytes = Array(hex.utf8)
        guard bytes.first == UInt8(ascii: "#"), bytes.count == 7 || bytes.count == 9 else { return nil }
        var values: [Double] = []
        var index = 1
        while index < bytes.count {
            guard let high = nibble(bytes[index]), let low = nibble(bytes[index + 1]) else { return nil }
            values.append(Double(high * 16 + low) / 255)
            index += 2
        }
        return RGBA(red: values[0], green: values[1], blue: values[2], alpha: values.count == 4 ? values[3] : 1)
    }

    /// Whether text on `hex` should be black: the WCAG relative luminance of the colour is above 0.5.
    /// An invalid colour counts as the (white) default background.
    static func prefersDarkText(onHex hex: String) -> Bool {
        guard let color = parse(hex) else { return true }
        func linear(_ channel: Double) -> Double {
            channel <= 0.03928 ? channel / 12.92 : pow((channel + 0.055) / 1.055, 2.4)
        }
        let luminance = 0.2126 * linear(color.red) + 0.7152 * linear(color.green) + 0.0722 * linear(color.blue)
        return luminance > 0.5
    }

    private static func nibble(_ byte: UInt8) -> Int? {
        switch byte {
        case 0x30...0x39: Int(byte) - 0x30
        case 0x41...0x46: Int(byte) - 0x41 + 10
        case 0x61...0x66: Int(byte) - 0x61 + 10
        default: nil
        }
    }
}

#if canImport(UIKit)
extension UIColor {
    /// `nil` when `otpHex` is not `#RRGGBB` or `#RRGGBBAA`.
    convenience init?(otpHex: String) {
        guard let color = OtpColor.parse(otpHex) else { return nil }
        self.init(red: color.red, green: color.green, blue: color.blue, alpha: color.alpha)
    }
}
#endif
