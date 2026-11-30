import Combine
import SwiftUI
import UIKit

/// Shows the OTP screen through a SwiftUI `.fullScreenCover` of the views that carry `.sinchOtp()`. It hosts the same
/// `OtpViewController` as the window path, so the content, the template, answering and the screen security (D31: the
/// secure canvas, the `isCaptured` masking, the app-switcher cover) are the same code.
///
/// It is also the one registry of the mounted hosts. It presents only through a host that is on screen in a
/// foreground-active scene; `OtpPresenterRouter` asks `canPresent` and falls back to the window when there is none.
/// A request is never shown twice and never outlives its identity: whatever the cover still holds after the presenter
/// let go of the item renders nothing and answers nothing. Main actor.
@MainActor
final class OtpSwiftUIPresenter: OtpPresenting, ObservableObject {
    /// The one presenter the `.sinchOtp()` modifier registers with and the SDK's coordinator asks.
    static let shared = OtpSwiftUIPresenter()

    typealias ScreenFactory = @MainActor (OtpScreenContent, @escaping @MainActor (OtpUserAction) -> Void) -> OtpViewController

    struct Item: Identifiable {
        let id = UUID()
        let content: OtpScreenContent
        let onAction: @MainActor (OtpUserAction) -> Void
        /// The host whose cover shows it, fixed when the request is presented. Another host never inherits it.
        let host: UUID?
    }

    /// A mounted `.sinchOtp()` view. The marker is the view's UIKit end: its window and scene say whether the host can
    /// present now (a tab that is not selected, an app modal on top or a background scene have no foreground window).
    struct HostEntry {
        let id: UUID
        weak var marker: UIView?
    }

    /// The default: the host's marker is in a window of a foreground-active scene.
    static let isForegroundHost: @MainActor (HostEntry) -> Bool = { entry in
        entry.marker?.window?.windowScene?.activationState == .foregroundActive
    }

    /// The screen on display (or about to be): the cover of its host shows it.
    @Published private(set) var item: Item?
    /// The mounted `.sinchOtp()` views, oldest first. Not observed: the views read only `item`.
    private(set) var hosts: [HostEntry] = []

    /// Called with a screen that cannot be shown here after all (its host went, the cover was dismissed from outside or
    /// never appeared). The router moves it to the window, so a request is never lost.
    var onOrphaned: (@MainActor (OtpScreenContent, @escaping @MainActor (OtpUserAction) -> Void) -> Void)?
    private let appearTimeout: TimeInterval
    private let isPresentable: @MainActor (HostEntry) -> Bool
    private(set) var appeared: UUID?
    private struct HostedScreen {
        let id: UUID
        weak var screen: OtpViewController?
    }
    private var hostedScreen: HostedScreen?
    /// The item whose retired screen is on its way to the window: no cover may show it again.
    private(set) var handingOver: UUID?
    let makeScreen: ScreenFactory

    init(
        appearTimeout: TimeInterval = 2,
        isPresentable: @escaping @MainActor (HostEntry) -> Bool = OtpSwiftUIPresenter.isForegroundHost,
        makeScreen: @escaping ScreenFactory = OtpSwiftUIPresenter.defaultScreen
    ) {
        self.appearTimeout = appearTimeout
        self.isPresentable = isPresentable
        self.makeScreen = makeScreen
    }

    static let defaultScreen: ScreenFactory = { content, onAction in
        OtpViewController(content: content, now: Date.init, loadImage: OtpImageLoader.load,
                          onAction: onAction)
    }

    /// Whether any `.sinchOtp()` view is mounted (on screen or not).
    var hasHost: Bool { !hosts.isEmpty }
    /// The oldest mounted host that can present right now, `nil` when the window has to.
    var presentableHost: UUID? { hosts.first(where: isPresentable)?.id }
    var canPresent: Bool { presentableHost != nil }
    var isPresenting: Bool { item != nil }

    /// Whether `candidate` is the screen on display. A cover that holds an older item must not render or answer.
    func isCurrent(_ candidate: Item) -> Bool { item?.id == candidate.id && handingOver != candidate.id }

    // MARK: Hosts

    /// Adds a mounted host. Each marker view is its own entry, so a replacement marker of the same host id (SwiftUI
    /// makes the new view before it dismantles the old one) is never mistaken for the old one.
    func register(host: UUID, marker: UIView? = nil) {
        guard !hosts.contains(where: { $0.id == host && $0.marker === marker }) else { return }
        hosts.append(HostEntry(id: host, marker: marker))
    }

    /// Removes one mounted host: the entry of exactly `marker`, or every entry of `host` without a marker. The host
    /// that held the request took its cover with it: the router shows the request another way.
    func unregister(host: UUID, marker: UIView? = nil) {
        removeEntries(host: host, marker: marker)
        if let current = item, lostItsHost(current) {
            retireScreen()
            orphan()
        }
    }

