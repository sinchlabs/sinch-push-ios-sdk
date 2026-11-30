import UIKit
import XCTest

@testable import SinchPushSDK

/// The Release-available preview (`SinchOtp.preview`, CONTRACT D32): the coordinator's `preview`. Shown like a real
/// request, never listed, never sent.
@MainActor
final class OtpCoordinatorPreviewTests: XCTestCase {
    private var rig: OtpRig!

    override func setUp() async throws {
        try await super.setUp()
        rig = OtpRig()
    }

    private func answered(_ outcome: OtpAnswerOutcome) -> Bool {
        rig.events.contains { if case .answered(_, _, let value) = $0 { value == outcome } else { false } }
    }

    func testAPreviewIsShownLikeARealRequestAndNothingIsSent() async {
        rig.coordinator.preview(rig.request("p-1"))
        await rig.waitForScreen()

        XCTAssertEqual(rig.presenter.shownId, "p-1")
        XCTAssertEqual(rig.eventNames, ["received(local)", "shown"])

        rig.presenter.tap(.primary)
        await rig.settle()

        XCTAssertTrue(rig.server.respondCalls.isEmpty, "no respond call")
        XCTAssertTrue(rig.server.listCalls.isEmpty, "no list call")
        XCTAssertTrue(rig.coordinator.jobs.isEmpty, "no job, so no retry")
        XCTAssertTrue(rig.timer.live.isEmpty, "no retry timer and the expiry timer is cancelled")
    }

    func testTheAnswerOfAPreviewHasTheOutcomeLocalOnly() async {
        rig.coordinator.preview(rig.request("p-1"))
        await rig.waitForScreen()

        rig.presenter.tap(.primary)

        XCTAssertNil(rig.presenter.shownId, "the screen closes at once")
        XCTAssertTrue(answered(.localOnly))
        XCTAssertEqual(rig.eventNames.last, "answered(localOnly)")
    }

    func testAListThatOmitsAPreviewDoesNotWithdrawIt() async {
        rig.coordinator.preview(rig.request("p-1"))
        await rig.waitForScreen()

        rig.server.setList([])
        rig.coordinator.refresh()
        await rig.waitForLists(1)
        await rig.settle()

        XCTAssertEqual(rig.presenter.shownId, "p-1", "still on the screen")
        XCTAssertFalse(rig.eventNames.contains("withdrawn"))
        XCTAssertEqual(rig.presenter.dismissCount, 0)

        rig.presenter.tap(.primary)
        XCTAssertTrue(answered(.localOnly), "and it can still be answered")
    }

    func testAPreviewWhileTheAppIsInactiveIsShownOnActivation() async {
        rig.isActive = false
        rig.coordinator.preview(rig.request("p-1"))
        await rig.settle()

        XCTAssertTrue(rig.presenter.presented.isEmpty, "not shown while the app is not active")
        XCTAssertEqual(rig.eventNames, ["received(local)"])

        rig.foreground()
        await rig.waitForScreen()

        XCTAssertEqual(rig.presenter.shownId, "p-1")
    }

    func testAPreviewDoesNothingWhileOtpIsDisabled() async {
        rig.coordinator.isEnabled = false

        rig.coordinator.preview(rig.request("p-1"))
        await rig.settle()

        XCTAssertTrue(rig.events.isEmpty, "no received event")
        XCTAssertTrue(rig.presenter.presented.isEmpty)
        XCTAssertTrue(rig.coordinator.entries.isEmpty)
        XCTAssertTrue(rig.timer.tokens.isEmpty, "no expiry timer was armed")

        rig.coordinator.isEnabled = true
        await rig.settle()
        XCTAssertTrue(rig.presenter.presented.isEmpty, "and nothing is kept for later")
    }

    func testAPreviewWithTheIdOfAnOpenOrAnsweredPreviewIsRefused() async {
        rig.coordinator.preview(rig.request("p-1"))
        await rig.waitForScreen()
        rig.coordinator.preview(rig.request("p-1", code: "999999"))
        await rig.settle()
        XCTAssertEqual(rig.eventNames, ["received(local)", "shown"], "an open id is refused")

        rig.presenter.tap(.primary)
        rig.coordinator.preview(rig.request("p-1"))
        await rig.settle()
        XCTAssertEqual(rig.presenter.presented.count, 1, "an answered id does not come back")
        XCTAssertEqual(rig.eventNames, ["received(local)", "shown", "answered(localOnly)"])
    }

    func testAPreviewWithTheIdOfAKnownRealRequestIsRefusedAndTheRealOneStays() async {
        // Arrival order: the real request is known first, the preview with its id comes second.
        rig.server.setList([rig.request("m-1", code: "123456")])
        rig.coordinator.hint(messageId: "m-1", trigger: .push)
        await rig.waitForScreen()

        rig.coordinator.preview(rig.request("m-1", code: "000000"))
        await rig.settle()

        XCTAssertEqual(rig.presenter.presented.count, 1)
        XCTAssertEqual(rig.presenter.presented.first?.request.code, "123456", "the real request stays")
        rig.presenter.tap(.primary)
        await rig.waitForResponds(1)
        XCTAssertEqual(rig.server.respondCalls.map(\.id), ["m-1"], "the real one is answered to the server")
    }

    // MARK: Host template, no network (D32, Sol S1)

    private static let hostTemplate = OtpTemplate(
        templateId: "acme", version: 7, backgroundColor: "#111827", title: "Acme sign-in",
        subtitle: "Is this you?", imageUrl: "https://example.com/logo.png",
        primaryButton: .init(color: "#22C55E", text: "Approve", style: .filled),
        cancelButton: .init(color: "#9CA3AF", text: "Cancel", style: .text))

