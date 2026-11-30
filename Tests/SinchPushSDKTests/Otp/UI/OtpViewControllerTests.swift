import UIKit
import XCTest
@testable import SinchPushSDK

/// A clock the tests move by hand.
@MainActor
private final class OtpScreenTestClock {
    var now: Date

    init(_ now: Date) { self.now = now }
}

@MainActor
final class OtpViewControllerTests: XCTestCase {
    private let start = Date(timeIntervalSince1970: 1_800_000_000)
    private var clock: OtpScreenTestClock!
    private var actions: [OtpUserAction] = []

    override func setUp() async throws {
        try await super.setUp()
        clock = OtpScreenTestClock(start)
        actions = []
    }

    // MARK: Fixtures

    /// The second template of the plan: dark background, green filled primary, grey text cancel.
    private static let darkTemplate = OtpTemplate(
        templateId: "dark", version: 1, backgroundColor: "#111827", title: "Sign-in request",
        subtitle: "Is this you signing in on a new device?", imageUrl: "",
        primaryButton: .init(color: "#22C55E", text: "Approve", style: .filled),
        cancelButton: .init(color: "#9CA3AF", text: "Cancel", style: .text))

    private func request(_ mode: OtpMode, code: String? = "482913", expiresIn: TimeInterval = 292) -> OtpRequest {
        OtpRequest(
            messageId: "01JDTESTMESSAGE", mode: mode, code: mode == .code ? code : nil, templateId: "default",
            expiresAt: start.addingTimeInterval(expiresIn))
    }

    private func makeScreen(
        _ mode: OtpMode, template: OtpTemplate = .builtInDefault, code: String? = "482913",
        loadImage: @escaping OtpViewController.ImageLoader = { _, _ in nil },
        center: NotificationCenter = .default, isCaptured: (@MainActor () -> Bool)? = nil
    ) -> OtpViewController {
        let clock = self.clock!
        let screen = OtpViewController(
            content: OtpScreenContent(request: request(mode, code: code), template: template),
            now: { clock.now }, loadImage: loadImage, notificationCenter: center, isScreenCaptured: isCaptured,
            onAction: { [weak self] action in self?.actions.append(action) })
        screen.loadViewIfNeeded()
        return screen
    }

    // MARK: Layout per mode

    func testCodeModeShowsTheCodeGroupedThreePlusThreeWithBareDigits() {
        let screen = makeScreen(.code)

        XCTAssertFalse(screen.codeLabel.isHidden)
        let text = try? XCTUnwrap(screen.codeLabel.attributedText)
        XCTAssertEqual(text?.string, "482913", "a copy gives the bare digits")
        XCTAssertEqual(text?.attribute(.kern, at: 2, effectiveRange: nil) as? Int, 14, "gap after the first group")
        XCTAssertEqual(text?.attribute(.kern, at: 1, effectiveRange: nil) as? Double, 1.5)
        XCTAssertEqual(screen.codeLabel.accessibilityLabel, "Code, 4 8 2 9 1 3")
        XCTAssertFalse(screen.countdownHolder.isHidden)
    }

    func testApproveModeHasNoCodeButKeepsTheCountdown() {
        let screen = makeScreen(.approve)

        XCTAssertTrue(screen.codeLabel.isHidden)
        XCTAssertNil(screen.codeLabel.attributedText)
        XCTAssertFalse(screen.countdownHolder.isHidden)
        XCTAssertEqual(screen.contentStack.customSpacing(after: screen.subtitleLabel), 24)
    }

    func testCodeGroupingForEveryLength() {
        XCTAssertEqual(OtpCodeText.group("4829"), ["4829"])
        XCTAssertEqual(OtpCodeText.group("48291"), ["48291"])
        XCTAssertEqual(OtpCodeText.group("482913"), ["482", "913"])
        XCTAssertEqual(OtpCodeText.group("4829137"), ["482", "9137"])
        XCTAssertEqual(OtpCodeText.group("48291375"), ["4829", "1375"])
        XCTAssertEqual(OtpCodeText.group("482913750"), ["482", "913", "750"])
        XCTAssertEqual(OtpCodeText.group("4829137501"), ["482", "913", "7501"])
        XCTAssertEqual(OtpCodeText.group("48A913"), ["48A913"], "not all digits: one group")

        let ten = OtpViewController.codeText(OtpCodeText("4829137501"), color: .darkInk)
        XCTAssertEqual(ten.attribute(.kern, at: 2, effectiveRange: nil) as? Int, 14)
        XCTAssertEqual(ten.attribute(.kern, at: 5, effectiveRange: nil) as? Int, 14)
        XCTAssertEqual(ten.attribute(.kern, at: 9, effectiveRange: nil) as? Double, 1.5, "no gap after the last group")
    }

