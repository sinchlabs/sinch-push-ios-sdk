import UIKit
import UserNotifications
import XCTest

@_spi(OtpPreview) @testable import SinchPushSDK

/// The OTP hooks of `DefaultSinchPush`: an OTP push is a hint for the coordinator and goes no further.
@MainActor
final class OtpPushHooksTests: XCTestCase {
    private var otp: OtpRig!
    private var rig: RelayTestHarness!
    private var handler: RoutingHandlerStub!
    private var push: DefaultSinchPush!
    private var inApp: InAppControllerStub!
    private var restoreCalls = 0

    override func setUp() async throws {
        try await super.setUp()
        otp = OtpRig()
        rig = RelayTestHarness(owner: "app-1|jwt-project|user-1")
        handler = RoutingHandlerStub()
        inApp = InAppControllerStub()
        push = DefaultSinchPush(pushNotificationHandler: handler, inAppPresenter: inApp,
                                socketManager: rig.manager, relaySettings: rig.settings,
                                otpCoordinator: otp.coordinator, restoreOtpSession: { [unowned self] in
            restoreCalls += 1
            otp.hasSession = true
            otp.coordinator.sessionSet(ownerKey: OtpRig.owner)
        })
    }

    private func userInfo(_ id: String? = "m-1") -> [AnyHashable: Any] {
        var info: [AnyHashable: Any] = [
            "aps": ["alert": ["title": "Verification request", "body": "Open the app to continue"]],
            "owner": "sinch", "sinch.push.kind": "otp", "sinch.push.subscriber_id": "sub-1",
        ]
        if let id { info["sinch.push.message_id"] = id }
        return info
    }

    private func willPresent(_ info: [AnyHashable: Any], isRemote: Bool = true) -> UNNotificationPresentationOptions? {
        push.handleWillPresent(userInfo: info, requestIdentifier: "apns-1", hasSound: true, isRemote: isRemote)
    }

    private func respond(_ info: [AnyHashable: Any], action: String = UNNotificationDefaultActionIdentifier,
                         isRemote: Bool = true) -> IsHandled {
        push.handleResponse(userInfo: info, requestIdentifier: "apns-1", actionIdentifier: action, isRemote: isRemote)
    }

    private func assertNothingReachedGenericCode(file: StaticString = #filePath, line: UInt = #line) {
        XCTAssertTrue(handler.willPresentPayloads.isEmpty, file: file, line: line)
        XCTAssertTrue(handler.handledPayloads.isEmpty, file: file, line: line)
        XCTAssertTrue(inApp.payloads.isEmpty, file: file, line: line)
    }

    /// S1 over APNs: the fallback needs the push's subscriber id to be the current subscription's.
    func testTheDemoFallbackRunsOnlyForTheCurrentSubscribersPush() async {
        otp.coordinator.demoFallback = OtpDemoFallback { (.builtInDefault, nil) }
        otp.server.setList(.failure(GrpcWebError.grpcStatus(code: GrpcWebStatus.unimplemented, message: nil)))

        otp.subscriberId = "another-user"
        XCTAssertEqual(willPresent(userInfo("m-A")), [])
        await waitUntil { self.otp.eventNames == ["listFailed"] }
        await otp.settle()
        XCTAssertNil(otp.coordinator.entry("m-A"), "a push of another subscriber adopts nothing")

        otp.subscriberId = "sub-1"
        XCTAssertEqual(willPresent(userInfo("m-B")), [])
        await otp.waitForScreen()
        XCTAssertEqual(otp.presenter.shownId, "m-B")
    }

    func testAForegroundOtpPushShowsNoBannerAndIsAHint() async {
        otp.server.setList([otp.request("m-1")])

        XCTAssertEqual(willPresent(userInfo()), [])

        await otp.waitForScreen()
        XCTAssertEqual(otp.server.listCalls, ["m-1"])
        XCTAssertEqual(otp.eventNames.first, "received(push)")
        assertNothingReachedGenericCode()
    }

    func testABackgroundOtpPushIsAHintListedWhenTheAppBecomesActive() async {
        otp.isActive = false
        otp.server.setList([otp.request("m-1")])

        XCTAssertTrue(push.handleNotification(userInfo()))
        await otp.settle()
        XCTAssertTrue(otp.server.listCalls.isEmpty)

        otp.foreground()
        await otp.waitForScreen()
        assertNothingReachedGenericCode()
    }

