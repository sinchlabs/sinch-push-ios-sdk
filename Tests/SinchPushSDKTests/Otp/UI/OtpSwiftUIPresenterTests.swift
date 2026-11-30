import SwiftUI
import UIKit
import XCTest

@testable import SinchPushSDK

/// The two ways to show the OTP screen: the SDK window (no code) and the SwiftUI cover of `.sinchOtp()`. The router
/// picks per request; the coordinator's dismissals and the D31 protections are checked through both.
@MainActor
final class OtpSwiftUIPresenterTests: XCTestCase {
    private let host = UUID()

    /// Every registered host can present, unless the test says otherwise (a bare test process has no foreground scene).
    private static func presenter(
        appearTimeout: TimeInterval = 60, presentable: @escaping @MainActor (OtpSwiftUIPresenter.HostEntry) -> Bool = { _ in true },
        makeScreen: @escaping OtpSwiftUIPresenter.ScreenFactory = OtpSwiftUIPresenter.defaultScreen
    ) -> OtpSwiftUIPresenter {
        OtpSwiftUIPresenter(appearTimeout: appearTimeout, isPresentable: presentable, makeScreen: makeScreen)
    }
    private var swiftUI: OtpSwiftUIPresenter!
    private var window: FakeOtpPresenter!
    private var router: OtpPresenterRouter!
    private var actions: [OtpUserAction] = []

    override func setUp() async throws {
        try await super.setUp()
        actions = []
        swiftUI = Self.presenter()
        window = FakeOtpPresenter()
        router = OtpPresenterRouter(swiftUI: swiftUI, window: window)
    }

    private func content(_ id: String = "m-1") -> OtpScreenContent {
        OtpScreenContent(
            request: OtpRequest(messageId: id, mode: .code, code: "482913", templateId: nil,
                                expiresAt: Date().addingTimeInterval(300)),
            template: .builtInDefault)
    }

    private func present(_ id: String = "m-1") {
        router.present(content(id)) { [weak self] in self?.actions.append($0) }
    }

    /// The coordinator's rig with the router as its presenter; `mounted` says whether a `.sinchOtp()` host exists.
    private func rig(mounted: Bool) -> OtpRig {
        let swiftUI = self.swiftUI!
        if mounted { swiftUI.register(host: host) }
        return OtpRig(routed: { OtpPresenterRouter(swiftUI: swiftUI, window: $0) })
    }

    // MARK: Selection

    func testAMountedHostPresentsAndTheWindowIsNotUsed() {
        swiftUI.register(host: host)

        present()

        XCTAssertEqual(swiftUI.item?.content.request.messageId, "m-1")
        XCTAssertTrue(window.presented.isEmpty)
        XCTAssertTrue(router.isPresenting)
    }

    func testWithoutAHostTheWindowPresents() {
        present()

        XCTAssertNil(swiftUI.item)
        XCTAssertEqual(window.shownId, "m-1")
        XCTAssertTrue(router.isPresenting)
    }

    func testOnlyTheFirstMountedHostPresentsAndTheNextTakesOver() {
        let second = UUID()
        swiftUI.register(host: host)
        swiftUI.register(host: second)
        XCTAssertEqual(swiftUI.presentableHost, host)

        swiftUI.unregister(host: host)
        XCTAssertEqual(swiftUI.presentableHost, second)
        XCTAssertTrue(swiftUI.hasHost)
    }

    func testAHostThatDisappearsWhileTheRequestWaitsHandsItToTheWindow() {
        swiftUI.register(host: host)
        present()
        XCTAssertNotNil(swiftUI.item)

        swiftUI.unregister(host: host)

        XCTAssertNil(swiftUI.item)
        XCTAssertEqual(window.shownId, "m-1", "the request is not lost")
        window.tap(.primary)
        XCTAssertEqual(actions, [.primary], "and its answer still reaches the coordinator")
    }

    func testACoverThatNeverAppearsHandsTheRequestToTheWindow() async {
        let slow = Self.presenter(appearTimeout: 0.05)
        let router = OtpPresenterRouter(swiftUI: slow, window: window)
        slow.register(host: host)

        router.present(content()) { _ in }
        XCTAssertNotNil(slow.item)
        await waitUntil { window.shownId == "m-1" }

        XCTAssertNil(slow.item)
    }

