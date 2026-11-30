import UIKit

/// Shows the OTP screen in the SDK's own `UIWindow` above the app (part 3 §3.1, D18), so an app's own presentation or
/// alert cannot block it. The window's clear root presents the opaque `OtpViewController` full screen: it slides up
/// over the app and slides down on dismiss, then the window is torn down. With no foreground-active scene (cold
/// launch, app in the background) the request waits for `UIScene.didActivateNotification`.
@MainActor
final class OtpWindowPresenter: OtpPresenting {
    typealias SceneProvider = @MainActor () -> UIWindowScene?

    private(set) var isPresenting = false
    /// The screen on display, `nil` while waiting for a scene and after a dismiss.
    private(set) weak var screen: OtpViewController?

    private let now: OtpNow
    private let activeScene: SceneProvider
    private let loadImage: OtpViewController.ImageLoader
    private let notificationCenter: NotificationCenter
    private var waiting: (content: OtpScreenContent, onAction: @MainActor (OtpUserAction) -> Void)?
    private var activationObserver: (any NSObjectProtocol)?
    private var window: UIWindow?
    private weak var previousKeyWindow: UIWindow?

    init(
        now: @escaping OtpNow = Date.init,
        activeScene: @escaping SceneProvider = { OtpWindowPresenter.foregroundActiveScene(in: UIApplication.shared.connectedScenes) },
        loadImage: @escaping OtpViewController.ImageLoader = OtpImageLoader.load,
        notificationCenter: NotificationCenter = .default
    ) {
        self.now = now
        self.activeScene = activeScene
        self.loadImage = loadImage
        self.notificationCenter = notificationCenter
    }

    /// One screen at a time: a call while presenting (or waiting) is ignored; the coordinator queues requests.
    func present(_ content: OtpScreenContent, onAction: @escaping @MainActor (OtpUserAction) -> Void) {
        guard !isPresenting else { return }
        isPresenting = true
        waiting = (content, onAction)
        showIfPossible()
    }

    func dismiss(animated: Bool) {
        guard isPresenting else { return }
        screen?.retire()
        screen = nil
        isPresenting = false
        waiting = nil
        stopWaitingForActivation()
        guard let window else { return }
        self.window = nil
        let previousKey = previousKeyWindow
        guard let root = window.rootViewController, root.presentedViewController != nil else {
            Self.tearDown(window, restoringKey: previousKey)
            return
        }
        root.dismiss(animated: animated) {
            Self.tearDown(window, restoringKey: previousKey)
        }
    }

    /// The first foreground-active window scene, or `nil` (cold launch, background, inactive during a system alert).
    static func foregroundActiveScene(in scenes: Set<UIScene>) -> UIWindowScene? {
        scenes.lazy
            .filter { $0.activationState == .foregroundActive }
            .compactMap { $0 as? UIWindowScene }
            .first
    }

    // MARK: Private

    private func showIfPossible() {
        guard let request = waiting else { return }
        guard let scene = activeScene() else {
            waitForActivation()
            return
        }
        waiting = nil
        stopWaitingForActivation()
        show(request.content, onAction: request.onAction, in: scene)
    }

    private func show(_ content: OtpScreenContent, onAction: @escaping @MainActor (OtpUserAction) -> Void, in scene: UIWindowScene) {
        let window = UIWindow(windowScene: scene)
        window.windowLevel = .alert
        window.backgroundColor = .clear
        let root = OtpWindowRootViewController()
        window.rootViewController = root
        // A replacement can arrive while the previous OTP window is still dismissing.
        if let key = scene.keyWindow, !(key.rootViewController is OtpWindowRootViewController) {
            previousKeyWindow = key
        } else if previousKeyWindow?.windowScene !== scene {
            previousKeyWindow = nil
        }
        self.window = window
        // Key, so the status bar style and VoiceOver focus come from the OTP screen.
        window.makeKeyAndVisible()

        let screen = OtpViewController(content: content, now: now, loadImage: loadImage, onAction: onAction)
        if UIAccessibility.isReduceMotionEnabled { screen.modalTransitionStyle = .crossDissolve }
        self.screen = screen
        root.present(screen, animated: true)
    }

    private func waitForActivation() {
        guard activationObserver == nil else { return }
        activationObserver = notificationCenter.addObserver(
            forName: UIScene.didActivateNotification, object: nil, queue: .main
        ) { [weak self] _ in
            MainActor.assumeIsolated { self?.showIfPossible() }
        }
    }

    private func stopWaitingForActivation() {
        if let activationObserver { notificationCenter.removeObserver(activationObserver) }
        activationObserver = nil
    }

    private static func tearDown(_ window: UIWindow, restoringKey previousKey: UIWindow?) {
        let wasKey = window.isKeyWindow
        window.isHidden = true
        window.rootViewController = nil
        if wasKey, let previousKey, previousKey !== window, !previousKey.isHidden { previousKey.makeKey() }
    }
}

/// The clear root of the OTP window; it only presents the screen.
private final class OtpWindowRootViewController: UIViewController {
    override func loadView() {
        view = UIView()
        view.backgroundColor = .clear
    }
}
