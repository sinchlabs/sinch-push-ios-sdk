import XCTest

@testable import SinchPushSDK

/// A host callback (delegate or event listener) that logs out synchronously: nothing of the old identity goes on
/// after that, and an answer given just before is never sent under the new one.
@MainActor
final class OtpCoordinatorReentrancyTests: XCTestCase {
    func testDelegateInstalledWhileScreenIsQueuedOwnsPresentation() async {
        let rig = OtpRig()
        let delegate = FakeOtpDelegate()
        rig.coordinator.preview(rig.request("p-1"))
        rig.coordinator.delegate = delegate
        await rig.settle()

        XCTAssertEqual(delegate.received.map(\.requestId), ["p-1"])
        XCTAssertTrue(rig.presenter.presented.isEmpty)
        XCTAssertEqual(rig.templates.resolveCount, 0)
    }

    private final class LoggingOutDelegate: SinchOtpDelegate {
        var onReceived: ((OtpRequest) -> Void)?
        var onClosed: ((String) -> Void)?
        var onExpired: ((String) -> Void)?
        private(set) var expired: [String] = []
        private(set) var received: [String] = []
        private(set) var closed: [String] = []
        func otpRequestReceived(_ request: OtpRequest) {
            received.append(request.messageId)
            onReceived?(request)
        }
        func otpRequestClosed(requestId: String) {
            closed.append(requestId)
            onClosed?(requestId)
        }
        func otpRequestExpired(requestId: String) {
            expired.append(requestId)
            onExpired?(requestId)
        }
    }

    private var rig: OtpRig!
    private var delegate: LoggingOutDelegate!

    override func setUp() async throws {
        try await super.setUp()
        rig = OtpRig()
        delegate = LoggingOutDelegate()
        rig.coordinator.delegate = delegate
    }

    /// The host logs out; the next user's session arrives.
    private func logOut() {
        rig.coordinator.identityChanged()
        rig.coordinator.lastOwner = OtpRig.owner
    }

    func testOtpRequestClosedOfAnIdentityChangeSeesTheResetComplete() async {
        rig.server.setList([rig.request("m-1"), rig.request("m-2")])
        rig.coordinator.refresh()
        await waitUntil { self.delegate.received == ["m-1", "m-2"] }
        let epochBefore = rig.coordinator.epoch
        var seen: [(pending: Int, owner: String?, epoch: UInt64)] = []
        delegate.onClosed = { [unowned self] _ in
            seen.append((rig.coordinator.pendingRequests.count, rig.coordinator.lastOwner, rig.coordinator.epoch))
            // The host changes the identity again from inside the callback.
            if seen.count == 1 { rig.coordinator.identityChanged() }
        }

        rig.coordinator.identityChanged()

        XCTAssertEqual(delegate.closed, ["m-1", "m-2"], "both are told, once")
        XCTAssertEqual(seen.first?.pending, 0)
        XCTAssertNil(seen.first?.owner)
        XCTAssertGreaterThan(seen.first?.epoch ?? 0, epochBefore)
        XCTAssertTrue(rig.coordinator.pendingRequests.isEmpty)
        XCTAssertNil(rig.coordinator.lastOwner)
        XCTAssertTrue(rig.coordinator.waitingHints.isEmpty)
        XCTAssertTrue(rig.coordinator.listsInFlight.isEmpty)
    }

    func testALogoutInOtpRequestClosedDuringAListAdoptsAndHandsOffNothingMore() async {
        rig.server.setList([rig.request("m-1")])
        rig.coordinator.refresh()
        await waitUntil { self.delegate.received == ["m-1"] }

        delegate.onClosed = { [unowned self] _ in logOut() }
        rig.server.setList([rig.request("m-2"), rig.request("m-3")])
        rig.coordinator.refresh()
        await rig.waitForLists(2)
        await rig.settle()

        XCTAssertEqual(delegate.closed, ["m-1"])
        XCTAssertEqual(delegate.received, ["m-1"], "m-2 and m-3 are not handed off")
        XCTAssertTrue(rig.coordinator.pendingRequests.isEmpty, "m-2 and m-3 are not adopted")
        XCTAssertEqual(rig.eventNames, ["received(refresh)", "delegated"], "no received, no withdrawn after the logout")
    }

