import XCTest

@testable import SinchPushSDK

/// Answering, the RespondOtp job and its retry, expiry, the delegate path and a change of user.
@MainActor
final class OtpCoordinatorAnswerTests: XCTestCase {
    private var rig: OtpRig!

    override func setUp() async throws {
        try await super.setUp()
        rig = OtpRig()
    }

    /// A request on the screen.
    private func showRequest(_ id: String = "m-1", mode: OtpMode = .code, expiresIn: TimeInterval = 300) async {
        let shown = rig.presenter.presented.count
        rig.server.setList([rig.request(id, mode: mode, expiresIn: expiresIn)])
        rig.coordinator.hint(messageId: id, trigger: .push)
        await rig.waitForScreen(count: shown + 1)
    }

    private func answered(_ outcome: OtpAnswerOutcome) -> Bool {
        rig.events.contains { if case .answered(_, _, let value) = $0 { value == outcome } else { false } }
    }

    // MARK: - Outcomes

    func testAcceptedClosesTheScreenSendsTheConfirmationAndRemovesTheNotification() async {
        await showRequest()
        rig.presenter.tap(.primary)

        XCTAssertNil(rig.presenter.shownId, "closed at once, before the server answers")
        await rig.waitForResponds(1)
        await waitUntil { self.answered(.accepted) }

        XCTAssertEqual(rig.server.respondCalls.map(\.id), ["m-1"])
        XCTAssertEqual(rig.server.respondCalls.map(\.result), ["CONFIRMED"], "the code text never travels back (D11)")
        XCTAssertEqual(rig.remover.removed, ["m-1"])
    }

    func testTheNotificationGoesWhenTheAnswerIsAcceptedNotWhenTheServerSettles() async {
        rig.server.holdResponds(true)
        await showRequest()

        rig.presenter.tap(.primary)

        XCTAssertEqual(rig.remover.removed, ["m-1"], "removed at answer time")
        await rig.waitForResponds(1)
        XCTAssertEqual(rig.remover.removed, ["m-1"], "still once while the respond is held")
        rig.server.holdResponds(false)
        rig.server.releaseResponds()
        await waitUntil { self.answered(.accepted) }
        XCTAssertEqual(rig.remover.removed, ["m-1"], "and once after it settles")
    }

    func testATapListThatReturnsNothingRemovesTheNotificationAndAPushHintListDoesNot() async {
        rig.server.setList([])
        rig.coordinator.hint(messageId: "p-1", trigger: .push)
        await rig.waitForLists(1)
        await rig.settle()
        XCTAssertTrue(rig.remover.removed.isEmpty, "a push hint keeps what is delivered")

        rig.coordinator.tap(messageId: "t-1")
        await rig.waitForLists(2)
        await waitUntil { self.rig.remover.removed == ["t-1"] }
        await rig.settle()
        XCTAssertEqual(rig.remover.removed, ["t-1"])
    }

    func testATapThatJoinsAPushHintListInFlightKeepsItsIntent() async {
        rig.server.setList([])
        rig.server.holdLists(true)
        rig.coordinator.hint(messageId: "j-1", trigger: .push)
        await rig.waitForLists(1)
        rig.coordinator.tap(messageId: "j-1")
        await rig.settle()
        XCTAssertEqual(rig.server.listCalls.count, 1, "the tap joined the list in flight")

        rig.server.holdLists(false)
        rig.server.releaseLists()
        await waitUntil { self.rig.remover.removed == ["j-1"] }
    }

    func testATapThatJoinsAPushHintWaitingForASessionKeepsItsIntent() async {
        rig.hasSession = false
        rig.server.setList([])
        rig.coordinator.hint(messageId: "w-1", trigger: .push)
        await rig.settle()
        rig.coordinator.tap(messageId: "w-1")
        await rig.settle()
        XCTAssertTrue(rig.server.listCalls.isEmpty)

        rig.hasSession = true
        rig.coordinator.sessionSet(ownerKey: "app|project|user-a")
        await waitUntil { self.rig.remover.removed == ["w-1"] }
    }

    func testAPushHintAfterAWaitingTapDoesNotDowngradeIt() async {
        rig.hasSession = false
        rig.server.setList([])
        rig.coordinator.tap(messageId: "w-2")
        await rig.settle()
        rig.coordinator.hint(messageId: "w-2", trigger: .push)
        await rig.settle()

        rig.hasSession = true
        rig.coordinator.sessionSet(ownerKey: "app|project|user-a")
        await waitUntil { self.rig.remover.removed == ["w-2"] }
    }