    func testACoverThatAppearedStaysEvenPastTheTimeout() async {
        let quick = Self.presenter(appearTimeout: 0.05)
        let router = OtpPresenterRouter(swiftUI: quick, window: window)
        quick.register(host: host)

        router.present(content()) { _ in }
        quick.screenDidAppear(quick.item!.id)
        try? await Task<Never, Never>.sleep(for: .milliseconds(150))

        XCTAssertNotNil(quick.item)
        XCTAssertTrue(window.presented.isEmpty)
    }

    func testDismissClosesWhicheverPresenterHasTheScreen() {
        swiftUI.register(host: host)
        present()
        router.dismiss(animated: false)
        XCTAssertNil(swiftUI.item)
        XCTAssertFalse(router.isPresenting)

        swiftUI.unregister(host: host)
        present("m-2")
        router.dismiss(animated: true)
        XCTAssertNil(window.shownId)
        XCTAssertFalse(router.isPresenting)
    }

    // MARK: The coordinator through both paths

    func testAnAnswerClosesTheScreenInBothPaths() async {
        for mounted in [true, false] {
            swiftUI = Self.presenter()
            let rig = rig(mounted: mounted)
            rig.coordinator.preview(rig.request("p-\(mounted)"))
            await waitUntil { mounted ? self.swiftUI.item != nil : rig.presenter.isPresenting }

            if mounted { swiftUI.item?.onAction(.primary) } else { rig.presenter.tap(.primary) }

            XCTAssertNil(swiftUI.item, "mounted: \(mounted)")
            XCTAssertFalse(rig.presenter.isPresenting, "mounted: \(mounted)")
            XCTAssertEqual(rig.eventNames.last, "answered(localOnly)", "mounted: \(mounted)")
            XCTAssertEqual(rig.presenter.presented.isEmpty, mounted, "the window was used only without a host")
        }
    }

    func testExpiryClosesTheScreenInBothPaths() async {
        for mounted in [true, false] {
            swiftUI = Self.presenter()
            let rig = rig(mounted: mounted)
            rig.coordinator.preview(rig.request("p-\(mounted)", expiresIn: 60))
            await waitUntil { mounted ? self.swiftUI.item != nil : rig.presenter.isPresenting }

            rig.now = rig.now.addingTimeInterval(61)
            rig.timer.fireOldest()

            XCTAssertNil(swiftUI.item, "mounted: \(mounted)")
            XCTAssertFalse(rig.presenter.isPresenting, "mounted: \(mounted)")
            XCTAssertEqual(rig.eventNames.last, "expired", "mounted: \(mounted)")
        }
    }

    func testAnIdentityChangeClosesTheScreenInBothPaths() async {
        for mounted in [true, false] {
            swiftUI = Self.presenter()
            let rig = rig(mounted: mounted)
            rig.coordinator.preview(rig.request("p-\(mounted)"))
            await waitUntil { mounted ? self.swiftUI.item != nil : rig.presenter.isPresenting }

            rig.coordinator.identityChanged()

            XCTAssertNil(swiftUI.item, "mounted: \(mounted)")
            XCTAssertFalse(rig.presenter.isPresenting, "mounted: \(mounted)")
            XCTAssertTrue(rig.coordinator.entries.isEmpty, "mounted: \(mounted)")
        }
    }

    func testARealRequestIsShownInTheCoverToo() async {
        let rig = rig(mounted: true)
        rig.server.setList([rig.request("m-1")])
        rig.coordinator.hint(messageId: "m-1", trigger: .push)
        await waitUntil { self.swiftUI.item != nil }

        swiftUI.item?.onAction(.primary)
        await rig.waitForResponds(1)

        XCTAssertEqual(rig.server.respondCalls.map(\.id), ["m-1"])
        XCTAssertNil(swiftUI.item)
    }