    func testALogoutInOtpRequestReceivedStopsTheHandOffOfTheNextEntry() async {
        delegate.onReceived = { [unowned self] _ in logOut() }
        rig.server.setList([rig.request("m-1"), rig.request("m-2")])
        rig.coordinator.refresh()
        await waitUntil { self.delegate.received.count == 1 }
        await rig.settle()

        XCTAssertEqual(delegate.received, ["m-1"], "the second pending entry is not handed off")
        XCTAssertTrue(rig.coordinator.pendingRequests.isEmpty)
    }

    func testAListThatOmitsTwoPendingRequestsHandsOffNeitherWhenOneExpires() async {
        rig.isActive = false
        rig.server.setList([rig.request("a", expiresIn: 60), rig.request("b", expiresIn: 600)])
        rig.coordinator.refresh()
        await waitUntil { self.rig.coordinator.pendingRequests.count == 2 }

        rig.isActive = true
        rig.now = rig.now.addingTimeInterval(100)
        rig.server.setList([])
        rig.coordinator.refresh()
        await waitUntil { self.rig.eventNames.contains("withdrawn") }
        await rig.settle()

        XCTAssertTrue(delegate.received.isEmpty && delegate.closed.isEmpty && delegate.expired.isEmpty,
                      "neither was handed off, so the host hears nothing")
        XCTAssertEqual(rig.eventNames, ["received(refresh)", "received(refresh)", "expired", "withdrawn"])
        XCTAssertTrue(rig.coordinator.pendingRequests.isEmpty)
    }

    func testALogoutInTheFirstOmissionCalloutStillClosesTheOtherHandedOffRequestOnce() async {
        rig.server.setList([rig.request("a"), rig.request("b")])
        rig.coordinator.refresh()
        await waitUntil { self.delegate.received == ["a", "b"] }

        delegate.onClosed = { [unowned self] id in if id == "a" { logOut() } }
        rig.server.setList([])
        rig.coordinator.refresh()
        await waitUntil { self.delegate.closed.count >= 2 }
        await rig.settle()

        XCTAssertEqual(delegate.closed, ["a", "b"], "a once from its callout, b once from the logout")
        XCTAssertTrue(delegate.expired.isEmpty)
        XCTAssertTrue(rig.coordinator.unannounced.isEmpty)
    }

    func testEachOmittedHandedOffRequestGetsExactlyOneCalloutWhenNobodyLogsOut() async {
        rig.server.setList([rig.request("a"), rig.request("b")])
        rig.coordinator.refresh()
        await waitUntil { self.delegate.received == ["a", "b"] }

        rig.server.setList([])
        rig.coordinator.refresh()
        await waitUntil { self.delegate.closed.count >= 2 }
        await rig.settle()

        XCTAssertEqual(delegate.closed, ["a", "b"])
        XCTAssertTrue(delegate.expired.isEmpty)
        XCTAssertTrue(rig.coordinator.unannounced.isEmpty)
    }

    func testTheExpiredCallbackSeesTheOtherOmissionAlreadyReconciled() async {
        rig.server.setList([rig.request("a", expiresIn: 60), rig.request("b", expiresIn: 600)])
        rig.coordinator.refresh()
        await waitUntil { self.delegate.received == ["a", "b"] }

        var pendingInCallback: [String]?
        delegate.onExpired = { [unowned self] _ in
            pendingInCallback = rig.coordinator.pendingRequests.map(\.messageId)
        }
        rig.now = rig.now.addingTimeInterval(100)
        rig.server.setList([])
        rig.coordinator.refresh()
        await waitUntil { self.delegate.closed == ["b"] }

        XCTAssertEqual(delegate.expired, ["a"])
        XCTAssertEqual(pendingInCallback, [], "b was already withdrawn when the host heard of a")
    }

    func testALogoutInACallbackWhileAnsweringSendsNoRespondOtp() async {
        // m-1 is on the SDK screen, m-2 waits; the host takes over delivery and logs out when it gets m-2.
        rig.coordinator.delegate = nil
        rig.server.setList([rig.request("m-1"), rig.request("m-2")])
        rig.coordinator.refresh()
        await rig.waitForScreen()
        rig.coordinator.delegate = delegate
        delegate.onReceived = { [unowned self] _ in logOut() }

        rig.presenter.tap(.primary)  // answers m-1; `dispatch()` hands m-2 over; the host logs out inside
        await rig.settle()

        XCTAssertEqual(delegate.received, ["m-2"])
        XCTAssertTrue(rig.server.respondCalls.isEmpty, "A's answer is never sent under B")
        XCTAssertTrue(rig.timer.live.isEmpty, "no retry either")
        XCTAssertFalse(rig.eventNames.contains { $0.hasPrefix("answered") })
    }
}
