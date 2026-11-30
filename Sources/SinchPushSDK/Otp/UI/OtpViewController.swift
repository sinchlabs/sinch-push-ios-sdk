import UIKit
import UniformTypeIdentifiers

/// The SDK-owned full-screen OTP screen (CONTRACT D18, part 3 §3.3). Opaque, styled by the template, answered only
/// with its two buttons: no swipe-dismiss, no outside tap. It never dismisses itself; the presenter does, after the
/// coordinator handled the action (or the expiry).
@MainActor
final class OtpViewController: UIViewController {
    /// Loads the template image; calls back with `nil` on failure. The screen never waits for it.
    typealias ImageLoader = @MainActor (URL, @escaping @MainActor (UIImage?) -> Void) -> Task<Void, Never>?

    let model: OtpScreenModel
    private let now: OtpNow
    private let loadImage: ImageLoader
    private let onAction: @MainActor (OtpUserAction) -> Void
    /// Set by the first button tap; later taps do nothing.
    private(set) var hasAnswered = false
    private var countdownTimer: Timer?
    private var logoLoad: Task<Void, Never>?
    private var imageLoad: Task<Void, Never>?
    let notificationCenter: NotificationCenter
    let isScreenCaptured: (@MainActor () -> Bool)?
    /// True while the code shows bullets because the screen is recorded or mirrored (D31).
    var isCodeHidden = false
    /// Where the content sits: the secure container, or `view` itself when the lookup failed.
    var contentHost: UIView?
    var isContentSecured = false

    let scrollView = UIScrollView()
    let contentStack = UIStackView()
    let logoHolder = UIView()
    let logoView = UIImageView()
    let imageHolder = UIView()
    let imageView = UIImageView()
    let titleLabel = UILabel()
    let subtitleLabel = UILabel()
    let codeLabel = UILabel()
    let countdownHolder = UIView()
    let countdownLabel = UILabel()
    let countdownIcon = UIImageView()
    let buttonStack = UIStackView()
    private(set) var primaryButton = OtpCapsuleButton()
    private(set) var cancelButton = OtpCapsuleButton()
    /// The 24 pt inset, at most 480 pt wide, centred column everything sits in.
    let column = UILayoutGuide()

    init(
        content: OtpScreenContent, now: @escaping OtpNow = Date.init, loadImage: @escaping ImageLoader,
        notificationCenter: NotificationCenter = .default, isScreenCaptured: (@MainActor () -> Bool)? = nil,
        onAction: @escaping @MainActor (OtpUserAction) -> Void
    ) {
        self.model = OtpScreenModel(content: content)
        self.now = now
        self.loadImage = loadImage
        self.notificationCenter = notificationCenter
        self.isScreenCaptured = isScreenCaptured
        self.onAction = onAction
        super.init(nibName: nil, bundle: nil)
        modalPresentationStyle = .fullScreen
        isModalInPresentation = true
        // System parts the screen does not draw (edit menu, scroll indicator) follow the template's background.
        overrideUserInterfaceStyle = model.isDark ? .dark : .light
    }

    @available(*, unavailable)
    required init?(coder: NSCoder) {
        fatalError()
    }

    override var preferredStatusBarStyle: UIStatusBarStyle { model.isDark ? .lightContent : .darkContent }

    /// Called when the screen has finished appearing (`viewDidAppear`). The SwiftUI cover uses it to know that the
    /// presentation completed.
    var onDidAppear: (@MainActor () -> Void)?

    /// Set when SwiftUI hosts the screen as a child of its cover. The cover's hosting controller decides the status bar
    /// style, not this child, so the template's style is put on the top controller of the cover (only that one, never
    /// the host app's scene or window) and taken off again when the screen leaves.
    var stylesHostingAncestor = false
    private weak var styledAncestor: UIViewController?

    override func didMove(toParent parent: UIViewController?) {
        super.didMove(toParent: parent)
        guard stylesHostingAncestor else { return }
        if var top = parent {
            while let next = top.parent { top = next }
            top.overrideUserInterfaceStyle = overrideUserInterfaceStyle
            styledAncestor = top
        } else {
            styledAncestor?.overrideUserInterfaceStyle = .unspecified
            styledAncestor = nil
        }
    }