    func testAPreviewNeverResolvesATemplateAndNeverTouchesTheServerOrTheSession() async {
        rig.hasSession = false
        // What a live resolution would return: it must not be the screen.
        rig.templates.result = (OtpTemplate(
            templateId: "live", version: 9, backgroundColor: "#FF0000", title: "From the server", subtitle: "",
            imageUrl: "", primaryButton: .init(color: "#00FF00", text: "Live", style: .filled),
            cancelButton: .init(color: "#0000FF", text: "Live cancel", style: .text)), .network)

        rig.coordinator.preview(rig.request("p-1", templateId: "live", version: 9), template: Self.hostTemplate)
        await rig.waitForScreen()
        rig.presenter.tap(.primary)
        await rig.settle()

        XCTAssertEqual(rig.templates.resolveCount, 0, "no GetOtpTemplate, no repository, no cache")
        XCTAssertEqual(rig.sessionLookups, 0, "no session lookup, so no restore")
        XCTAssertTrue(rig.server.listCalls.isEmpty, "no list")
        XCTAssertTrue(rig.server.respondCalls.isEmpty)
    }

    func testAPreviewShowsExactlyTheHostTemplateSanitisedAndWithoutItsImage() async {
        var template = Self.hostTemplate
        template.backgroundColor = "not-a-colour"
        rig.coordinator.preview(rig.request("p-1"), template: template)
        await rig.waitForScreen()

        let shown = rig.presenter.presented.first?.template
        XCTAssertEqual(shown?.title, "Acme sign-in")
        XCTAssertEqual(shown?.subtitle, "Is this you?")
        XCTAssertEqual(shown?.primaryButton.text, "Approve")
        XCTAssertEqual(shown?.cancelButton.style, .text)
        XCTAssertEqual(shown?.version, 7)
        XCTAssertEqual(shown?.backgroundColor, OtpTemplate.builtInDefault.backgroundColor, "an invalid field falls back")
        XCTAssertEqual(shown?.imageUrl, "", "no remote image in a preview")
    }

    func testAPreviewWithoutATemplateShowsTheBuiltInDefault() async {
        rig.coordinator.preview(rig.request("p-1"))
        await rig.waitForScreen()

        XCTAssertEqual(rig.presenter.presented.first?.template, OtpAppearance().resolved(for: .code))
        XCTAssertEqual(rig.templates.resolveCount, 0)
    }

    func testAPreviewCarriesTheHostLogoToTheScreenAndNeedsNoNetwork() async {
        let logo = UIImage(systemName: "lock.fill")
        rig.hasSession = false
        rig.coordinator.preview(rig.request("p-1"), template: Self.hostTemplate, logo: logo)
        await rig.waitForScreen()

        XCTAssertTrue(rig.presenter.presented.first?.hostLogo === logo)
        XCTAssertEqual(rig.presenter.presented.first?.template.imageUrl, "", "the logo is not a URL")
        XCTAssertEqual(rig.templates.resolveCount, 0)
        XCTAssertEqual(rig.sessionLookups, 0)
        XCTAssertTrue(rig.server.listCalls.isEmpty)
    }

    func testAPreviewWithoutALogoAndARealRequestCarryNoLogo() async {
        rig.coordinator.preview(rig.request("p-1"))
        await rig.waitForScreen()
        XCTAssertNil(rig.presenter.presented.first?.hostLogo)
        rig.presenter.tap(.primary)
        await rig.settle()

        rig.server.setList([rig.request("m-1")])
        rig.coordinator.hint(messageId: "m-1", trigger: .push)
        await rig.waitForScreen()
        XCTAssertNil(rig.presenter.presented.last?.hostLogo, "a real request never takes a host image")
    }

    func testRealRequestWithMismatchedMetadataUsesLocalAppearanceAndResponds() async {
        var cached = OtpTemplate.builtInDefault
        cached.title = "Cached"
        rig.templates.result = (cached, .cache)
        rig.coordinator.appearance = OtpAppearance(title: "Host")
        rig.server.setList([rig.request("m-1", templateId: "t-1", version: 3)])
        rig.coordinator.hint(messageId: "m-1", trigger: .push)
        await rig.waitForScreen()

        XCTAssertEqual(rig.presenter.presented.first?.template.title, "Host")
        XCTAssertEqual(rig.templates.resolveCount, 0)
        XCTAssertFalse(rig.eventNames.contains("templateResolved"))
        rig.coordinator.appearance = OtpAppearance(title: "Updated")
        XCTAssertEqual(rig.presenter.presented.first?.template.title, "Host")
        rig.presenter.tap(.primary)
        await rig.waitForResponds(1)
        XCTAssertEqual(rig.server.respondCalls.first?.result, OtpResult.confirmed)
        #if DEBUG
        let (_, source) = await rig.coordinator.fetchTemplate(templateId: "t-1", version: 3)
        XCTAssertEqual(source, .cache)
        XCTAssertEqual(rig.templates.resolveCount, 1)
        XCTAssertTrue(rig.eventNames.contains("templateResolved"))
        #endif
    }

    func testAnIdentityChangeClosesAPreview() async {
        rig.coordinator.preview(rig.request("p-1"))
        await rig.waitForScreen()

        rig.coordinator.identityChanged()

        XCTAssertNil(rig.presenter.shownId)
        XCTAssertTrue(rig.coordinator.entries.isEmpty)
        XCTAssertTrue(rig.timer.live.isEmpty, "the expiry timer is cancelled")
        XCTAssertTrue(rig.remover.removed.isEmpty, "a preview has no notification to remove")
        XCTAssertTrue(rig.server.respondCalls.isEmpty)
    }
}