    func testATapListThatReturnsNothingRemovesTheNotificationOfAnAlreadyTerminalId() async {
        await showRequest()
        rig.presenter.tap(.primary)
        await rig.waitForResponds(1)
        XCTAssertEqual(rig.remover.removed, ["m-1"], "removed once when it was answered")

        rig.server.setList([])
        rig.coordinator.tap(messageId: "m-1")
        await waitUntil { self.rig.remover.removed == ["m-1", "m-1"] }
    }

    func testCancelSendsCancelledAndApproveSendsApproved() async {
        await showRequest("m-1", mode: .approve)
        rig.presenter.tap(.primary)
        await rig.waitForResponds(1)
        XCTAssertEqual(rig.server.respondCalls.last?.result, "APPROVED")

        await showRequest("m-2", mode: .approve)
        rig.presenter.tap(.cancel)
        await rig.waitForResponds(2)
        XCTAssertEqual(rig.server.respondCalls.last?.result, "CANCELLED")
    }

    func testAlreadyAnsweredAndExpiredFromTheServerEndTheJob() async {
        for (outcome, expected) in [(OtpServerOutcome.alreadyAnswered, OtpAnswerOutcome.alreadyAnswered),
                                    (.expired, .expired)] {
            rig = OtpRig()
            rig.server.script(.success(outcome))
            await showRequest()
            rig.presenter.tap(.primary)
            await waitUntil { self.answered(expected) }
            await rig.settle()
            XCTAssertEqual(rig.server.respondCalls.count, 1, "\(expected): no retry")
            XCTAssertTrue(rig.timer.live.isEmpty)
        }
    }

    func testInvalidArgumentAndNotFoundCloseTheJobWithoutARetry() async {
        for (code, reason) in [(GrpcWebStatus.invalidArgument, "invalid_argument"), (GrpcWebStatus.notFound, "not_found")] {
            rig = OtpRig()
            rig.server.script(.failure(GrpcWebError.grpcStatus(code: code, message: "no")))
            await showRequest()
            rig.presenter.tap(.primary)
            await waitUntil { self.answered(.rejected(reason)) }
            await rig.settle()

            XCTAssertEqual(rig.server.respondCalls.count, 1)
            XCTAssertTrue(rig.timer.live.isEmpty, "no retry timer")
            XCTAssertEqual(rig.remover.removed, ["m-1"])
        }
    }

    func testAnUnexpectedServerCodeIsFailedWithoutARetry() async {
        rig.server.script(.failure(GrpcWebError.grpcStatus(code: GrpcWebStatus.permissionDenied, message: "no")))
        await showRequest()
        rig.presenter.tap(.primary)
        await waitUntil { self.answered(.failed("rpc_permission_denied")) }
        XCTAssertTrue(rig.timer.live.isEmpty)
    }

    func testATransientFailureIsRetriedWithABackoffUntilItSucceeds() async {
        rig.server.script(.failure(GrpcWebError.grpcStatus(code: GrpcWebStatus.unavailable, message: "down")),
                          .failure(GrpcWebError.grpcStatus(code: GrpcWebStatus.deadlineExceeded, message: "slow")),
                          .success(.accepted))
        await showRequest()
        rig.presenter.tap(.primary)

        await waitUntil { self.rig.timer.live.contains { $0.seconds == 2 } }
        rig.timer.fireLatest()
        await rig.waitForResponds(2)
        await waitUntil { self.rig.timer.live.contains { $0.seconds == 4 } }
        rig.timer.fireLatest()
        await rig.waitForResponds(3)
        await waitUntil { self.answered(.accepted) }

        XCTAssertEqual(Set(rig.server.respondCalls.map(\.result)), ["CONFIRMED"])
    }

    func testNoSessionIsTransientAndTheForegroundRetriesAtOnce() async {
        await showRequest()
        rig.hasSession = false
        rig.presenter.tap(.primary)
        await waitUntil { self.rig.timer.live.contains { $0.seconds == 2 } }
        XCTAssertTrue(rig.server.respondCalls.isEmpty)

        rig.hasSession = true
        rig.foreground()
        await rig.waitForResponds(1)
        await waitUntil { self.answered(.accepted) }
    }