    override func viewDidLoad() {
        super.viewDidLoad()
        view.backgroundColor = model.background.uiColor
        view.accessibilityViewIsModal = true
        buildContent()
        buildButtons()
        installSecureHost()
        layout()
        observePrivacyEvents()
        if !isRetired {
            logoLoad = startImageLoad(model.logoURL, in: logoView, holder: logoHolder)
            imageLoad = startImageLoad(model.imageURL, in: imageView, holder: imageHolder)
        }
        refreshCountdown()
        if isRetired { clearContent() }
    }

    override func viewWillAppear(_ animated: Bool) {
        super.viewWillAppear(animated)
        guard !isRetired else { return }
        startCountdown()
    }

    override func viewIsAppearing(_ animated: Bool) {
        super.viewIsAppearing(animated)
        // In the window by now, so a capture that is already running hides the code before the slide-up shows it.
        refreshCaptureState()
    }

    override func viewDidAppear(_ animated: Bool) {
        super.viewDidAppear(animated)
        guard !isRetired else { return }
        onDidAppear?()
        // At large text sizes the content can run under the buttons: show that it scrolls.
        if scrollView.contentSize.height > scrollView.bounds.height + 1 { scrollView.flashScrollIndicators() }
    }

    override func viewDidDisappear(_ animated: Bool) {
        super.viewDidDisappear(animated)
        countdownTimer?.invalidate()
        countdownTimer = nil
    }

    // MARK: Retiring

    /// True once the presenter let go of this screen's request. A retired screen shows and answers nothing.
    private(set) var isRetired = false

    /// Takes everything off the screen at once (no animation, no wait for SwiftUI): the code, the buttons and the
    /// secure content go, and an empty page in the template's colour stays until its cover closes. Idempotent; a
    /// screen retired before its view loads is cleared as soon as it loads.
    func retire() {
        guard !isRetired else { return }
        isRetired = true
        hasAnswered = true
        logoLoad?.cancel()
        logoLoad = nil
        imageLoad?.cancel()
        imageLoad = nil
        if isViewLoaded { clearContent() }
    }

    private func clearContent() {
        countdownTimer?.invalidate()
        countdownTimer = nil
        codeLabel.interactions.compactMap({ $0 as? UIEditMenuInteraction }).forEach { $0.dismissMenu() }
        codeLabel.attributedText = nil
        codeLabel.text = nil
        codeLabel.accessibilityLabel = nil
        codeLabel.accessibilityCustomActions = nil
        view.subviews.forEach { $0.removeFromSuperview() }
        contentHost = nil
    }

    // MARK: Countdown

    /// Redraws "Expires in m:ss" from the injected clock. At zero it stays at `0:00`; the coordinator dismisses.
    func refreshCountdown() {
        let countdown = OtpCountdown(expiresAt: model.expiresAt, now: now())
        if countdownLabel.text != countdown.text {
            countdownLabel.text = countdown.text
            countdownHolder.accessibilityLabel = countdown.accessibilityLabel
        }
        if countdown.remainingSeconds == 0 {
            countdownTimer?.invalidate()
            countdownTimer = nil
        }
    }

    private func startCountdown() {
        guard countdownTimer == nil else { return }
        refreshCountdown()
        // A quarter-second tick keeps the second boundary within 250 ms of the clock; the label only changes once
        // a second.
        let timer = Timer(timeInterval: 0.25, repeats: true) { [weak self] timer in
            guard let self else { return timer.invalidate() }
            MainActor.assumeIsolated { self.refreshCountdown() }
        }
        timer.tolerance = 0.05
        RunLoop.main.add(timer, forMode: .common)
        countdownTimer = timer
    }

    // MARK: Actions

    fileprivate func answer(_ action: OtpUserAction) {
        guard !hasAnswered else { return }
        hasAnswered = true
        primaryButton.isUserInteractionEnabled = false
        cancelButton.isUserInteractionEnabled = false
        onAction(action)
    }

    // MARK: Image

    private func startImageLoad(_ url: URL?, in imageView: UIImageView, holder: UIView) -> Task<Void, Never>? {
        guard let url else { return nil }
        return loadImage(url) { [weak self, weak imageView, weak holder] image in
            guard let self, !self.isRetired, let imageView, let holder else { return }
            imageView.image = image
            let duration = UIAccessibility.isReduceMotionEnabled ? 0 : 0.25
            UIView.animate(withDuration: duration, delay: 0, options: [.curveEaseOut, .allowUserInteraction]) {
                holder.isHidden = image == nil
                imageView.alpha = image == nil ? 0 : 1
                self.contentStack.layoutIfNeeded()
            }
        }
    }
}

