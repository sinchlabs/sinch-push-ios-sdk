import UIKit
import XCTest

@_spi(OtpPreview) @testable import SinchPushSDK

/// The demo fallback (D34) for a server without the OTP API: off by default, `UNIMPLEMENTED` only.
@MainActor
final class OtpCoordinatorDemoFallbackTests: XCTestCase {
    private var rig: OtpRig!
    private let hostTemplate = OtpTemplate(
        templateId: "host", version: 7, backgroundColor: "#112233", title: "Host title", subtitle: "Host subtitle",
        imageUrl: "https://example.com/never.png",
        primaryButton: .init(color: "#00AA00", text: "Yes", style: .filled),
        cancelButton: .init(color: "#AA0000", text: "No", style: .outlined))
    private let hostLogo = UIImage()

    override func setUp() async throws {
        try await super.setUp()
        rig = OtpRig()
    }

    private func enableFallback() {
        let template = hostTemplate
        let logo = hostLogo
        rig.coordinator.demoFallback = OtpDemoFallback { (template, logo) }
    }

    /// What a hint of the current subscriber carries.
    private func demo(_ mode: OtpMode? = nil, subscriber: String? = "sub-1") -> OtpDemoHint {
        OtpDemoHint(mode: mode, subscriberId: subscriber)
    }

    private func unimplementedList() {
        rig.server.setList(.failure(GrpcWebError.grpcStatus(code: GrpcWebStatus.unimplemented, message: "no otp")))
    }

    func testWithoutAFallbackUnimplementedChangesNothing() async {
        unimplementedList()
        rig.coordinator.hint(messageId: "m-1", trigger: .push, demo: demo(.approve))
        await waitUntil { self.rig.eventNames == ["listFailed"] }
        await rig.settle()

        XCTAssertTrue(rig.presenter.presented.isEmpty)
        XCTAssertNil(rig.coordinator.entry("m-1"))
        XCTAssertEqual(rig.eventNames, ["listFailed"])
    }

    func testUnimplementedAdoptsARealCodeRequestWithARandomSixDigitCode() async throws {
        enableFallback()
        unimplementedList()
        // The payload's own code is never read: only the mode is carried.
        let payloadCode = "482913"
        let payload: [AnyHashable: Any] = ["sinch.push.otp.mode": "code", "sinch.push.otp.code": payloadCode]
        rig.coordinator.hint(messageId: "m-1", trigger: .push,
                             demo: demo(OtpPushHint.demoMode(payload)))
        await rig.waitForScreen()

        let shown = try XCTUnwrap(rig.presenter.presented.first)
        XCTAssertEqual(shown.request.mode, .code)
        let code = try XCTUnwrap(shown.request.code)
        XCTAssertEqual(code.count, 6)
        XCTAssertTrue(code.allSatisfy { $0.isASCII && $0.isNumber })
        XCTAssertNotEqual(code, payloadCode)
        XCTAssertEqual(shown.request.expiresAt, rig.now.addingTimeInterval(120))
        XCTAssertNil(shown.request.templateId)
        XCTAssertFalse(try XCTUnwrap(rig.coordinator.entry("m-1")).simulated, "a real entry")
        XCTAssertEqual(Array(rig.eventNames.prefix(2)), ["listFailed", "received(push)"], "the failure shows first")
        for case .received(let request, _) in rig.events { XCTAssertNil(request.code) }
    }

    func testTheModeComesFromThePayloadAndApproveHasNoCode() async throws {
        enableFallback()
        unimplementedList()
        rig.coordinator.hint(messageId: "m-2", trigger: .relay,
                             demo: demo(OtpPushHint.demoMode(metadata: ["sinch.push.otp.mode": "approve"])))
        await rig.waitForScreen()

        let shown = try XCTUnwrap(rig.presenter.presented.first)
        XCTAssertEqual(shown.request.mode, .approve)
        XCTAssertNil(shown.request.code)
        XCTAssertEqual(rig.eventNames.dropFirst().first, "received(relay)")
        XCTAssertNil(OtpPushHint.demoMode([:]), "no key, no mode")
        XCTAssertEqual(OtpPushHint.demoMode(["sinch.push.otp.mode": "anything"]), .code)
    }

    func testATapAlsoFallsBack() async {
        enableFallback()
        unimplementedList()
        rig.coordinator.tap(messageId: "m-3", demo: demo())
        await rig.waitForScreen()

        XCTAssertEqual(rig.presenter.shownId, "m-3")
        XCTAssertEqual(Array(rig.eventNames.prefix(2)), ["listFailed", "received(tap)"])
    }