    func testIdentifiersAreStable() {
        let screen = makeScreen(.code)

        XCTAssertEqual(screen.titleLabel.accessibilityIdentifier, "otp-title")
        XCTAssertEqual(screen.subtitleLabel.accessibilityIdentifier, "otp-subtitle")
        XCTAssertEqual(screen.codeLabel.accessibilityIdentifier, "otp-code")
        XCTAssertEqual(screen.countdownHolder.accessibilityIdentifier, "otp-countdown")
        XCTAssertEqual(screen.primaryButton.accessibilityIdentifier, "otp-primary")
        XCTAssertEqual(screen.cancelButton.accessibilityIdentifier, "otp-cancel")
        XCTAssertEqual(screen.imageView.accessibilityIdentifier, "otp-image")
        XCTAssertTrue(screen.titleLabel.accessibilityTraits.contains(.header))
        XCTAssertTrue(screen.view.accessibilityViewIsModal)
    }

    // MARK: Styles and colours

    func testButtonStylesMapToFilledOutlinedAndText() throws {
        let light = makeScreen(.code)
        let filled = try XCTUnwrap(light.primaryButton.configuration)
        XCTAssertEqual(filled.baseBackgroundColor, OtpRGB(hex: "#0B5FFF")?.uiColor)
        XCTAssertEqual(filled.baseForegroundColor, OtpRGB.white.uiColor, "white label on blue")
        XCTAssertEqual(filled.cornerStyle, .capsule)
        XCTAssertEqual(filled.title, "Confirm")

        let outlined = try XCTUnwrap(light.cancelButton.configuration)
        XCTAssertEqual(light.cancelButton.outlineColor, OtpRGB(hex: "#6B7280")?.uiColor)
        light.cancelButton.frame = CGRect(x: 0, y: 0, width: 300, height: 50)
        light.cancelButton.layoutIfNeeded()
        XCTAssertEqual(light.cancelButton.layer.borderWidth, 1.5)
        XCTAssertEqual(light.cancelButton.layer.cornerRadius, 25, "a capsule")
        XCTAssertNil(light.primaryButton.outlineColor)
        XCTAssertEqual(outlined.baseForegroundColor, OtpRGB(hex: "#6B7280")?.uiColor)

        let dark = makeScreen(.approve, template: Self.darkTemplate)
        let green = try XCTUnwrap(dark.primaryButton.configuration)
        XCTAssertEqual(green.baseForegroundColor, OtpRGB.darkInk.uiColor, "dark label on light green")
        let text = try XCTUnwrap(dark.cancelButton.configuration)
        XCTAssertNil(dark.cancelButton.outlineColor, "text: no border")
        XCTAssertEqual(text.background.backgroundColor?.cgColor.alpha ?? 0, 0, "text: no fill")
        XCTAssertEqual(text.baseForegroundColor, OtpRGB(hex: "#9CA3AF")?.uiColor)
        XCTAssertEqual(dark.model.cancel.fill, nil)
        XCTAssertEqual(dark.model.cancel.border, nil)
    }

    func testTextColoursAreDerivedFromTheBackground() {
        let light = makeScreen(.code)
        XCTAssertFalse(light.model.isDark)
        XCTAssertEqual(light.titleLabel.textColor, OtpRGB.darkInk.uiColor)
        XCTAssertEqual(light.preferredStatusBarStyle, .darkContent)
        XCTAssertEqual(light.overrideUserInterfaceStyle, .light)
        XCTAssertEqual(light.view.backgroundColor, OtpRGB.white.uiColor)

        let dark = makeScreen(.approve, template: Self.darkTemplate)
        XCTAssertTrue(dark.model.isDark)
        XCTAssertEqual(dark.titleLabel.textColor, OtpRGB.white.uiColor)
        XCTAssertEqual(dark.preferredStatusBarStyle, .lightContent)
        XCTAssertEqual(dark.overrideUserInterfaceStyle, .dark)

        for model in [light.model, dark.model] {
            XCTAssertGreaterThanOrEqual(model.secondaryText.contrast(with: model.background), 4.5)
            XCTAssertLessThan(model.secondaryText.contrast(with: model.background), model.text.contrast(with: model.background))
        }
    }