    func testATransientFailureIsGivenUpAtTheExpiry() async {
        rig.server.script(.failure(GrpcWebError.grpcStatus(code: GrpcWebStatus.unavailable, message: "down")))
        await showRequest(expiresIn: 3)
        rig.presenter.tap(.primary)

        await waitUntil { self.rig.timer.live.contains { $0.seconds == 2 } }
        rig.now = rig.now.addingTimeInterval(2)
        rig.timer.fireLatest()
        await rig.waitForResponds(2)
        // The backoff never goes past `expiresAt`: 4 s would, 1 s is what is left.
        await waitUntil { self.rig.timer.live.contains { $0.seconds == 1 } }

        rig.now = rig.now.addingTimeInterval(1)
        rig.timer.fireLatest()
        await waitUntil { self.answered(.failed("expired_before_sent")) }

        XCTAssertEqual(rig.server.respondCalls.count, 2, "nothing is sent after the expiry")
        XCTAssertTrue(rig.timer.live.isEmpty)
    }

    // MARK: - Local checks

    func testTheLocalChecks() async {
        XCTAssertEqual(rig.coordinator.respond(requestId: "nope", result: "CANCELLED"), .unknownRequest)

        await showRequest()
        XCTAssertEqual(rig.coordinator.respond(requestId: "m-1", result: "123456"), .invalidResult, "the code text")
        XCTAssertEqual(rig.coordinator.respond(requestId: "m-1", result: "APPROVED"), .invalidResult, "code mode")
        XCTAssertEqual(rig.coordinator.respond(requestId: "m-1", result: "EXPIRED"), .invalidResult, "never sent (D12)")
        XCTAssertEqual(rig.coordinator.respond(requestId: "m-1", result: ""), .invalidResult)
        XCTAssertTrue(rig.server.respondCalls.isEmpty)

        XCTAssertNil(rig.coordinator.respond(requestId: "m-1", result: "CONFIRMED"))
        XCTAssertEqual(rig.coordinator.respond(requestId: "m-1", result: "CANCELLED"), .alreadyAnswered)
        await rig.waitForResponds(1)
        await rig.settle()
        XCTAssertEqual(rig.server.respondCalls.count, 1)
    }

    func testAnAnswerAfterTheExpiryIsRefusedAndExpiresTheRequest() async {
        await showRequest()
        rig.now = rig.now.addingTimeInterval(301)

        XCTAssertEqual(rig.coordinator.respond(requestId: "m-1", result: "CONFIRMED"), .expired)

        XCTAssertNil(rig.presenter.shownId)
        XCTAssertTrue(rig.eventNames.contains("expired"))
        XCTAssertEqual(rig.coordinator.respond(requestId: "m-1", result: "CONFIRMED"), .expired)
        await rig.settle()
        XCTAssertTrue(rig.server.respondCalls.isEmpty)
    }

    // MARK: - Expiry

    func testTheExpiryTimerClosesTheScreenAndSendsNothing() async {
        await showRequest()
        XCTAssertEqual(rig.timer.live.first?.seconds, 300)

        rig.now = rig.now.addingTimeInterval(300)
        rig.timer.fireOldest()

        XCTAssertNil(rig.presenter.shownId)
        XCTAssertTrue(rig.eventNames.contains("expired"))
        XCTAssertEqual(rig.remover.removed, ["m-1"])
        await rig.settle()
        XCTAssertTrue(rig.server.respondCalls.isEmpty, "expiry is local (D12)")
    }

    func testTheExpiryOfOneRequestShowsTheNext() async {
        rig.server.setList([rig.request("m-1", expiresIn: 60), rig.request("m-2", expiresIn: 300)])
        rig.coordinator.refresh()
        await rig.waitForScreen()

        rig.now = rig.now.addingTimeInterval(60)
        rig.timer.fireOldest()
        await rig.waitForScreen(count: 2)

        XCTAssertEqual(rig.presenter.shownId, "m-2")
    }

    // MARK: - Delegate

    func testTheDelegateGetsTheRequestWithTheCodeAndNoTemplateIsFetched() async {
        let delegate = FakeOtpDelegate()
        rig.coordinator.delegate = delegate
        rig.server.setList([rig.request("m-1", code: "482913"), rig.request("m-2", mode: .approve)])

        rig.coordinator.hint(messageId: "m-1", trigger: .push)
        await waitUntil { delegate.received.count == 2 }

        XCTAssertEqual(delegate.received.map(\.messageId), ["m-1", "m-2"])
        XCTAssertEqual(delegate.received.first?.code, "482913")
        XCTAssertEqual(rig.templates.resolveCount, 0)
        XCTAssertTrue(rig.presenter.presented.isEmpty)
        XCTAssertEqual(rig.eventNames.filter { $0 == "delegated" }.count, 2)

        XCTAssertNil(rig.coordinator.respond(requestId: "m-1", result: "CONFIRMED"))
        await rig.waitForResponds(1)
        XCTAssertEqual(delegate.received.count, 2, "handed over once")
    }