// MARK: - Content

extension OtpViewController {
    static let imageSide: CGFloat = 80
    /// The slot of a host logo: as tall as the image slot, wide enough for a wordmark (a square logo sits centred).
    static let logoWidth: CGFloat = 200

    private func buildContent() {
        contentStack.axis = .vertical
        contentStack.alignment = .fill

        configureMedia(logoView, holder: logoHolder, width: Self.logoWidth, identifier: "otp-logo",
                       bundled: model.hostLogo, pending: model.logoURL != nil)
        configureMedia(imageView, holder: imageHolder, width: Self.imageSide, identifier: "otp-image",
                       bundled: nil, pending: model.imageURL != nil)

        style(titleLabel, font: OtpFonts.title, color: model.text, identifier: "otp-title")
        titleLabel.text = model.title
        titleLabel.accessibilityTraits = .header

        style(subtitleLabel, font: OtpFonts.subtitle, color: model.secondaryText, identifier: "otp-subtitle")
        subtitleLabel.text = model.subtitle
        subtitleLabel.isHidden = model.subtitle == nil

        buildCode()
        buildCountdown()

        [logoHolder, imageHolder, titleLabel, subtitleLabel, codeLabel, countdownHolder].forEach(contentStack.addArrangedSubview)
        contentStack.setCustomSpacing(24, after: logoHolder)
        contentStack.setCustomSpacing(24, after: imageHolder)
        contentStack.setCustomSpacing(8, after: titleLabel)
        contentStack.setCustomSpacing(model.code == nil ? 24 : 40, after: subtitleLabel)
        contentStack.setCustomSpacing(12, after: codeLabel)
        if model.subtitle == nil { contentStack.setCustomSpacing(model.code == nil ? 24 : 40, after: titleLabel) }
    }

    private func configureMedia(_ imageView: UIImageView, holder: UIView, width: CGFloat, identifier: String,
                                bundled: UIImage?, pending: Bool) {
        imageView.contentMode = .scaleAspectFit
        imageView.image = bundled
        imageView.alpha = bundled == nil ? 0 : 1
        imageView.accessibilityIdentifier = identifier
        imageView.isAccessibilityElement = false
        imageView.accessibilityIgnoresInvertColors = true
        holder.isHidden = bundled == nil && !pending
        holder.addSubview(imageView)
        imageView.translatesAutoresizingMaskIntoConstraints = false
        let height = imageView.heightAnchor.constraint(equalToConstant: Self.imageSide)
        height.priority = .defaultHigh // A hidden stack slot must collapse to zero.
        NSLayoutConstraint.activate([
            imageView.topAnchor.constraint(equalTo: holder.topAnchor),
            imageView.bottomAnchor.constraint(equalTo: holder.bottomAnchor),
            imageView.centerXAnchor.constraint(equalTo: holder.centerXAnchor),
            imageView.widthAnchor.constraint(equalToConstant: width),
            height
        ])
    }

    private func style(_ label: UILabel, font: UIFont, color: OtpRGB, identifier: String) {
        label.font = font
        label.adjustsFontForContentSizeCategory = true
        label.textColor = color.uiColor
        label.textAlignment = .center
        label.numberOfLines = 0
        label.accessibilityIdentifier = identifier
    }

    private func buildCode() {
        codeLabel.accessibilityIdentifier = "otp-code"
        guard let code = model.code else {
            codeLabel.isHidden = true
            return
        }
        codeLabel.attributedText = Self.codeText(code, color: model.text)
        codeLabel.textAlignment = .center
        codeLabel.numberOfLines = 1
        codeLabel.adjustsFontForContentSizeCategory = true
        codeLabel.adjustsFontSizeToFitWidth = true
        codeLabel.minimumScaleFactor = 0.5
        codeLabel.isAccessibilityElement = true
        codeLabel.accessibilityLabel = code.accessibilityLabel
        codeLabel.accessibilityHint = "Double tap and hold to copy."
        codeLabel.accessibilityTraits = .staticText
        codeLabel.accessibilityCustomActions = [
            UIAccessibilityCustomAction(name: "Copy code") { [weak self] _ in
                self?.copyCode()
                return true
            }
        ]
        installCopyMenu()
    }

