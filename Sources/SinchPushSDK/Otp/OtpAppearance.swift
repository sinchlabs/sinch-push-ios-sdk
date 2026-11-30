import Foundation

/// The host app's in-memory appearance for SDK-owned OTP screens.
public struct OtpAppearance: Sendable, Equatable {
    public struct Button: Sendable, Equatable {
        public let text: String?
        public let color: String?
        public let style: OtpButtonStyle?

        public init(text: String? = nil, color: String? = nil, style: OtpButtonStyle? = nil) {
            self.text = text
            self.color = color
            self.style = style
        }
    }

    public let logoUrl: String?
    public let title: String?
    public let description: String?
    public let imageUrl: String?
    public let backgroundColor: String?
    public let primaryButton: Button?
    public let cancelButton: Button?

    public init(logoUrl: String? = nil, title: String? = nil, description: String? = nil,
                imageUrl: String? = nil, backgroundColor: String? = nil,
                primaryButton: Button? = nil, cancelButton: Button? = nil) {
        self.logoUrl = logoUrl
        self.title = title
        self.description = description
        self.imageUrl = imageUrl
        self.backgroundColor = backgroundColor
        self.primaryButton = primaryButton
        self.cancelButton = cancelButton
    }

    /// Resolves each field once for the current screen. Empty description hides the subtitle.
    @MainActor
    func resolved(for mode: OtpMode) -> OtpTemplate {
        var result = OtpTemplate.builtInDefault
        result.title = Self.validText(title, limit: 120) ?? result.title
        result.subtitle = Self.validText(description, limit: 300, allowsBlank: true) ?? result.subtitle
        result.backgroundColor = Self.validColor(backgroundColor) ?? result.backgroundColor
        if let imageUrl, Self.mediaURL(imageUrl) != nil { result.imageUrl = imageUrl }
        result.primaryButton = Self.resolve(primaryButton, defaults: result.primaryButton,
                                            label: mode == .code ? "Done" : "Approve")
        result.cancelButton = Self.resolve(cancelButton, defaults: result.cancelButton, label: "Cancel")
        return result
    }

    private static func resolve(_ button: Button?, defaults: OtpTemplate.Button, label: String) -> OtpTemplate.Button {
        OtpTemplate.Button(color: validColor(button?.color) ?? defaults.color,
                           text: validText(button?.text, limit: 40) ?? InAppBundle.localized(label),
                           style: button?.style ?? defaults.style)
    }

    private static func validText(_ value: String?, limit: Int, allowsBlank: Bool = false) -> String? {
        guard let value, value.utf16.count <= limit else { return nil }
        let trimmed = value.trimmingCharacters(in: .whitespacesAndNewlines)
        return allowsBlank || !trimmed.isEmpty ? trimmed : nil
    }

    private static func validColor(_ value: String?) -> String? {
        guard let value, OtpColor.parse(value) != nil else { return nil }
        return value
    }

    static func mediaURL(_ value: String?) -> URL? {
        guard let value, value == value.trimmingCharacters(in: .whitespacesAndNewlines),
              value.utf16.count <= mediaURLLimit, let url = URLComponents(string: value)?.url,
              isHTTPSMediaURL(url) else { return nil }
        return url
    }

    private static let mediaURLLimit = 2_048

    static func isHTTPSMediaURL(_ url: URL) -> Bool {
        guard url.absoluteString.utf16.count <= mediaURLLimit,
              let parts = URLComponents(url: url, resolvingAgainstBaseURL: false),
              parts.scheme?.lowercased() == "https", let host = parts.host, !host.isEmpty,
              host.rangeOfCharacter(from: .whitespacesAndNewlines) == nil else { return false }
        return parts.user == nil && parts.password == nil
    }
}