    /// `unregister` for SwiftUI's `dismantleUIView`, which runs inside a view update where `item` (observed by the
    /// views) must not change: the registry (what `canPresent` reads) and the screen change at once, only the hand-over
    /// to the window waits one main-actor turn.
    func hostWasDismantled(host: UUID, marker: UIView) {
        removeEntries(host: host, marker: marker)
        guard let current = item, lostItsHost(current) else { return }
        retireScreen()
        // Once its screen is retired the item must reach the window, even if a replacement marker of the same host
        // registers before this task runs; no new cover controller may be built for it meanwhile.
        handingOver = current.id
        Task { @MainActor [weak self] in
            guard let self else { return }
            defer { if handingOver == current.id { handingOver = nil } }
            guard item?.id == current.id else { return }
            orphan()
        }
    }

    private func removeEntries(host: UUID, marker: UIView?) {
        hosts.removeAll { $0.id == host && (marker == nil || $0.marker === marker) }
    }

    /// The item's host is no longer mounted, or no host is.
    private func lostItsHost(_ item: Item) -> Bool {
        hosts.isEmpty || item.host.map { held in !hosts.contains { $0.id == held } } ?? false
    }

    // MARK: The hosted screen

    /// The controller the cover built for `id`. A controller of an item that is no longer current is retired before
    /// it can show anything.
    func screenWasBuilt(_ screen: OtpViewController, for id: UUID) {
        guard item?.id == id, handingOver != id else { return screen.retire() }
        if let previous = hostedScreen?.screen, previous !== screen { previous.retire() }
        hostedScreen = HostedScreen(id: id, screen: screen)
    }

    /// Takes the live controller's content off the screen now. SwiftUI dismantles its cover only on its next update,
    /// and until then the controller would still show the code (under the SDK window, or to the next identity).
    private func retireScreen() {
        hostedScreen?.screen?.retire()
        hostedScreen = nil
    }

    // MARK: OtpPresenting

    func present(_ content: OtpScreenContent, onAction: @escaping @MainActor (OtpUserAction) -> Void) {
        guard item == nil else { return }
        let new = Item(content: content, onAction: onAction, host: presentableHost)
        item = new
        // A host that cannot present (the app has its own modal up, say) must not swallow the request.
        Task { [weak self, appearTimeout] in
            try? await Task.sleep(for: .seconds(appearTimeout))
            guard let self, item?.id == new.id, appeared != new.id else { return }
            Logger.warning("OTP screen: the SwiftUI cover did not appear, showing it in the SDK window")
            orphan()
        }
    }

    func dismiss(animated: Bool) {
        guard item != nil else { return }
        retireScreen()
        var transaction = Transaction()
        transaction.disablesAnimations = !animated
        withTransaction(transaction) { item = nil }
    }

    /// The hosted screen finished appearing in the cover (its `viewDidAppear`).
    func screenDidAppear(_ id: UUID) {
        guard item?.id == id else { return }
        appeared = id
    }

    /// The cover of `host` was closed from outside (the app dismissed its root, an ancestor sheet went, the scene was
    /// reset) while the request is still open: nobody will answer it there, so the window takes it. A cover that never
    /// appeared is left to the timeout.
    func coverWasDismissedExternally(host: UUID) {
        guard let current = item, current.host == host, appeared == current.id else { return }
        orphan()
    }

    private func orphan() {
        guard let orphaned = item else { return }
        // Before the window can present: no second screen, and no code left under it.
        retireScreen()
        item = nil
        onOrphaned?(orphaned.content, orphaned.onAction)
    }
}

/// Chooses the way the coordinator's screen is shown: the SwiftUI cover while a `.sinchOtp()` view can present, the
/// SDK's own window otherwise. A screen the cover gives up on moves to the window.
@MainActor
final class OtpPresenterRouter: OtpPresenting {
    private let swiftUI: OtpSwiftUIPresenter
    private let window: OtpPresenting

    init(swiftUI: OtpSwiftUIPresenter = .shared, window: OtpPresenting) {
        self.swiftUI = swiftUI
        self.window = window
        swiftUI.onOrphaned = { [weak window] content, onAction in
            window?.present(content, onAction: onAction)
        }
    }

    var isPresenting: Bool { swiftUI.isPresenting || window.isPresenting }

    func present(_ content: OtpScreenContent, onAction: @escaping @MainActor (OtpUserAction) -> Void) {
        guard !isPresenting else { return }
        let presenter: OtpPresenting = swiftUI.canPresent ? swiftUI : window
        presenter.present(content, onAction: onAction)
    }