    func testTheDelegateIsToldWhenAHandedOffRequestIsClosed() async {
        let delegate = FakeOtpDelegate()
        rig.coordinator.delegate = delegate
        rig.server.setList([rig.request("m-1", expiresIn: 60), rig.request("m-2"), rig.request("m-3")])
        rig.coordinator.refresh()
        await waitUntil { delegate.received.count == 3 }

        rig.now = rig.now.addingTimeInterval(60)
        rig.timer.fireOldest()
        XCTAssertEqual(delegate.expired, ["m-1"], "expiry calls otpRequestExpired")
        XCTAssertTrue(delegate.closed.isEmpty, "and not otpRequestClosed")

        rig.server.setList([rig.request("m-3")])
        rig.coordinator.refresh()
        await waitUntil { delegate.closed.count == 1 }
        XCTAssertEqual(delegate.closed, ["m-2"], "withdrawal calls otpRequestClosed")
        XCTAssertEqual(delegate.expired, ["m-1"], "and not otpRequestExpired")
    }

    func testAListThatOmitsAHandedOffRequestPastItsDeadlineExpiresItInsteadOfWithdrawing() async {
        let delegate = FakeOtpDelegate()
        rig.coordinator.delegate = delegate
        rig.server.setList([rig.request("m-1", expiresIn: 60)])
        rig.coordinator.refresh()
        await waitUntil { delegate.received.count == 1 }

        rig.now = rig.now.addingTimeInterval(61)
        rig.server.setList([])
        rig.coordinator.refresh()
        await waitUntil { self.rig.eventNames.contains("expired") }

        XCTAssertEqual(delegate.expired, ["m-1"])
        XCTAssertTrue(delegate.closed.isEmpty)
        XCTAssertFalse(rig.eventNames.contains("withdrawn"))
    }

    // MARK: - A change of user

    func testIdentityChangedClosesTheScreenAndTellsTheDelegate() async {
        await showRequest()
        rig.coordinator.identityChanged()

        XCTAssertNil(rig.presenter.shownId)
        XCTAssertTrue(rig.coordinator.pendingRequests.isEmpty)
        XCTAssertEqual(rig.remover.removed, ["m-1"])
        XCTAssertTrue(rig.timer.live.isEmpty, "the expiry timer is cancelled")

        let delegate = FakeOtpDelegate()
        let other = OtpRig()
        other.coordinator.delegate = delegate
        other.server.setList([other.request("d-1")])
        other.coordinator.refresh()
        await waitUntil { delegate.received.count == 1 }
        other.coordinator.identityChanged()
        XCTAssertEqual(delegate.closed, ["d-1"])
        XCTAssertTrue(delegate.expired.isEmpty)
    }

    func testAListInFlightForTheOldUserIsIgnored() async {
        rig.server.holdLists(true)
        rig.server.setList([rig.request("user-a-1")])
        rig.coordinator.hint(messageId: "user-a-1", trigger: .push)
        await rig.waitForLists(1)

        rig.coordinator.identityChanged()
        rig.server.releaseLists()
        await rig.settle()

        XCTAssertTrue(rig.coordinator.pendingRequests.isEmpty)
        XCTAssertTrue(rig.presenter.presented.isEmpty, "nothing of user A under B")
        XCTAssertTrue(rig.events.isEmpty)
    }

    func testARespondJobInFlightForTheOldUserIsIgnored() async {
        rig.server.holdResponds(true)
        await showRequest()
        rig.presenter.tap(.primary)
        await rig.waitForResponds(1)

        rig.coordinator.identityChanged()
        rig.server.script(.failure(GrpcWebError.grpcStatus(code: GrpcWebStatus.unavailable, message: "down")))
        rig.server.releaseResponds()
        await rig.settle()

        XCTAssertTrue(rig.timer.live.isEmpty, "no retry for the old user")
        XCTAssertFalse(rig.eventNames.contains { $0.hasPrefix("answered") }, "no event to the new user")
        XCTAssertEqual(rig.server.respondCalls.count, 1)
    }

    func testLogoutDuringDeliveryDropsBackoffAndPreventsPresentation() async {
        rig.server.script(.failure(GrpcWebError.grpcStatus(code: GrpcWebStatus.unavailable, message: "down")))
        await showRequest("m-1")
        rig.presenter.tap(.primary)
        await waitUntil { self.rig.timer.live.contains { $0.seconds == 2 } }

        rig.onEvent = { [weak rig] event in
            if case .received(let request, _) = event, request.messageId == "m-2" {
                rig?.coordinator.identityChanged()
            }
        }
        rig.server.setList([rig.request("m-2")])
        rig.coordinator.hint(messageId: "m-2", trigger: .push)
        await rig.settle()

        XCTAssertTrue(rig.timer.live.isEmpty)
        XCTAssertEqual(rig.presenter.presented.count, 1, "m-2 is never shown")
        XCTAssertEqual(rig.server.respondCalls.count, 1)
    }