    /// The groups are spaced by extra kerning after each group's last digit, not by a space character, so a copy
    /// gives the bare digits the website expects.
    static func codeText(_ code: OtpCodeText, color: OtpRGB) -> NSAttributedString {
        let text = NSMutableAttributedString(
            string: code.raw,
            attributes: [.font: OtpFonts.code, .foregroundColor: color.uiColor, .kern: 1.5])
        var offset = 0
        for group in code.groups.dropLast() {
            offset += group.count
            text.addAttribute(.kern, value: 14, range: NSRange(location: offset - 1, length: 1))
        }
        return text
    }

    private func buildCountdown() {
        countdownIcon.image = UIImage(systemName: "clock")
        countdownIcon.preferredSymbolConfiguration = UIImage.SymbolConfiguration(textStyle: .subheadline, scale: .medium)
        countdownIcon.tintColor = model.secondaryText.uiColor
        countdownIcon.setContentHuggingPriority(.required, for: .horizontal)

        countdownLabel.font = OtpFonts.countdown
        countdownLabel.adjustsFontForContentSizeCategory = true
        countdownLabel.textColor = model.secondaryText.uiColor
        countdownLabel.numberOfLines = 0

        let row = UIStackView(arrangedSubviews: [countdownIcon, countdownLabel])
        row.axis = .horizontal
        row.alignment = .center
        row.spacing = 6
        countdownHolder.addSubview(row)
        row.translatesAutoresizingMaskIntoConstraints = false
        NSLayoutConstraint.activate([
            row.topAnchor.constraint(equalTo: countdownHolder.topAnchor),
            row.bottomAnchor.constraint(equalTo: countdownHolder.bottomAnchor),
            row.centerXAnchor.constraint(equalTo: countdownHolder.centerXAnchor),
            row.leadingAnchor.constraint(greaterThanOrEqualTo: countdownHolder.leadingAnchor),
            row.trailingAnchor.constraint(lessThanOrEqualTo: countdownHolder.trailingAnchor)
        ])
        countdownHolder.isAccessibilityElement = true
        countdownHolder.accessibilityTraits = [.staticText, .updatesFrequently]
        countdownHolder.accessibilityIdentifier = "otp-countdown"
    }

    private func buildButtons() {
        primaryButton = OtpButtonFactory.make(model.primary, identifier: "otp-primary")
        cancelButton = OtpButtonFactory.make(model.cancel, identifier: "otp-cancel")
        primaryButton.addAction(UIAction { [weak self] _ in self?.answer(.primary) }, for: .touchUpInside)
        cancelButton.addAction(UIAction { [weak self] _ in self?.answer(.cancel) }, for: .touchUpInside)
        buttonStack.axis = .vertical
        buttonStack.alignment = .fill
        buttonStack.spacing = 12
        buttonStack.addArrangedSubview(primaryButton)
        buttonStack.addArrangedSubview(cancelButton)
    }

    // MARK: Layout