    func testOtherErrorCodesGetNoFallback() async {
        enableFallback()
        for code in [GrpcWebStatus.unavailable, GrpcWebStatus.unauthenticated, GrpcWebStatus.permissionDenied,
                     GrpcWebStatus.internalError, GrpcWebStatus.notFound] {
            rig.server.setList(.failure(GrpcWebError.grpcStatus(code: code, message: "x")))
            rig.coordinator.hint(messageId: "m-\(code)", trigger: .push, demo: demo())
        }
        await waitUntil { self.rig.events.count == 5 }
        await rig.settle()

        XCTAssertTrue(rig.presenter.presented.isEmpty)
        XCTAssertTrue(rig.coordinator.entries.isEmpty)
        XCTAssertEqual(Set(rig.eventNames), ["listFailed"])
    }

    func testAnUnfilteredListNeverFallsBack() async {
        enableFallback()
        unimplementedList()
        rig.coordinator.refresh()
        await waitUntil { self.rig.eventNames == ["listFailed"] }
        await rig.settle()

        XCTAssertTrue(rig.coordinator.entries.isEmpty)
    }

    func testASuccessfulListNeverUsesTheFallback() async {
        enableFallback()
        rig.server.setList([rig.request("m-1", code: "654321")])
        rig.coordinator.hint(messageId: "m-1", trigger: .push, demo: demo())
        await rig.waitForScreen()

        XCTAssertEqual(rig.presenter.presented.first?.request.code, "654321")
        XCTAssertEqual(rig.eventNames.first, "received(push)")
    }

    func testListUnimplementedUsesExplicitFallbackBranding() async throws {
        enableFallback()
        unimplementedList()
        rig.templates.result = (.builtInDefault, .defaultAfterFailure("rpc_unimplemented"))
        rig.coordinator.hint(messageId: "m-1", trigger: .push, demo: demo())
        await rig.waitForScreen()

        let shown = try XCTUnwrap(rig.presenter.presented.first)
        XCTAssertEqual(shown.template.title, "Host title")
        XCTAssertEqual(shown.template.imageUrl, "", "the host image URL is dropped")
        XCTAssertTrue(shown.hostLogo === hostLogo)
        XCTAssertEqual(rig.templates.resolveCount, 0)
        XCTAssertFalse(rig.eventNames.contains("templateResolved"))
    }

    func testMissingStatusNeverAdoptsSyntheticRequest() async {
        enableFallback()
        for sawResponse in [true, false] {
            rig.server.setList(.failure(GrpcWebError.missingStatus(sawResponseMessage: sawResponse)))
            rig.coordinator.hint(messageId: "m-\(sawResponse)", trigger: .push, demo: demo())
            await rig.settle()
        }
        XCTAssertEqual(rig.eventNames, ["listFailed", "listFailed"])
        XCTAssertTrue(rig.coordinator.entries.isEmpty)
        XCTAssertTrue(rig.presenter.presented.isEmpty)
        XCTAssertTrue(rig.server.respondCalls.isEmpty)
    }

    func testSuccessfulListUsesLocalBrandingWithFallbackEnabled() async throws {
        enableFallback()
        rig.coordinator.appearance = OtpAppearance(title: "Local title")
        rig.server.setList([rig.request("m-1")])
        var real = hostTemplate
        real.title = "Network title"
        rig.templates.result = (real, .network)
        rig.coordinator.hint(messageId: "m-1", trigger: .push)
        await rig.waitForScreen()

        let shown = try XCTUnwrap(rig.presenter.presented.first)
        XCTAssertEqual(shown.template.title, "Local title")
        XCTAssertNil(shown.hostLogo)
        XCTAssertEqual(rig.templates.resolveCount, 0)
    }

    func testTheFallbackAnswerGoesThroughRespondOtp() async {
        enableFallback()
        unimplementedList()
        rig.server.script(.failure(GrpcWebError.grpcStatus(code: GrpcWebStatus.unimplemented, message: "no otp")))
        rig.coordinator.hint(messageId: "m-1", trigger: .push, demo: demo())
        await rig.waitForScreen()

        rig.presenter.tap(.primary)
        await rig.waitForResponds(1)
        await waitUntil { self.rig.eventNames.last == "answered(failed(\"rpc_unimplemented\"))" }

        XCTAssertEqual(rig.server.respondCalls.map(\.id), ["m-1"])
        XCTAssertEqual(rig.server.respondCalls.map(\.result), [OtpResult.confirmed])
        XCTAssertEqual(rig.coordinator.jobs.count, 0, "no retry: the job is settled")
    }