    func testTheDelegateWinsOverTheCover() async {
        let rig = rig(mounted: true)
        let delegate = FakeOtpDelegate()
        rig.coordinator.delegate = delegate

        rig.coordinator.preview(rig.request("p-1"))
        await rig.settle()

        XCTAssertEqual(delegate.received.map(\.messageId), ["p-1"])
        XCTAssertNil(swiftUI.item)
        XCTAssertTrue(rig.presenter.presented.isEmpty)
    }

    // MARK: Real SwiftUI hosting (the D31 protections in the cover)
    //
    // A bare test process has no app to run a modal transition, so the cover itself cannot be put on screen here
    // (the presentation is requested, but never completes). The cover's content is hosted as the root of a window
    // instead: the same `OtpCoverContent` the cover shows, hosted by SwiftUI, with the real `OtpViewController` inside.

    /// A window whose root view carries `.sinchOtp()`, kept alive for the test.
    private func mountRoot(_ presenter: OtpSwiftUIPresenter) async -> UIWindow {
        let window = UIWindow(frame: CGRect(x: 0, y: 0, width: 390, height: 844))
        window.rootViewController = UIHostingController(rootView: Color.white.sinchOtp(using: presenter))
        window.makeKeyAndVisible()
        await waitUntil { presenter.hasHost }
        return window
    }

    /// The cover's content in a window, and the screen SwiftUI built inside it.
    private func showCoverContent(
        _ presenter: OtpSwiftUIPresenter, file: StaticString = #filePath, line: UInt = #line
    ) async throws -> (window: UIWindow, screen: OtpViewController) {
        presenter.present(content()) { [weak self] in self?.actions.append($0) }
        let item = try XCTUnwrap(presenter.item, file: file, line: line)
        let window = UIWindow(frame: CGRect(x: 0, y: 0, width: 390, height: 844))
        window.rootViewController = UIHostingController(rootView: OtpCoverContent(item: item, presenter: presenter))
        window.makeKeyAndVisible()
        await waitUntil(timeout: 5, file: file, line: line) { hostedScreen(in: window) != nil }
        return (window, try XCTUnwrap(hostedScreen(in: window), file: file, line: line))
    }

    /// The `OtpViewController` SwiftUI built inside the window's hosting controller, if it is there.
    private func hostedScreen(in window: UIWindow) -> OtpViewController? {
        func find(_ controller: UIViewController) -> OtpViewController? {
            if let found = controller as? OtpViewController { return found }
            return controller.children.lazy.compactMap(find).first
        }
        return window.rootViewController.flatMap(find)
    }

    func testTheModifierMountsAndUnmountsTheHost() async {
        let presenter = Self.presenter()
        let window = await mountRoot(presenter)

        window.rootViewController = nil
        await waitUntil { !presenter.hasHost }

        XCTAssertFalse(presenter.hasHost)
    }

    func testTheModifierRequestsTheCoverForTheItemAndWithdrawsItOnDismiss() async throws {
        let presenter = Self.presenter()
        let window = await mountRoot(presenter)
        let root = try XCTUnwrap(window.rootViewController)

        presenter.present(content()) { _ in }
        await waitUntil { root.presentedViewController != nil }

        presenter.dismiss(animated: false)
        await waitUntil { presenter.item == nil }
        XCTAssertNil(presenter.item)
    }

    func testTheCoverShowsTheSameScreenSecuredAndCoveredInTheAppSwitcher() async throws {
        let presenter = Self.presenter()
        let (root, screen) = try await showCoverContent(presenter)
        screen.loadViewIfNeeded()

        // Same content as the window path: the template's texts and the code.
        XCTAssertEqual(screen.titleLabel.text, "Verification")
        XCTAssertEqual(screen.codeLabel.attributedText?.string, "482913")
        // Secure canvas: the content sits in it and its layer is excluded from capture.
        XCTAssertTrue(screen.isContentSecured, "canvas lookup succeeded in the SwiftUI hosting")
        let contentHost = try XCTUnwrap(screen.contentHost)
        XCTAssertTrue(screen.primaryButton.isDescendant(of: contentHost))
        XCTAssertNotEqual(contentHost.layer.value(forKey: "disableUpdateMask") as? Int ?? 0, 0)
        XCTAssertTrue(contentHost.isDescendant(of: root), "and it is on screen inside the hosting window")
        // Answering goes through the screen's own button.
        screen.primaryButton.sendActions(for: .touchUpInside)
        XCTAssertEqual(actions, [.primary])
        // App-switcher cover: opaque, on top of the screen's content.
        NotificationCenter.default.post(name: UIApplication.willResignActiveNotification, object: nil)
        let cover = screen.view.subviews.last
        XCTAssertEqual(cover?.accessibilityIdentifier, "otp-privacy-cover")
        XCTAssertEqual(cover?.backgroundColor, screen.model.background.uiColor)
        NotificationCenter.default.post(name: UIApplication.didBecomeActiveNotification, object: nil)
        XCTAssertFalse(screen.view.subviews.contains { $0.accessibilityIdentifier == "otp-privacy-cover" })
    }