    func testAnOutlinedColourThatVanishesFallsBackToTheInk() {
        var template = OtpTemplate.builtInDefault
        template.cancelButton = .init(color: "#F4F4F5", text: "Cancel", style: .outlined)
        let screen = makeScreen(.code, template: template)
        XCTAssertEqual(screen.model.cancel.label, .darkInk)
        XCTAssertEqual(screen.model.cancel.border, .darkInk)
    }

    // MARK: Behaviour

    func testTheScreenIsFullScreenWithoutSwipeDismiss() {
        let screen = makeScreen(.code)
        XCTAssertTrue(screen.isModalInPresentation)
        XCTAssertEqual(screen.modalPresentationStyle, .fullScreen)
    }

    func testPrimaryFiresOnceEvenOnADoubleTap() {
        let screen = makeScreen(.code)
        screen.primaryButton.sendActions(for: .touchUpInside)
        screen.primaryButton.sendActions(for: .touchUpInside)
        screen.cancelButton.sendActions(for: .touchUpInside)
        XCTAssertEqual(actions, [.primary])
        XCTAssertTrue(screen.hasAnswered)
    }

    func testCancelFiresOnce() {
        let screen = makeScreen(.approve)
        screen.cancelButton.sendActions(for: .touchUpInside)
        screen.cancelButton.sendActions(for: .touchUpInside)
        screen.primaryButton.sendActions(for: .touchUpInside)
        XCTAssertEqual(actions, [.cancel])
    }

    func testCountdownFollowsTheInjectedClockAndStopsAtZero() {
        let screen = makeScreen(.code)
        XCTAssertEqual(screen.countdownLabel.text, "Expires in 4:52")
        XCTAssertEqual(screen.countdownHolder.accessibilityLabel, "Expires in 4 minutes 52 seconds")

        clock.now = start.addingTimeInterval(0.4)
        screen.refreshCountdown()
        XCTAssertEqual(screen.countdownLabel.text, "Expires in 4:52", "rounded up")

        clock.now = start.addingTimeInterval(231)
        screen.refreshCountdown()
        XCTAssertEqual(screen.countdownLabel.text, "Expires in 1:01")
        XCTAssertEqual(screen.countdownHolder.accessibilityLabel, "Expires in 1 minute 1 second")

        clock.now = start.addingTimeInterval(400)
        screen.refreshCountdown()
        XCTAssertEqual(screen.countdownLabel.text, "Expires in 0:00")
    }

    func testPrimaryFallsBackToDoneOrApproveWhenTheTextIsEmpty() {
        var template = OtpTemplate.builtInDefault
        template.primaryButton.text = "  "
        template.cancelButton.text = ""
        XCTAssertEqual(makeScreen(.code, template: template).primaryButton.configuration?.title, "Done")
        XCTAssertEqual(makeScreen(.approve, template: template).primaryButton.configuration?.title, "Approve")
        XCTAssertEqual(makeScreen(.approve, template: template).cancelButton.configuration?.title, "Cancel")
        XCTAssertEqual(makeScreen(.code).primaryButton.configuration?.title, "Confirm", "the template text wins")
    }

    func testImageReservesItsSlotFadesInAndCollapsesOnFailure() {
        var template = OtpTemplate.builtInDefault
        template.imageUrl = "https://example.com/logo.png"
        var pending: (@MainActor (UIImage?) -> Void)?
        var requested: URL?
        let screen = makeScreen(.code, template: template) { url, completion in
            requested = url
            pending = completion
            return nil
        }
        XCTAssertEqual(requested?.absoluteString, "https://example.com/logo.png")
        XCTAssertFalse(screen.imageHolder.isHidden, "the slot is reserved while loading")
        XCTAssertEqual(screen.imageView.alpha, 0)

        pending?(UIImage(systemName: "lock.fill"))
        XCTAssertNotNil(screen.imageView.image)

        let failing = makeScreen(.code, template: template) { _, completion in completion(nil); return nil }
        XCTAssertTrue(failing.imageHolder.isHidden)
        XCTAssertNil(failing.imageView.image)
    }

    func testNoImageOrADisallowedImageLoadsNothing() {
        var requests = 0
        var template = OtpTemplate.builtInDefault
        template.imageUrl = "http://example.com/logo.png"
        let screen = makeScreen(.code, template: template) { _, _ in requests += 1; return nil }
        _ = makeScreen(.code) { _, _ in requests += 1; return nil }
        XCTAssertEqual(requests, 0)
        XCTAssertTrue(screen.imageHolder.isHidden)
    }

