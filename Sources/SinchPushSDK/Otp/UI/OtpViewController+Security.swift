import UIKit

// MARK: - Screen security (D31)

extension OtpViewController {
    static let hiddenCodeAccessibilityLabel = "Code hidden while the screen is shared or recorded"

    /// Puts the content into the secure container, or into a plain view when UIKit no longer offers one.
    func installSecureHost() {
        let secure = OtpSecureContainer.make()
        isContentSecured = secure != nil
        if secure == nil { Logger.warning("OTP screen: secure layer unavailable, the screen is not capture-protected") }
        let host = secure ?? UIView()
        host.translatesAutoresizingMaskIntoConstraints = false
        view.addSubview(host)
        NSLayoutConstraint.activate([
            host.topAnchor.constraint(equalTo: view.topAnchor),
            host.bottomAnchor.constraint(equalTo: view.bottomAnchor),
            host.leadingAnchor.constraint(equalTo: view.leadingAnchor),
            host.trailingAnchor.constraint(equalTo: view.trailingAnchor)
        ])
        contentHost = host
    }

    func observePrivacyEvents() {
        notificationCenter.addObserver(
            self, selector: #selector(captureChanged), name: UIScreen.capturedDidChangeNotification, object: nil)
        notificationCenter.addObserver(
            self, selector: #selector(coverScreen), name: UIApplication.willResignActiveNotification, object: nil)
        notificationCenter.addObserver(
            self, selector: #selector(uncoverScreen), name: UIApplication.didBecomeActiveNotification, object: nil)
    }

    @objc func captureChanged() { refreshCaptureState() }

    func refreshCaptureState() {
        let captured = isScreenCaptured?() ?? (view.window?.windowScene?.screen.isCaptured ?? false)
        setCodeHidden(captured)
    }

    func setCodeHidden(_ hidden: Bool) {
        guard !isRetired, hidden != isCodeHidden, let code = model.code else { return }
        isCodeHidden = hidden
        if hidden {
            // One bullet per UTF-16 unit keeps the digits' kerning, so the group spacing stays.
            let masked = NSMutableAttributedString(attributedString: Self.codeText(code, color: model.text))
            for index in 0..<masked.length { masked.replaceCharacters(in: NSRange(location: index, length: 1), with: "\u{2022}") }
            codeLabel.attributedText = masked
            codeLabel.accessibilityLabel = Self.hiddenCodeAccessibilityLabel
            codeLabel.accessibilityHint = nil
        } else {
            codeLabel.attributedText = Self.codeText(code, color: model.text)
            codeLabel.accessibilityLabel = code.accessibilityLabel
            codeLabel.accessibilityHint = "Double tap and hold to copy."
        }
    }

    /// An opaque cover over everything, so the app-switcher snapshot shows nothing of the screen.
    @objc func coverScreen() {
        guard !view.subviews.contains(where: { $0.accessibilityIdentifier == Self.coverIdentifier }) else { return }
        let cover = UIView()
        cover.backgroundColor = model.background.uiColor
        cover.accessibilityIdentifier = Self.coverIdentifier
        cover.translatesAutoresizingMaskIntoConstraints = false
        view.addSubview(cover)
        NSLayoutConstraint.activate([
            cover.topAnchor.constraint(equalTo: view.topAnchor),
            cover.bottomAnchor.constraint(equalTo: view.bottomAnchor),
            cover.leadingAnchor.constraint(equalTo: view.leadingAnchor),
            cover.trailingAnchor.constraint(equalTo: view.trailingAnchor)
        ])
    }

    @objc func uncoverScreen() {
        view.subviews.filter { $0.accessibilityIdentifier == Self.coverIdentifier }.forEach { $0.removeFromSuperview() }
    }

    static let coverIdentifier = "otp-privacy-cover"
}