    func testTheCoverHidesTheCodeWhileTheScreenIsCaptured() async throws {
        let center = NotificationCenter()
        var captured = false
        let presenter = Self.presenter(makeScreen: { content, onAction in
            OtpViewController(
                content: content, loadImage: { _, _ in nil }, notificationCenter: center, isScreenCaptured: { captured },
                onAction: onAction)
        })
        let (_, screen) = try await showCoverContent(presenter)

        captured = true
        center.post(name: UIScreen.capturedDidChangeNotification, object: nil)
        let hidden = screen.codeLabel.attributedText?.string ?? ""
        XCTAssertEqual(hidden.count, 6)
        XCTAssertNil(hidden.rangeOfCharacter(from: .decimalDigits), "dots while captured")

        captured = false
        center.post(name: UIScreen.capturedDidChangeNotification, object: nil)
        XCTAssertEqual(screen.codeLabel.attributedText?.string, "482913")
    }

    func testACaptureAlreadyRunningHidesTheCodeWhenTheHostedScreenAppears() async throws {
        let presenter = Self.presenter(makeScreen: { content, onAction in
            OtpViewController(
                content: content, loadImage: { _, _ in nil }, notificationCenter: NotificationCenter(),
                isScreenCaptured: { true }, onAction: onAction)
        })
        let (_, screen) = try await showCoverContent(presenter)

        // `viewIsAppearing` of the hosted screen ran under SwiftUI, so a running capture hides the code at once.
        await waitUntil { screen.isCodeHidden }
        XCTAssertTrue(screen.isCodeHidden)
    }

    // MARK: Lifecycle and stale covers

    /// N1: building the screen is not appearing. The cover counts as appeared from the hosted screen's `viewDidAppear`,
    /// not from its construction, so a presentation that never completes still reaches the two-second fallback. (A bare
    /// test process cannot build the screen without also showing it, so the check is made while it is being built.)
    func testTheCoverCountsAsAppearedFromViewDidAppearNotFromConstruction() async throws {
        var presenter: OtpSwiftUIPresenter?
        var appearedWhileBuilding: UUID?
        presenter = Self.presenter(makeScreen: { content, onAction in
            appearedWhileBuilding = presenter?.appeared
            return OtpSwiftUIPresenter.defaultScreen(content, onAction)
        })
        let shown = try XCTUnwrap(presenter)
        let (_, _) = try await showCoverContent(shown)

        XCTAssertNil(appearedWhileBuilding, "constructing the screen acknowledges nothing")
        await waitUntil(timeout: 5) { shown.appeared == shown.item?.id }
        XCTAssertNotNil(shown.appeared, "its viewDidAppear does")
    }

    /// N2: the cover captured the request; once the presenter let go of it the screen is gone and answers nothing.
    func testACoverStopsRenderingAndAnsweringOnceThePresenterLetGoOfTheItem() async throws {
        let presenter = Self.presenter()
        let (window, screen) = try await showCoverContent(presenter)

        presenter.dismiss(animated: false)
        await waitUntil(timeout: 5) { self.hostedScreen(in: window) == nil }

        XCTAssertNil(hostedScreen(in: window), "no code is left on screen")
        screen.primaryButton.sendActions(for: .touchUpInside)
        XCTAssertEqual(actions, [], "a stale screen answers nothing")
    }