    private func layout() {
        let safe = view.safeAreaLayoutGuide
        view.addLayoutGuide(column)
        scrollView.alwaysBounceVertical = false
        scrollView.showsVerticalScrollIndicator = true
        scrollView.contentInsetAdjustmentBehavior = .never
        let host: UIView = contentHost ?? view
        [scrollView, buttonStack].forEach {
            $0.translatesAutoresizingMaskIntoConstraints = false
            host.addSubview($0)
        }
        // Spacers above and below the content put it at the upper optical centre of the free space (a sixth of
        // the slack above, the rest below); when the content is taller than the space they shrink and it scrolls.
        let topSpacer = UILayoutGuide()
        let bottomSpacer = UILayoutGuide()
        let content = scrollView.contentLayoutGuide
        let frame = scrollView.frameLayoutGuide
        [topSpacer, bottomSpacer].forEach(scrollView.addLayoutGuide)
        contentStack.translatesAutoresizingMaskIntoConstraints = false
        scrollView.addSubview(contentStack)

        let fullWidth = column.widthAnchor.constraint(equalTo: safe.widthAnchor, constant: -48)
        fullWidth.priority = .defaultHigh
        let fillsFrame = content.heightAnchor.constraint(equalTo: frame.heightAnchor)
        fillsFrame.priority = .defaultLow
        let opticalCentre = topSpacer.heightAnchor.constraint(equalTo: bottomSpacer.heightAnchor, multiplier: 0.2)
        opticalCentre.priority = .defaultHigh
        // At least 8 pt above the home indicator, at least 20 pt above a screen edge without one.
        let buttonsBottom = buttonStack.bottomAnchor.constraint(equalTo: safe.bottomAnchor, constant: -8)
        buttonsBottom.priority = .defaultHigh

        NSLayoutConstraint.activate([
            column.topAnchor.constraint(equalTo: safe.topAnchor),
            column.bottomAnchor.constraint(equalTo: safe.bottomAnchor),
            column.centerXAnchor.constraint(equalTo: safe.centerXAnchor),
            column.widthAnchor.constraint(lessThanOrEqualToConstant: 480),
            column.leadingAnchor.constraint(greaterThanOrEqualTo: safe.leadingAnchor, constant: 24),
            fullWidth,

            scrollView.topAnchor.constraint(equalTo: safe.topAnchor),
            scrollView.leadingAnchor.constraint(equalTo: view.leadingAnchor),
            scrollView.trailingAnchor.constraint(equalTo: view.trailingAnchor),
            scrollView.bottomAnchor.constraint(equalTo: buttonStack.topAnchor, constant: -12),
            content.widthAnchor.constraint(equalTo: frame.widthAnchor),
            content.heightAnchor.constraint(greaterThanOrEqualTo: frame.heightAnchor),
            fillsFrame,

            topSpacer.topAnchor.constraint(equalTo: content.topAnchor),
            topSpacer.heightAnchor.constraint(greaterThanOrEqualToConstant: 24),
            contentStack.topAnchor.constraint(equalTo: topSpacer.bottomAnchor),
            bottomSpacer.topAnchor.constraint(equalTo: contentStack.bottomAnchor),
            bottomSpacer.heightAnchor.constraint(greaterThanOrEqualToConstant: 24),
            bottomSpacer.bottomAnchor.constraint(equalTo: content.bottomAnchor),
            opticalCentre,
            contentStack.leadingAnchor.constraint(equalTo: column.leadingAnchor),
            contentStack.trailingAnchor.constraint(equalTo: column.trailingAnchor),

            buttonStack.leadingAnchor.constraint(equalTo: column.leadingAnchor),
            buttonStack.trailingAnchor.constraint(equalTo: column.trailingAnchor),
            buttonStack.bottomAnchor.constraint(lessThanOrEqualTo: safe.bottomAnchor, constant: -8),
            buttonStack.bottomAnchor.constraint(lessThanOrEqualTo: view.bottomAnchor, constant: -20),
            buttonsBottom
        ])
    }
}

// MARK: - Copy