    func dismiss(animated: Bool) {
        swiftUI.dismiss(animated: animated)
        window.dismiss(animated: animated)
    }
}

// MARK: - The modifier

public extension View {
    /// Shows the SDK's OTP screen through this view (SwiftUI apps): while a view with `.sinchOtp()` is on screen, an
    /// OTP request is presented as a full-screen cover of it, with the same screen the SDK otherwise shows in its own
    /// window. Add it once, to the root view. Without it (or once it is gone) the SDK uses its own window, so a request
    /// is never lost. An app with a `SinchOtpDelegate` shows its own screen and needs neither.
    func sinchOtp() -> some View {
        sinchOtp(using: .shared)
    }
}

extension View {
    func sinchOtp(using presenter: OtpSwiftUIPresenter) -> some View {
        modifier(OtpHostModifier(presenter: presenter))
    }
}

private struct OtpHostModifier: ViewModifier {
    @ObservedObject var presenter: OtpSwiftUIPresenter
    @State private var host = UUID()

    func body(content: Content) -> some View {
        let host = host
        return content
            .background(OtpHostMarker(host: host, presenter: presenter))
            .fullScreenCover(item: Binding(
                get: { presenter.item?.host == host ? presenter.item : nil },
                // The user cannot dismiss the screen; if it closes anyway, the app did it.
                set: { newValue in
                    if newValue == nil { presenter.coverWasDismissedExternally(host: host) }
                }
            )) { item in
                OtpCoverContent(item: item, presenter: presenter)
            }
    }
}

/// What the cover shows: the SDK screen, edge to edge, that the user cannot swipe away. It renders the screen only
/// while its item is the presenter's current one; after that (answered, orphaned, identity changed) it is an empty
/// page in the template's colour, so a late cover never shows or answers an old request.
struct OtpCoverContent: View {
    let item: OtpSwiftUIPresenter.Item
    @ObservedObject var presenter: OtpSwiftUIPresenter

    var body: some View {
        if presenter.isCurrent(item) {
            OtpScreenView(item: item, presenter: presenter)
                .ignoresSafeArea()
                .interactiveDismissDisabled()
        } else {
            Color(uiColor: OtpScreenModel(content: item.content).background.uiColor)
                .ignoresSafeArea()
        }
    }
}

private struct OtpScreenView: UIViewControllerRepresentable {
    let item: OtpSwiftUIPresenter.Item
    let presenter: OtpSwiftUIPresenter

    func makeUIViewController(context: Context) -> OtpViewController {
        let (item, presenter) = (item, presenter)
        let controller = presenter.makeScreen(item.content) { [weak presenter] action in
            guard let presenter, presenter.isCurrent(item) else { return }
            item.onAction(action)
        }
        // Built is not shown: the cover counts as appeared when the screen is, so the window fallback still runs if
        // the presentation never completes.
        controller.onDidAppear = { [weak presenter] in presenter?.screenDidAppear(item.id) }
        // The status bar and the cover follow the template, without touching the host app's colour scheme.
        controller.stylesHostingAncestor = true
        // An item the presenter let go of while SwiftUI was building this retires the controller before it shows.
        presenter.screenWasBuilt(controller, for: item.id)
        return controller
    }

    func updateUIViewController(_ controller: OtpViewController, context: Context) {}
}

/// An empty view that says the host is mounted: it registers when SwiftUI makes it and unregisters when SwiftUI
/// removes it (the modifier's view leaves the hierarchy, a navigation pop, a conditional). Its window and scene say
/// whether the host can present: a fullScreen cover takes the presenting view out of the window, but the presenter
/// chooses only when no cover is up.
private struct OtpHostMarker: UIViewRepresentable {
    let host: UUID
    let presenter: OtpSwiftUIPresenter

    func makeUIView(context: Context) -> OtpHostMarkerView {
        let view = OtpHostMarkerView(host: host, presenter: presenter)
        // At once: the registry is not observed, so it is safe inside the update, and a request that arrives right
        // after the mount must see the host. Each entry is its own marker, so an older marker's removal cannot take it.
        presenter.register(host: host, marker: view)
        return view
    }

    func updateUIView(_ view: OtpHostMarkerView, context: Context) {}

    static func dismantleUIView(_ view: OtpHostMarkerView, coordinator: ()) {
        view.presenter.hostWasDismantled(host: view.host, marker: view)
    }
}

private final class OtpHostMarkerView: UIView {
    let host: UUID
    let presenter: OtpSwiftUIPresenter

    init(host: UUID, presenter: OtpSwiftUIPresenter) {
        self.host = host
        self.presenter = presenter
        super.init(frame: .zero)
        isUserInteractionEnabled = false
        isAccessibilityElement = false
    }

    @available(*, unavailable)
    required init?(coder: NSCoder) {
        fatalError()
    }
}