    // MARK: Host logo (preview)

    private func makeLogoScreen(logo: UIImage?, template: OtpTemplate = .builtInDefault,
                                loadImage: @escaping OtpViewController.ImageLoader) -> OtpViewController {
        let clock = self.clock!
        let screen = OtpViewController(
            content: OtpScreenContent(request: request(.code), template: template, hostLogo: logo),
            now: { clock.now }, loadImage: loadImage, onAction: { _ in })
        screen.loadViewIfNeeded()
        return screen
    }

    func testAHostLogoIsShownAtOnceAspectFitInAWideSlotWithoutAnyLoaderCall() {
        var loads = 0
        let wordmark = UIGraphicsImageRenderer(size: CGSize(width: 200, height: 40)).image { _ in
            UIColor.red.setFill()
            UIRectFill(CGRect(x: 0, y: 0, width: 200, height: 40))
        }
        let screen = makeLogoScreen(logo: wordmark) { _, _ in
            loads += 1
            return nil
        }
        screen.view.frame = CGRect(x: 0, y: 0, width: 390, height: 844)
        screen.view.layoutIfNeeded()

        XCTAssertEqual(loads, 0)
        XCTAssertFalse(screen.logoHolder.isHidden)
        XCTAssertTrue(screen.logoView.image === wordmark)
        XCTAssertEqual(screen.logoView.alpha, 1)
        XCTAssertEqual(screen.logoView.contentMode, .scaleAspectFit)
        XCTAssertEqual(screen.logoView.bounds.height, OtpViewController.imageSide)
        XCTAssertEqual(screen.logoView.bounds.width, 200)
    }

    func testMediaFailuresAreIndependentAndRetiredScreensIgnoreCompletions() throws {
        let logo = try XCTUnwrap(URL(string: "https://example.com/logo.png"))
        let illustration = try XCTUnwrap(URL(string: "https://example.com/illustration.png"))
        var template = OtpTemplate.builtInDefault
        template.imageUrl = illustration.absoluteString
        let content = OtpScreenContent(request: request(.code), template: template, logoURL: logo)

        let artwork = try XCTUnwrap(UIImage(systemName: "lock.fill"))
        for failed in [logo, illustration] {
            var callbacks: [URL: @MainActor (UIImage?) -> Void] = [:]
            let screen = OtpViewController(content: content, loadImage: { url, completion in
                callbacks[url] = completion
                return nil
            }, onAction: { _ in })
            screen.loadViewIfNeeded()
            XCTAssertEqual(Set(callbacks.keys), [logo, illustration])
            callbacks[logo]?(failed == logo ? nil : artwork)
            callbacks[illustration]?(failed == illustration ? nil : artwork)
            XCTAssertEqual(screen.logoHolder.isHidden, failed == logo)
            XCTAssertEqual(screen.imageHolder.isHidden, failed == illustration)
            XCTAssertEqual(screen.imageView.contentMode, .scaleAspectFit)

            screen.retire()
            callbacks[failed]?(artwork)
            XCTAssertTrue((failed == logo ? screen.logoHolder : screen.imageHolder).isHidden)
        }
    }

    // MARK: Presenter

    func testPresenterWaitsForAForegroundActiveSceneAndStopsWaitingOnDismiss() {
        let center = NotificationCenter()
        var sceneLookups = 0
        let presenter = OtpWindowPresenter(
            activeScene: {
                sceneLookups += 1
                return nil
            },
            loadImage: { _, _ in nil }, notificationCenter: center)
        let content = OtpScreenContent(request: request(.code), template: .builtInDefault)

        presenter.present(content) { _ in }
        XCTAssertTrue(presenter.isPresenting, "waiting counts as presenting: one screen at a time")
        XCTAssertNil(presenter.screen)
        XCTAssertEqual(sceneLookups, 1)

        presenter.present(content) { _ in }
        XCTAssertEqual(sceneLookups, 1, "a second request is ignored while one is up")

        center.post(name: UIScene.didActivateNotification, object: nil)
        XCTAssertEqual(sceneLookups, 2, "an activation retries")
        XCTAssertNil(presenter.screen)

        presenter.dismiss(animated: false)
        XCTAssertFalse(presenter.isPresenting)
        center.post(name: UIScene.didActivateNotification, object: nil)
        XCTAssertEqual(sceneLookups, 2, "no retry after a dismiss")
    }