    // MARK: - Security review: S1, S2, S4, S5

    /// S1: a notification of user A, tapped after user B signed in, must not show or answer A's message id.
    func testAHintOfAnotherSubscriberGetsNoFallback() async {
        enableFallback()
        unimplementedList()
        rig.subscriberId = "sub-B"
        rig.coordinator.tap(messageId: "m-A", demo: demo(subscriber: "sub-A"))
        await waitUntil { self.rig.eventNames == ["listFailed"] }
        await rig.settle()

        XCTAssertNil(rig.coordinator.entry("m-A"))
        XCTAssertTrue(rig.presenter.presented.isEmpty)
        XCTAssertEqual(rig.eventNames, ["listFailed"])
    }

    func testAHintWithoutAMatchableSubscriberGetsNoFallback() async {
        enableFallback()
        unimplementedList()
        rig.coordinator.hint(messageId: "m-1", trigger: .push, demo: demo(subscriber: nil))
        rig.coordinator.hint(messageId: "m-2", trigger: .push, demo: nil)
        rig.subscriberId = nil
        rig.coordinator.hint(messageId: "m-3", trigger: .push, demo: demo())
        await waitUntil { self.rig.events.count == 3 }
        await rig.settle()

        XCTAssertTrue(rig.coordinator.entries.isEmpty, "no subscriber id on the hint, or none known here")
    }

    func testTheHintCarriesTheSubscriberIdOfThePayloadAndTheFrame() {
        let payload: [AnyHashable: Any] = ["sinch.push.subscriber_id": "sub-9", "sinch.push.otp.mode": "approve"]
        XCTAssertEqual(OtpPushHint.demoHint(payload), OtpDemoHint(mode: .approve, subscriberId: "sub-9"))
        XCTAssertEqual(OtpPushHint.demoHint(metadata: ["sinch.push.subscriber_id": "sub-8"]),
                       OtpDemoHint(mode: nil, subscriberId: "sub-8"))
    }

    /// S2: the server lists the request after a fallback adopted it: the real one is shown, not blocked.
    func testASuccessfulListSupersedesAnOpenFallbackEntry() async throws {
        enableFallback()
        unimplementedList()
        rig.coordinator.hint(messageId: "m-1", trigger: .push, demo: demo())
        await rig.waitForScreen()
        XCTAssertTrue(try XCTUnwrap(rig.coordinator.entry("m-1")).isFallback)

        rig.server.setList([rig.request("m-1", code: "654321")])
        rig.coordinator.hint(messageId: "m-1", trigger: .push, demo: demo())
        await rig.waitForScreen(count: 2)
        await rig.settle()

        let entry = try XCTUnwrap(rig.coordinator.entry("m-1"))
        XCTAssertFalse(entry.isFallback)
        XCTAssertEqual(entry.request.code, "654321")
        XCTAssertEqual(rig.coordinator.entries.count, 1)
        XCTAssertEqual(rig.presenter.presented.last?.request.code, "654321")
    }

    func testASuccessfulListForgetsALocallyAnsweredFallback() async throws {
        enableFallback()
        unimplementedList()
        rig.server.script(.failure(GrpcWebError.grpcStatus(code: GrpcWebStatus.unimplemented, message: "no otp")))
        rig.coordinator.hint(messageId: "m-1", trigger: .push, demo: demo())
        await rig.waitForScreen()
        rig.presenter.tap(.primary)
        await rig.waitForResponds(1)
        XCTAssertEqual(rig.coordinator.terminal["m-1"]?.isFallback, true)

        rig.server.setList([rig.request("m-1", code: "654321")])
        rig.coordinator.hint(messageId: "m-1", trigger: .push, demo: demo())
        await waitUntil { self.rig.coordinator.entry("m-1") != nil }

        XCTAssertNil(rig.coordinator.terminal["m-1"])
        XCTAssertEqual(rig.coordinator.entry("m-1")?.request.code, "654321")
    }

    func testARealAnsweredRequestStaysTerminal() async {
        rig.server.setList([rig.request("m-1")])
        rig.coordinator.hint(messageId: "m-1", trigger: .push, demo: demo())
        await rig.waitForScreen()
        rig.presenter.tap(.primary)
        await rig.waitForResponds(1)

        rig.coordinator.hint(messageId: "m-1", trigger: .push, demo: demo())
        await waitUntil { self.rig.server.listCalls.count >= 2 }
        await rig.settle()

        XCTAssertNil(rig.coordinator.entry("m-1"), "an answered real request is not shown again")
    }