    func testTheStateIsFreshAfterAChangeOfUser() async {
        rig.foreground()
        await rig.waitForLists(1)
        rig.isActive = false
        rig.coordinator.hint(messageId: "m-1", trigger: .push)
        rig.coordinator.identityChanged()
        rig.coordinator.lastOwner = OtpRig.owner  // the next user's session arrived

        rig.isActive = true
        rig.foreground()
        await rig.waitForLists(2)
        XCTAssertNil(rig.server.listCalls[1], "the throttle and the waiting hint were reset: a fresh unfiltered list")
    }

    // MARK: - Nothing keeps the code

    /// Whether any stored value of the coordinator (its entries, jobs, terminal ids ...; not the injected fakes)
    /// carries `needle`.
    private func coordinatorHolds(_ needle: String) -> Bool {
        func holds(_ value: Any, _ depth: Int = 0) -> Bool {
            if let text = value as? String { return text.contains(needle) }
            guard depth < 10 else { return false }
            return Mirror(reflecting: value).children.contains { holds($0.value, depth + 1) }
        }
        return Mirror(reflecting: rig.coordinator!).children.contains { $0.label != "deps" && holds($0.value) }
    }

    func testAnAnsweredRequestLeavesNothingWithItsCodeAndIsNotAdoptedAgain() async {
        rig.server.setList([rig.request("m-1", code: "482913")])
        rig.coordinator.hint(messageId: "m-1", trigger: .push)
        await rig.waitForScreen()
        XCTAssertTrue(coordinatorHolds("482913"), "the check can see a stored code")

        rig.server.holdResponds(true)
        rig.presenter.tap(.primary)
        await rig.waitForResponds(1)

        XCTAssertFalse(coordinatorHolds("482913"), "neither the entry nor the retry job keeps the code")
        XCTAssertTrue(rig.coordinator.entries.isEmpty)
        XCTAssertEqual(rig.coordinator.jobs.count, 1)

        rig.server.holdResponds(false)
        rig.server.releaseResponds()
        await waitUntil { self.answered(.accepted) }
        let events = rig.events.count
        rig.coordinator.refresh()
        await rig.waitForLists(2)
        await rig.settle()

        XCTAssertEqual(rig.events.count, events, "a later list does not adopt it again")
        XCTAssertTrue(rig.coordinator.pendingRequests.isEmpty)
        XCTAssertFalse(coordinatorHolds("482913"))
        XCTAssertEqual(rig.coordinator.respond(requestId: "m-1", result: "CONFIRMED"), .alreadyAnswered)
    }

    func testAnExpiredRequestLeavesNothingWithItsCodeAndRespondSaysExpired() async {
        rig.server.setList([rig.request("m-1", code: "482913")])
        rig.coordinator.hint(messageId: "m-1", trigger: .push)
        await rig.waitForScreen()

        rig.now = rig.now.addingTimeInterval(300)
        rig.timer.fireOldest()

        XCTAssertTrue(rig.eventNames.contains("expired"))
        XCTAssertTrue(rig.coordinator.entries.isEmpty)
        XCTAssertFalse(coordinatorHolds("482913"))

        let events = rig.events.count
        rig.coordinator.refresh()
        await rig.waitForLists(2)
        await rig.settle()
        XCTAssertEqual(rig.events.count, events)
        XCTAssertEqual(rig.coordinator.respond(requestId: "m-1", result: "CONFIRMED"), .expired)
    }

    func testTheTerminalIdsArePrunedPastTheirExpiryPlusTheKeepTime() async {
        await showRequest()
        rig.presenter.tap(.primary)
        await rig.waitForResponds(1)
        XCTAssertEqual(rig.coordinator.terminal.count, 1)

        rig.now = rig.now.addingTimeInterval(300 + OtpCoordinator.terminalKeep + 1)
        rig.server.setList([])
        rig.coordinator.refresh()
        await rig.waitForLists(2)
        await rig.settle()

        XCTAssertTrue(rig.coordinator.terminal.isEmpty)
        XCTAssertEqual(rig.coordinator.respond(requestId: "m-1", result: "CONFIRMED"), .unknownRequest)
    }
}