    func testNoConnectedSceneMeansNoActiveScene() {
        XCTAssertNil(OtpWindowPresenter.foregroundActiveScene(in: []))
    }

    // MARK: Snapshots

    /// Renders the four states (and one with an image) at iPhone 17 size (402 x 874 pt, 62 / 34 pt safe area) into `/tmp/otp-ios/screens/`
    /// for a visual check. Not a pixel comparison.
    func testRenderSnapshots() throws {
        let directory = URL(fileURLWithPath: "/tmp/otp-ios/screens", isDirectory: true)
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
        var withImage = OtpTemplate.builtInDefault
        withImage.imageUrl = "https://example.com/logo.png"
        let logo = Self.sampleLogo()
        let states: [String: (mode: OtpMode, template: OtpTemplate)] = [
            "code-light": (.code, .builtInDefault),
            "approve-light": (.approve, .builtInDefault),
            "code-dark": (.code, Self.darkTemplate),
            "approve-dark": (.approve, Self.darkTemplate),
            "code-light-image": (.code, withImage)
        ]
        for (name, state) in states {
            let screen = makeScreen(state.mode, template: state.template) { _, completion in completion(logo); return nil }
            let data = Self.render(screen)
            try data.write(to: directory.appendingPathComponent("\(name).png"))
            XCTAssertGreaterThan(data.count, 1000)
        }
        // The worst case: a 10-digit code at the largest accessibility text size still fits one line, and the
        // buttons stay on screen (the content scrolls).
        var long = withImage
        long.subtitle = "Someone is signing in to your account on a new device. Approve only if this is you and you started it."
        let large = makeScreen(.code, template: long, code: "4829137501", loadImage: { _, completion in completion(logo); return nil })
        try Self.render(large, contentSize: .accessibilityExtraExtraExtraLarge)
            .write(to: directory.appendingPathComponent("code-light-ax5.png"))
        XCTAssertEqual(large.codeLabel.numberOfLines, 1)
        XCTAssertLessThanOrEqual(large.buttonStack.frame.maxY, 874 - 34)
        XCTAssertGreaterThan(large.scrollView.contentSize.height, large.scrollView.bounds.height)
    }

    private static func render(
        _ screen: OtpViewController, contentSize: UIContentSizeCategory = .large
    ) -> Data {
        let size = CGSize(width: 402, height: 874)
        let window = UIWindow(frame: CGRect(origin: .zero, size: size))
        window.traitOverrides.preferredContentSizeCategory = contentSize
        window.rootViewController = screen
        window.isHidden = false
        screen.view.frame = window.bounds
        screen.view.layoutIfNeeded()
        // Top up whatever safe area the scene-less window gives to the iPhone 17's 62 / 34 pt.
        let given = screen.view.safeAreaInsets
        screen.additionalSafeAreaInsets = UIEdgeInsets(
            top: max(0, 62 - given.top), left: 0, bottom: max(0, 34 - given.bottom), right: 0)
        screen.imageView.layer.removeAllAnimations()
        screen.imageView.alpha = screen.imageView.image == nil ? 0 : 1
        screen.view.setNeedsLayout()
        screen.view.layoutIfNeeded()
        let format = UIGraphicsImageRendererFormat()
        format.scale = 2
        let image = UIGraphicsImageRenderer(size: size, format: format).image { context in
            screen.view.layer.render(in: context.cgContext)
        }
        window.isHidden = true
        return image.pngData() ?? Data()
    }

    /// A stand-in brand tile: a lock on a tinted square, like the mockup's image.
    private static func sampleLogo() -> UIImage {
        UIGraphicsImageRenderer(size: CGSize(width: 160, height: 160)).image { context in
            UIColor(red: 0xEA / 255, green: 0xF0 / 255, blue: 1, alpha: 1).setFill()
            context.fill(CGRect(x: 0, y: 0, width: 160, height: 160))
            let symbol = UIImage(systemName: "lock", withConfiguration: UIImage.SymbolConfiguration(pointSize: 64))?
                .withTintColor(UIColor(red: 0x0B / 255, green: 0x5F / 255, blue: 1, alpha: 1))
            symbol?.draw(in: CGRect(x: 44, y: 40, width: 72, height: 80))
        }
    }
}

extension OtpViewControllerTests {
    // MARK: Screen security (D31)