    /// N2: a cover that only now gets to render an item the presenter already cleared (the window shows the request,
    /// or the identity changed) must not build a second screen.
    func testALateCoverOfAnOldItemBuildsNoScreen() async throws {
        var built = 0
        let presenter = Self.presenter(makeScreen: { content, onAction in
            built += 1
            return OtpSwiftUIPresenter.defaultScreen(content, onAction)
        })
        presenter.present(content()) { _ in }
        let old = try XCTUnwrap(presenter.item)
        presenter.dismiss(animated: false)
        let window = UIWindow(frame: CGRect(x: 0, y: 0, width: 390, height: 844))
        window.rootViewController = UIHostingController(rootView: OtpCoverContent(item: old, presenter: presenter))
        window.makeKeyAndVisible()

        try? await Task<Never, Never>.sleep(for: .milliseconds(300))

        XCTAssertEqual(built, 0)
        XCTAssertNil(hostedScreen(in: window))
    }

    // MARK: Round 3 (M1, M2)

    /// M1: clearing the item hides the already-built controller in the same call, not when SwiftUI next reconciles.
    func testDismissingRetiresTheBuiltScreenBeforeSwiftUIReconciles() async throws {
        let presenter = Self.presenter()
        let (_, screen) = try await showCoverContent(presenter)
        XCTAssertFalse(screen.view.subviews.isEmpty)

        presenter.dismiss(animated: false)

        // No await: nothing has reconciled yet.
        XCTAssertTrue(screen.isRetired)
        XCTAssertTrue(screen.view.subviews.isEmpty, "no code, no buttons, no secure content left on screen")
        XCTAssertNil(screen.contentHost)
        screen.primaryButton.sendActions(for: .touchUpInside)
        XCTAssertEqual(actions, [], "and it answers nothing")
    }

    /// M1: when the cover hands the request to the window (fallback, host gone, cover closed from outside), the old
    /// controller is already empty by the time the window is asked to present, so two screens never show together.
    func testTheHandOverToTheWindowRetiresTheCoverScreenFirst() async throws {
        let presenter = Self.presenter()
        presenter.register(host: host)
        let (_, screen) = try await showCoverContent(presenter)
        var retiredWhenWindowAsked: Bool?
        presenter.onOrphaned = { _, _ in retiredWhenWindowAsked = screen.isRetired }
        presenter.screenDidAppear(presenter.item!.id)

        presenter.coverWasDismissedExternally(host: host)

        XCTAssertEqual(retiredWhenWindowAsked, true, "retired before `onOrphaned` runs")
        XCTAssertNil(presenter.item)
    }

    /// M1: an identity change (logout) clears the previous identity's code from the cover at once.
    func testAnIdentityChangeClearsTheCodeOfTheBuiltCoverAtOnce() async throws {
        let presenter = Self.presenter()
        let rig = OtpRig(routed: { OtpPresenterRouter(swiftUI: presenter, window: $0) })
        presenter.register(host: host)
        rig.coordinator.preview(rig.request("p-1"))
        await waitUntil { presenter.item != nil }
        let item = try XCTUnwrap(presenter.item)
        let root = UIWindow(frame: CGRect(x: 0, y: 0, width: 390, height: 844))
        root.rootViewController = UIHostingController(rootView: OtpCoverContent(item: item, presenter: presenter))
        root.makeKeyAndVisible()
        await waitUntil(timeout: 5) { hostedScreen(in: root) != nil }
        let screen = try XCTUnwrap(hostedScreen(in: root))

        rig.coordinator.identityChanged()

        XCTAssertTrue(screen.isRetired)
        XCTAssertNil(screen.codeLabel.attributedText)
        XCTAssertTrue(screen.view.subviews.isEmpty)
    }

    /// M1: a controller that SwiftUI builds for an item the presenter already let go of is retired before it shows.
    func testAControllerBuiltForAnInvalidatedItemIsRetiredAtOnce() {
        let presenter = Self.presenter()
        presenter.present(content()) { _ in }
        let id = presenter.item!.id
        presenter.dismiss(animated: false)
        let late = OtpSwiftUIPresenter.defaultScreen(content()) { _ in }

        presenter.screenWasBuilt(late, for: id)
        late.loadViewIfNeeded()

        XCTAssertTrue(late.isRetired)
        XCTAssertTrue(late.view.subviews.isEmpty, "a screen retired before its view loads is empty when it loads")
    }

