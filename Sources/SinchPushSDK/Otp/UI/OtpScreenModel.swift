import Foundation
import UIKit

/// Everything the OTP screen draws, derived from the template, the request and the clock. Pure, so the colour,
/// grouping and countdown rules are tested without a view (same rules as the React Native `otpViewModel.ts`).
struct OtpScreenModel {
    struct Button: Equatable {
        let text: String
        let style: OtpButtonStyle
        /// `filled` only.
        let fill: OtpRGB?
        /// `outlined` only.
        let border: OtpRGB?
        let label: OtpRGB
    }

    let mode: OtpMode
    let background: OtpRGB
    /// The background is dark: light ink, light status bar.
    let isDark: Bool
    let text: OtpRGB
    let secondaryText: OtpRGB
    let title: String
    /// `nil` when the template has none.
    let subtitle: String?
    /// Remote media is optional and HTTPS only.
    let imageURL: URL?
    let logoURL: URL?
    /// The bundled logo of an offline preview.
    let hostLogo: UIImage?
    /// Code mode only.
    let code: OtpCodeText?
    let expiresAt: Date
    let primary: Button
    let cancel: Button

    init(content: OtpScreenContent) {
        let template = content.template
        let request = content.request
        // The screen is opaque (D18): an alpha in the background colour is dropped.
        let background = (OtpRGB(hex: template.backgroundColor) ?? .white).opaque
        let ink = OtpRGB.ink(on: background)
        self.mode = request.mode
        self.background = background
        self.isDark = ink == .white
        self.text = ink
        self.secondaryText = OtpRGB.secondaryInk(on: background, ink: ink)
        let title = template.title.trimmingCharacters(in: .whitespacesAndNewlines)
        self.title = title.isEmpty ? OtpTemplate.builtInDefault.title : title
        let subtitle = template.subtitle.trimmingCharacters(in: .whitespacesAndNewlines)
        self.subtitle = subtitle.isEmpty ? nil : subtitle
        self.hostLogo = content.hostLogo
        self.imageURL = OtpAppearance.mediaURL(template.imageUrl)
        self.logoURL = content.hostLogo == nil ? content.logoURL : nil
        if request.mode == .code, let code = request.code, !code.isEmpty {
            self.code = OtpCodeText(code)
        } else {
            self.code = nil
        }
        self.expiresAt = request.expiresAt
        self.primary = Self.button(
            template.primaryButton, fallbackText: InAppBundle.localized(request.mode == .code ? "Done" : "Approve"),
            background: background, ink: ink)
        self.cancel = Self.button(template.cancelButton, fallbackText: InAppBundle.localized("Cancel"), background: background, ink: ink)
    }

    /// Filled: the button colour is the fill, the label is the ink with the higher contrast on it. Outlined and
    /// text: the button colour is the label (and border) when it reaches 4.5:1 on the background.
    private static func button(
        _ button: OtpTemplate.Button, fallbackText: String, background: OtpRGB, ink: OtpRGB
    ) -> Button {
        let trimmed = button.text.trimmingCharacters(in: .whitespacesAndNewlines)
        let text = trimmed.isEmpty ? fallbackText : trimmed
        let color = OtpRGB(hex: button.color) ?? ink
        let effective = color.composited(over: background)
        switch button.style {
        case .filled:
            return Button(text: text, style: .filled, fill: color, border: nil, label: .ink(on: effective))
        case .outlined, .text:
            let label = effective.contrast(with: background) >= 4.5 ? color : ink
            return Button(
                text: text, style: button.style, fill: nil, border: button.style == .outlined ? label : nil,
                label: label)
        }
    }
}

// MARK: - Code

/// An OTP code split into visual groups: 4-5 digits stay whole, 6 → 3+3, 8 → 4+4, other lengths in threes with a
/// trailing four (7 → 3+4, 10 → 3+3+4). Anything that is not all digits is one group, untouched.
struct OtpCodeText: Equatable {
    /// The digits as received; what a copy gives.
    let raw: String
    let groups: [String]

    init(_ code: String) {
        raw = code.trimmingCharacters(in: .whitespacesAndNewlines)
        groups = Self.group(raw)
    }

    /// Digits read one by one: `Code, 4 8 2 9 1 3`.
    var accessibilityLabel: String { "Code, " + raw.map(String.init).joined(separator: " ") }

    static func group(_ code: String) -> [String] {
        let count = code.count
        guard count > 5, count <= 12, code.allSatisfy(\.isASCIIDigit) else { return [code] }
        let chars = Array(code)
        if count == 8 { return [String(chars[0..<4]), String(chars[4...])] }
        let lastSize = count % 3 == 0 ? 3 : 4
        var groups: [String] = []
        var index = 0
        while count - index > lastSize {
            groups.append(String(chars[index..<index + 3]))
            index += 3
        }
        groups.append(String(chars[index...]))
        return groups
    }
}