extension OtpViewController: @preconcurrency UIEditMenuInteractionDelegate {
    private func installCopyMenu() {
        codeLabel.isUserInteractionEnabled = true
        let menu = UIEditMenuInteraction(delegate: self)
        codeLabel.addInteraction(menu)
        let press = UILongPressGestureRecognizer(target: self, action: #selector(codeLongPressed(_:)))
        codeLabel.addGestureRecognizer(press)
    }

    @objc private func codeLongPressed(_ gesture: UILongPressGestureRecognizer) {
        guard gesture.state == .began,
            let menu = codeLabel.interactions.compactMap({ $0 as? UIEditMenuInteraction }).first
        else { return }
        let point = CGPoint(x: codeLabel.bounds.midX, y: codeLabel.bounds.minY)
        menu.presentEditMenu(with: UIEditMenuConfiguration(identifier: nil, sourcePoint: point))
    }

    func editMenuInteraction(
        _ interaction: UIEditMenuInteraction, menuFor configuration: UIEditMenuConfiguration,
        suggestedActions: [UIMenuElement]
    ) -> UIMenu? {
        UIMenu(children: [
            UIAction(title: "Copy", image: UIImage(systemName: "doc.on.doc")) { [weak self] _ in self?.copyCode() }
        ])
    }

    /// Copies the bare digits, local to this device and only until the request expires.
    func copyCode() {
        guard !isRetired, let code = model.code, !isCodeHidden else { return }
        UIPasteboard.general.setItems(
            [[UTType.utf8PlainText.identifier: code.raw]],
            options: [.localOnly: true, .expirationDate: model.expiresAt])
        UINotificationFeedbackGenerator().notificationOccurred(.success)
        UIAccessibility.post(notification: .announcement, argument: "Code copied")
        UIView.animate(withDuration: 0.12, delay: 0, options: [.curveEaseOut]) {
            self.codeLabel.alpha = 0.4
        } completion: { _ in
            UIView.animate(withDuration: 0.3, delay: 0, options: [.curveEaseOut]) { self.codeLabel.alpha = 1 }
        }
    }
}

// MARK: - Fonts and buttons

/// SF Pro at the iOS text styles, scaled with Dynamic Type.
enum OtpFonts {
    static var title: UIFont {
        UIFontMetrics(forTextStyle: .title1).scaledFont(for: .systemFont(ofSize: 28, weight: .bold))
    }
    static var subtitle: UIFont { .preferredFont(forTextStyle: .body) }
    static var code: UIFont {
        UIFontMetrics(forTextStyle: .largeTitle)
            .scaledFont(for: .monospacedDigitSystemFont(ofSize: 44, weight: .semibold), maximumPointSize: 64)
    }
    static var countdown: UIFont {
        UIFontMetrics(forTextStyle: .subheadline).scaledFont(for: .monospacedDigitSystemFont(ofSize: 15, weight: .regular))
    }
    /// Capped at 28 pt so two buttons still fit above the content at the largest accessibility sizes.
    static func button(compatibleWith traits: UITraitCollection) -> UIFont {
        UIFontMetrics(forTextStyle: .headline)
            .scaledFont(for: .systemFont(ofSize: 17, weight: .semibold), maximumPointSize: 28, compatibleWith: traits)
    }
}

/// Template button styles as native capsule buttons: `filled` like `.borderedProminent`, `outlined` like `.bordered`
/// with a stroke in the button colour, `text` like `.borderless`.
enum OtpButtonFactory {
    static let height: CGFloat = 50
    static let outlineWidth: CGFloat = 1.5

    @MainActor
    static func make(_ look: OtpScreenModel.Button, identifier: String) -> OtpCapsuleButton {
        var config: UIButton.Configuration = look.style == .filled ? .filled() : .plain()
        config.baseBackgroundColor = look.fill?.uiColor
        config.baseForegroundColor = look.label.uiColor
        config.cornerStyle = .capsule
        config.title = look.text
        config.titleAlignment = .center
        config.contentInsets = NSDirectionalEdgeInsets(top: 12, leading: 20, bottom: 12, trailing: 20)
        let button = OtpCapsuleButton(configuration: config)
        // Runs on every state and trait change, so the title follows Dynamic Type like the labels do.
        button.configurationUpdateHandler = { button in
            guard var config = button.configuration else { return }
            let font = OtpFonts.button(compatibleWith: button.traitCollection)
            config.titleTextAttributesTransformer = UIConfigurationTextAttributesTransformer { incoming in
                var outgoing = incoming
                outgoing.font = font
                return outgoing
            }
            button.configuration = config
        }
        button.outlineColor = look.border?.uiColor
        button.accessibilityIdentifier = identifier
        button.accessibilityLabel = look.text
        button.translatesAutoresizingMaskIntoConstraints = false
        button.heightAnchor.constraint(greaterThanOrEqualToConstant: height).isActive = true
        return button
    }
}

/// A configuration button that draws the `outlined` stroke on its own layer, as a true capsule at any height
/// (Dynamic Type can make the button taller), fading with the label while pressed.
final class OtpCapsuleButton: UIButton {
    var outlineColor: UIColor? {
        didSet { setNeedsLayout() }
    }

    override var isHighlighted: Bool {
        didSet { setNeedsLayout() }
    }

    override func layoutSubviews() {
        super.layoutSubviews()
        guard let outlineColor else {
            layer.borderWidth = 0
            return
        }
        layer.cornerRadius = bounds.height / 2
        layer.cornerCurve = .circular
        layer.borderWidth = OtpButtonFactory.outlineWidth
        layer.borderColor = outlineColor.withAlphaComponent(isHighlighted ? 0.45 : 1).cgColor
    }
}