    /// M2: a mounted host is in the registry as soon as SwiftUI makes its marker, not a main-actor turn later.
    func testAMountedHostIsRegisteredWithoutWaiting() {
        let presenter = Self.presenter()
        let window = UIWindow(frame: CGRect(x: 0, y: 0, width: 390, height: 844))
        window.rootViewController = UIHostingController(rootView: Color.white.sinchOtp(using: presenter))
        window.makeKeyAndVisible()
        window.rootViewController?.view.layoutIfNeeded()

        XCTAssertTrue(presenter.hasHost, "no await: a request right after the mount finds it")
    }

    /// M2: a removal names the exact marker. The old marker of a host id going away must not take a replacement marker
    /// of the same id with it.
    func testRemovingAnOldMarkerKeepsTheReplacementOfTheSameHost() {
        let presenter = Self.presenter()
        let old = UIView()
        let replacement = UIView()
        presenter.register(host: host, marker: old)
        presenter.register(host: host, marker: replacement)

        presenter.hostWasDismantled(host: host, marker: old)

        XCTAssertTrue(presenter.hasHost)
        XCTAssertEqual(presenter.presentableHost, host)
        presenter.unregister(host: host, marker: replacement)
        XCTAssertFalse(presenter.hasHost)
    }

    /// M2: a dismantled host stops being a target at once (the presenter does not wait for a deferred removal), and the
    /// request it held reaches the window one turn later.
    func testADismantledHostIsGoneAtOnceAndItsRequestGoesToTheWindowAfterwards() async {
        let presenter = Self.presenter()
        let router = OtpPresenterRouter(swiftUI: presenter, window: window)
        let marker = UIView()
        presenter.register(host: host, marker: marker)
        router.present(content()) { _ in }
        XCTAssertNotNil(presenter.item)

        presenter.hostWasDismantled(host: host, marker: marker)

        XCTAssertFalse(presenter.canPresent, "no waiting")
        await waitUntil { window.shownId == "m-1" }
        XCTAssertNil(presenter.item)
    }

    /// P1: once a dismantled host's screen is retired, the request reaches the window even if a replacement marker of
    /// the same host id registers before the deferred hand-over runs, and no cover shows it meanwhile.
    func testARetiredRequestReachesTheWindowEvenWhenTheSameHostRemountsFirst() async {
        let presenter = Self.presenter()
        let router = OtpPresenterRouter(swiftUI: presenter, window: window)
        let old = UIView()
        presenter.register(host: host, marker: old)
        router.present(content()) { _ in }
        guard let item = presenter.item else { return XCTFail("no item") }

        presenter.hostWasDismantled(host: host, marker: old)
        presenter.register(host: host, marker: UIView())

        XCTAssertFalse(presenter.isCurrent(item), "no cover renders the retired item")
        await waitUntil { window.shownId == "m-1" }
        XCTAssertNil(presenter.item)
    }

    /// N3: the request belongs to the host that presented it. When that host goes, the window takes it, even though
    /// another host is still mounted (it must not inherit the old appearance).
    func testWhenTheHostHoldingTheRequestGoesTheWindowTakesItEvenWithAnotherHostMounted() {
        let second = UUID()
        swiftUI.register(host: host)
        swiftUI.register(host: second)
        present()
        XCTAssertEqual(swiftUI.item?.host, host)

        swiftUI.unregister(host: second)
        XCTAssertNotNil(swiftUI.item, "a host that did not hold it changes nothing")
        swiftUI.register(host: second)
        swiftUI.unregister(host: host)

        XCTAssertNil(swiftUI.item)
        XCTAssertEqual(window.shownId, "m-1")
    }