private extension Character {
    var isASCIIDigit: Bool { isASCII && isNumber }
}

// MARK: - Countdown

/// "Expires in m:ss", rounded up, so `0:00` shows only once the request has expired.
struct OtpCountdown: Equatable {
    let remainingSeconds: Int

    init(expiresAt: Date, now: Date) {
        remainingSeconds = max(0, Int(ceil(expiresAt.timeIntervalSince(now))))
    }

    var text: String {
        String(format: "Expires in %d:%02d", remainingSeconds / 60, remainingSeconds % 60)
    }

    /// `Expires in 4 minutes 52 seconds`.
    var accessibilityLabel: String {
        let minutes = remainingSeconds / 60
        let seconds = remainingSeconds % 60
        var parts: [String] = []
        if minutes > 0 { parts.append("\(minutes) \(minutes == 1 ? "minute" : "minutes")") }
        if seconds > 0 || minutes == 0 { parts.append("\(seconds) \(seconds == 1 ? "second" : "seconds")") }
        return "Expires in " + parts.joined(separator: " ")
    }
}

// MARK: - Colour

/// An sRGB colour in 0...1 with WCAG luminance and contrast. Text colours are derived, never configured (D7): the
/// ink is the one of `#111418` / white with the higher WCAG contrast on the surface, which is the luminance rule of
/// the mockups (dark text on orange) and of the React Native screen.
struct OtpRGB: Equatable {
    var red: Double
    var green: Double
    var blue: Double
    var alpha: Double = 1

    /// The mockups' dark ink.
    static let darkInk = OtpRGB(red: 17 / 255, green: 20 / 255, blue: 24 / 255)
    static let white = OtpRGB(red: 1, green: 1, blue: 1)
    static let black = OtpRGB(red: 0, green: 0, blue: 0)

    init(red: Double, green: Double, blue: Double, alpha: Double = 1) {
        self.red = red
        self.green = green
        self.blue = blue
        self.alpha = alpha
    }

    init?(hex: String) {
        guard let parsed = OtpColor.parse(hex) else { return nil }
        self.init(red: parsed.red, green: parsed.green, blue: parsed.blue, alpha: parsed.alpha)
    }

    var opaque: OtpRGB { OtpRGB(red: red, green: green, blue: blue) }

    var uiColor: UIColor { UIColor(red: red, green: green, blue: blue, alpha: alpha) }

    /// `self` painted over an opaque `bottom`.
    func composited(over bottom: OtpRGB) -> OtpRGB {
        func mix(_ top: Double, _ under: Double) -> Double { top * alpha + under * (1 - alpha) }
        return OtpRGB(red: mix(red, bottom.red), green: mix(green, bottom.green), blue: mix(blue, bottom.blue))
    }

    /// WCAG 2.x relative luminance, 0 (black) ... 1 (white).
    var luminance: Double {
        func linear(_ channel: Double) -> Double {
            channel <= 0.04045 ? channel / 12.92 : pow((channel + 0.055) / 1.055, 2.4)
        }
        return 0.2126 * linear(red) + 0.7152 * linear(green) + 0.0722 * linear(blue)
    }

    /// WCAG contrast ratio, 1...21.
    func contrast(with other: OtpRGB) -> Double {
        let lighter = max(luminance, other.luminance)
        let darker = min(luminance, other.luminance)
        return (lighter + 0.05) / (darker + 0.05)
    }

    /// The ink with the higher contrast on an opaque `surface`; pure black on mid greys where neither reaches 4.5:1.
    static func ink(on surface: OtpRGB) -> OtpRGB {
        let dark = darkInk.contrast(with: surface)
        let light = white.contrast(with: surface)
        let best = light > dark ? white : darkInk
        if max(dark, light) >= 4.5 { return best }
        return black.contrast(with: surface) > max(dark, light) ? black : best
    }

    /// Secondary ink: the primary ink faded into the background (so it carries the background's hue, never a flat
    /// grey), at the faintest share from 68 % up that still reaches 4.5:1.
    static func secondaryInk(on surface: OtpRGB, ink: OtpRGB) -> OtpRGB {
        var share = 0.68
        while share < 0.995 {
            var faded = ink
            faded.alpha = share
            let mixed = faded.composited(over: surface)
            if mixed.contrast(with: surface) >= 4.5 { return mixed }
            share += 0.02
        }
        return ink
    }
}