    func testCaptureHidesTheDigitsAndBlocksCopyUntilCaptureEnds() {
        let center = NotificationCenter()
        var captured = false
        let screen = makeScreen(.code, center: center, isCaptured: { captured })
        let pasteboard = UIPasteboard.general
        let before = pasteboard.changeCount

        captured = true
        center.post(name: UIScreen.capturedDidChangeNotification, object: nil)
        let hidden = screen.codeLabel.attributedText?.string ?? ""
        XCTAssertEqual(hidden.count, 6, "same length, so the layout does not jump")
        XCTAssertNil(hidden.rangeOfCharacter(from: .decimalDigits))
        XCTAssertEqual(screen.codeLabel.attributedText?.attribute(.kern, at: 2, effectiveRange: nil) as? Int, 14)
        XCTAssertEqual(screen.codeLabel.accessibilityLabel, OtpViewController.hiddenCodeAccessibilityLabel)
        screen.copyCode()
        XCTAssertEqual(pasteboard.changeCount, before, "no copy while hidden")

        captured = false
        center.post(name: UIScreen.capturedDidChangeNotification, object: nil)
        XCTAssertEqual(screen.codeLabel.attributedText?.string, "482913")
        XCTAssertEqual(screen.codeLabel.accessibilityLabel, "Code, 4 8 2 9 1 3")
        screen.copyCode()
        XCTAssertNotEqual(pasteboard.changeCount, before, "copy works again")
    }

    /// P2: a retired screen gives the code to nobody: no copy, no accessibility label or actions.
    func testARetiredScreenNeitherCopiesNorSpeaksTheCode() {
        let screen = makeScreen(.code)
        let pasteboard = UIPasteboard.general
        let before = pasteboard.changeCount

        screen.retire()
        screen.copyCode()

        XCTAssertEqual(pasteboard.changeCount, before)
        XCTAssertNil(screen.codeLabel.accessibilityLabel)
        XCTAssertNil(screen.codeLabel.accessibilityCustomActions)
    }

    /// Q1: a capture change after retirement does not put the code back on the detached label.
    func testACaptureChangeAfterRetirementDoesNotRestoreTheCode() {
        let center = NotificationCenter()
        var captured = true
        let screen = makeScreen(.code, center: center, isCaptured: { captured })
        center.post(name: UIScreen.capturedDidChangeNotification, object: nil)
        screen.retire()

        captured = false
        center.post(name: UIScreen.capturedDidChangeNotification, object: nil)

        XCTAssertNil(screen.codeLabel.attributedText?.string.rangeOfCharacter(from: .decimalDigits))
        XCTAssertNil(screen.codeLabel.accessibilityLabel)
    }

    func testPrivacyCoverIsAddedOnceOnResignAndRemovedOnBecomeActive() throws {
        let center = NotificationCenter()
        let screen = makeScreen(.code, center: center)
        func covers() -> [UIView] { screen.view.subviews.filter { $0.accessibilityIdentifier == "otp-privacy-cover" } }

        center.post(name: UIApplication.willResignActiveNotification, object: nil)
        center.post(name: UIApplication.willResignActiveNotification, object: nil)
        XCTAssertEqual(covers().count, 1)
        let cover = try XCTUnwrap(covers().first)
        XCTAssertEqual(cover.backgroundColor, screen.model.background.uiColor)
        XCTAssertTrue(cover.subviews.isEmpty)
        XCTAssertTrue(screen.view.subviews.last === cover, "on top of everything")

        center.post(name: UIApplication.didBecomeActiveNotification, object: nil)
        XCTAssertTrue(covers().isEmpty)
    }

    func testContentSitsInTheSecureContainer() throws {
        let screen = makeScreen(.code)

        // On this simulator the canvas lookup succeeds; where it does not, the screen must still work in `view`.
        XCTAssertTrue(screen.isContentSecured, "canvas lookup succeeded")
        XCTAssertTrue(screen.primaryButton.isDescendant(of: try XCTUnwrap(screen.contentHost)))
        XCTAssertTrue(screen.cancelButton.isDescendant(of: screen.contentHost!))
        XCTAssertTrue(screen.scrollView.isDescendant(of: screen.contentHost!))
        XCTAssertTrue(screen.contentHost!.isDescendant(of: screen.view))
        XCTAssertTrue(screen.contentHost!.isUserInteractionEnabled)
        // The private render-server flag that leaves a layer out of screenshots and recordings (18 on iOS 27). The
        // simulator's own captures ignore it, so this is the check that the secure layer is really there.
        let mask = screen.contentHost!.layer.value(forKey: "disableUpdateMask") as? Int ?? 0
        XCTAssertNotEqual(mask, 0, "the container's layer is excluded from capture")
    }
}