    func testATapListsThatRequestAtOnceEvenOnAColdLaunch() async {
        otp.isActive = false
        otp.hasSession = false
        otp.coordinator.lastOwner = nil
        otp.coordinator.appearance = OtpAppearance(title: "Startup title")
        otp.server.setList([otp.request("m-1")])

        XCTAssertTrue(respond(userInfo()))
        XCTAssertEqual(restoreCalls, 1)

        await otp.waitForLists(1)
        XCTAssertEqual(otp.server.listCalls, ["m-1"])
        otp.foreground()
        await otp.waitForScreen()
        XCTAssertEqual(otp.presenter.presented.first?.template.title, "Startup title")
        assertNothingReachedGenericCode()
    }

    func testADismissActionDoesNothing() async {
        XCTAssertTrue(respond(userInfo(), action: UNNotificationDismissActionIdentifier))
        await otp.settle()
        XCTAssertTrue(otp.server.listCalls.isEmpty)
        assertNothingReachedGenericCode()
    }

    func testALocalNotificationNeverFeedsTheCoordinator() async {
        _ = willPresent(userInfo(), isRemote: false)
        _ = respond(userInfo(), isRemote: false)
        await otp.settle()
        XCTAssertTrue(otp.server.listCalls.isEmpty)
        XCTAssertEqual(handler.willPresentPayloads.count, 1, "the normal path")
        XCTAssertEqual(handler.handledPayloads.count, 1)
    }

    func testDisabledTakesTheNormalPath() async {
        otp.coordinator.isEnabled = false

        XCTAssertEqual(willPresent(userInfo()), [.badge, .banner, .list])
        XCTAssertTrue(respond(userInfo()))
        _ = push.handleNotification(userInfo())
        await otp.settle()

        XCTAssertTrue(otp.server.listCalls.isEmpty)
        XCTAssertEqual(handler.willPresentPayloads.count, 1)
        XCTAssertEqual(handler.handledPayloads.count, 2)
    }

    func testAnOtpPushWithoutAMessageIdTakesTheNormalPath() async {
        XCTAssertEqual(willPresent(userInfo(nil)), [.badge, .banner, .list])
        await otp.settle()
        XCTAssertTrue(otp.server.listCalls.isEmpty)
    }

    func testAPayloadWithoutTheOwnerOrSubscriberIdIsNotAHintAndKeepsItsBanner() async {
        let base = userInfo()
        var noOwner = base; noOwner["owner"] = nil
        var wrongOwner = base; wrongOwner["owner"] = "other"
        var noSubscriber = base; noSubscriber["sinch.push.subscriber_id"] = nil
        var emptySubscriber = base; emptySubscriber["sinch.push.subscriber_id"] = ""
        let cases = [noOwner, wrongOwner, noSubscriber, emptySubscriber]

        for info in cases {
            XCTAssertEqual(willPresent(info), [.badge, .banner, .list], "banner kept: \(info.keys)")
            XCTAssertTrue(respond(info))
            XCTAssertFalse(SinchOtp.isOtpNotification(info))
        }
        await otp.settle()
        XCTAssertTrue(otp.server.listCalls.isEmpty, "not consumed")
        XCTAssertEqual(handler.willPresentPayloads.count, cases.count, "the generic path")
        XCTAssertEqual(handler.handledPayloads.count, cases.count)
    }

    func testAnOrdinaryPushIsNotAHint() async {
        let ordinary: [AnyHashable: Any] = ["aps": ["alert": "Hi"], "sinch.push.message_id": "m-7"]
        XCTAssertEqual(willPresent(ordinary), [.badge, .banner, .list])
        await otp.settle()
        XCTAssertTrue(otp.server.listCalls.isEmpty)
    }

    func testTheOtpSwitchOffMeansIsOtpNotificationStillRecognisesThePush() {
        XCTAssertTrue(SinchOtp.isOtpNotification(userInfo()))
        XCTAssertFalse(SinchOtp.isOtpNotification(["sinch.push.kind": "chat"]))
    }
}