    /// N2: a fallback answer that waits for a connection is not sent once the real row superseded it.
    func testAFallbackAnswerWaitingForTheSessionIsNotSentAfterARealRowSupersedesIt() async throws {
        enableFallback()
        unimplementedList()
        rig.coordinator.hint(messageId: "m-1", trigger: .push, demo: demo())
        await rig.waitForScreen()

        rig.gatesSessionLookups = true
        rig.presenter.tap(.primary)   // the answer's job waits for the session
        await rig.settle()
        XCTAssertEqual(rig.coordinator.jobs.count, 1)
        rig.gatesSessionLookups = false

        rig.server.setList([rig.request("m-1", code: "654321")])
        rig.coordinator.hint(messageId: "m-1", trigger: .push, demo: demo())
        await waitUntil { self.rig.coordinator.entry("m-1") != nil }
        XCTAssertTrue(rig.coordinator.jobs.isEmpty, "the real row dropped the fallback's job")

        rig.releaseSessionLookups()
        await rig.settle()

        XCTAssertTrue(rig.server.respondCalls.isEmpty, "the stale fallback answer was not sent")
        XCTAssertFalse(rig.eventNames.contains { $0.hasPrefix("answered") }, "and it settles no event")
    }

    /// N4: a slow filtered list that fails with `UNIMPLEMENTED` adopts nothing after a newer list succeeded.
    func testASlowUnimplementedListAdoptsNoFallbackAfterANewerListSucceeded() async {
        enableFallback()
        rig.server.holdLists(true)
        rig.server.queueList(.failure(GrpcWebError.grpcStatus(code: GrpcWebStatus.unimplemented, message: "no otp")))   // call 0: slow
        rig.server.queueList(.success([]))                                                 // call 1: full list, omits m-1
        rig.coordinator.hint(messageId: "m-1", trigger: .push, demo: demo())
        await rig.waitForLists(1)
        rig.coordinator.refresh()
        await rig.waitForLists(2)

        rig.server.releaseList(call: 1)
        await rig.settle()
        rig.server.releaseList(call: 0)
        await rig.settle()

        XCTAssertNil(rig.coordinator.entry("m-1"))
        XCTAssertTrue(rig.presenter.presented.isEmpty)
        XCTAssertEqual(rig.eventNames, ["listFailed"])
    }

    /// S5: an inactive hint keeps no mode; a later hint of the same id without one gets the default.
    func testAnInactiveHintsModeDoesNotLeakIntoALaterHint() async throws {
        enableFallback()
        unimplementedList()
        rig.isActive = false
        rig.coordinator.hint(messageId: "m-1", trigger: .push, demo: demo(.approve))
        await rig.settle()
        XCTAssertTrue(rig.eventNames.isEmpty, "inactive: no list yet")

        rig.isActive = true
        rig.coordinator.hint(messageId: "m-1", trigger: .push, demo: demo())
        await rig.waitForScreen()

        XCTAssertEqual(try XCTUnwrap(rig.presenter.presented.first).request.mode, .code)
    }

    func testAModeWaitsWithAHintThatWaitsForASession() async throws {
        enableFallback()
        unimplementedList()
        rig.hasSession = false
        rig.coordinator.tap(messageId: "m-1", demo: demo(.approve))
        await waitUntil { !self.rig.coordinator.waitingHints.isEmpty }
        XCTAssertEqual(rig.coordinator.waitingHints.first?.demo, demo(.approve))

        rig.hasSession = true
        rig.coordinator.sessionSet(ownerKey: OtpRig.owner)
        await rig.waitForScreen()

        XCTAssertEqual(try XCTUnwrap(rig.presenter.presented.first).request.mode, .approve)
    }

    /// S4: no payload logs an OTP code, a complete hint logs nothing.
    func testThePayloadLogNeverCarriesAnOtpCode() {
        let incomplete: [AnyHashable: Any] = ["owner": "sinch", "sinch.push.kind": "otp",
                                              "sinch.push.otp.code": "482913", "other": "kept"]
        let shown = OtpPushHint.loggable(incomplete)
        XCTAssertEqual(shown?["other"] as? String, "kept")
        XCTAssertNil(shown?["sinch.push.otp.code"])
        XCTAssertNil(OtpPushHint.loggable(["sinch.push.otp.code": "1"])?["sinch.push.otp.code"])

        var complete = incomplete
        complete["sinch.push.subscriber_id"] = "sub-1"
        XCTAssertNil(OtpPushHint.loggable(complete), "a complete hint is not logged")
    }
}