    /// S1: the app closed the cover (its root dismissed, an ancestor sheet gone, scene reset): nobody answers it there,
    /// so the window takes the request and the coordinator is not stuck on `isPresenting`.
    func testACoverDismissedFromOutsideHandsTheRequestToTheWindow() {
        swiftUI.register(host: host)
        present()
        swiftUI.screenDidAppear(swiftUI.item!.id)

        swiftUI.coverWasDismissedExternally(host: host)

        XCTAssertNil(swiftUI.item)
        XCTAssertEqual(window.shownId, "m-1")
        window.tap(.primary)
        XCTAssertEqual(actions, [.primary])
    }

    func testAnExternalDismissOfAnotherHostsCoverOrOfAnUnshownCoverChangesNothing() {
        swiftUI.register(host: host)
        present()

        swiftUI.coverWasDismissedExternally(host: UUID())
        swiftUI.coverWasDismissedExternally(host: host)

        XCTAssertNotNil(swiftUI.item, "a late `set(nil)` of an older cover must not take a new request that never showed")
        XCTAssertTrue(window.presented.isEmpty)
    }

    /// S2: only a host that is in a foreground-active scene presents; the oldest such host wins.
    func testOnlyAHostThatCanPresentIsChosen() {
        let foreground = UUID()
        let presenter = Self.presenter(presentable: { $0.id == foreground })
        let router = OtpPresenterRouter(swiftUI: presenter, window: window)
        presenter.register(host: host)
        XCTAssertFalse(presenter.canPresent)

        router.present(content()) { _ in }
        XCTAssertEqual(window.shownId, "m-1", "no host can present: the window does")
        router.dismiss(animated: false)

        presenter.register(host: foreground)
        XCTAssertEqual(presenter.presentableHost, foreground, "although an older host is mounted")
        router.present(content("m-2")) { _ in }
        XCTAssertEqual(presenter.item?.host, foreground)
    }

    func testTheDefaultCheckNeedsAMarkerInAWindowOfAForegroundActiveScene() {
        XCTAssertFalse(OtpSwiftUIPresenter.isForegroundHost(.init(id: UUID(), marker: nil)))
        XCTAssertFalse(OtpSwiftUIPresenter.isForegroundHost(.init(id: UUID(), marker: UIView())), "not in a window")
    }

    /// S3: a host whose modifier view leaves the SwiftUI hierarchy (a state toggle, a navigation pop) is gone from the
    /// registry, so a request is not given to a dead host.
    func testARemovedModifierViewLeavesTheRegistry() async {
        let presenter = Self.presenter()
        let flag = HostFlag()
        let window = UIWindow(frame: CGRect(x: 0, y: 0, width: 390, height: 844))
        window.rootViewController = UIHostingController(rootView: ToggledHost(flag: flag, presenter: presenter))
        window.makeKeyAndVisible()
        await waitUntil { presenter.hasHost }

        flag.isOn = false
        await waitUntil { !presenter.hasHost }
        XCTAssertFalse(presenter.hasHost)

        flag.isOn = true
        await waitUntil { presenter.hasHost }
        XCTAssertTrue(presenter.hasHost, "and a new view registers again")
    }

    /// S4: the hosted screen styles the cover's own controller from the template; the host's scheme is not touched
    /// (no `preferredColorScheme`), and the style goes again with the screen.
    func testTheHostedScreenStylesOnlyTheCoverAndLeavesWithIt() async throws {
        let presenter = Self.presenter()
        let (window, screen) = try await showCoverContent(presenter)
        let root = try XCTUnwrap(window.rootViewController)

        XCTAssertEqual(root.overrideUserInterfaceStyle, screen.model.isDark ? .dark : .light)

        presenter.dismiss(animated: false)
        await waitUntil(timeout: 5) { self.hostedScreen(in: window) == nil }
        XCTAssertEqual(root.overrideUserInterfaceStyle, .unspecified)
    }
}

@MainActor
private final class HostFlag: ObservableObject {
    @Published var isOn = true
}

private struct ToggledHost: View {
    @ObservedObject var flag: HostFlag
    let presenter: OtpSwiftUIPresenter

    var body: some View {
        if flag.isOn {
            Color.white.sinchOtp(using: presenter)
        } else {
            Color.black
        }
    }
}
