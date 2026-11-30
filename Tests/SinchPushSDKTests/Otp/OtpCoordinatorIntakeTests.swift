import UIKit
import XCTest

@testable import SinchPushSDK

/// How requests come in: hints, taps, foreground, session. Every channel ends in a list; the oldest pending request
/// is shown first.
@MainActor
final class OtpCoordinatorIntakeTests: XCTestCase {
    private var rig: OtpRig!

    override func setUp() async throws {
        try await super.setUp()
        rig = OtpRig()
    }

    func testAHintWhileActiveListsFilteredAndShowsTheOldest() async {
        rig.server.setList([rig.request("m-1", version: 4), rig.request("m-2")])

        rig.coordinator.hint(messageId: "m-1", trigger: .push)
        await rig.waitForScreen()

        XCTAssertEqual(rig.server.listCalls, ["m-1"])
        XCTAssertEqual(rig.presenter.shownId, "m-1", "the oldest first, one at a time")
        XCTAssertEqual(rig.presenter.presented.count, 1)
        XCTAssertEqual(rig.presenter.presented.first?.request.templateVersion, 4)
        XCTAssertEqual(rig.templates.resolveCount, 0)
        XCTAssertEqual(rig.eventNames, ["received(push)", "received(push)", "shown"])
    }

    func testTheReceivedEventNeverCarriesTheCode() async {
        rig.server.setList([rig.request("m-1", code: "482913")])
        rig.coordinator.hint(messageId: "m-1", trigger: .relay)
        await rig.waitForScreen()

        for case .received(let request, let trigger) in rig.events {
            XCTAssertNil(request.code)
            XCTAssertEqual(trigger, .relay)
        }
        XCTAssertEqual(rig.presenter.presented.first?.request.code, "482913", "the screen has it")
    }

    func testTheNextRequestIsShownWhenTheFirstIsAnswered() async {
        rig.server.setList([rig.request("m-1"), rig.request("m-2")])
        rig.coordinator.hint(messageId: "m-1", trigger: .push)
        await rig.waitForScreen()

        rig.presenter.tap(.primary)
        await rig.waitForScreen(count: 2)

        XCTAssertEqual(rig.presenter.shownId, "m-2")
    }

    func testAHintWhileInactiveListsNothingUntilTheAppIsActive() async {
        rig.isActive = false
        rig.server.setList([rig.request("m-1")])

        rig.coordinator.hint(messageId: "m-1", trigger: .push)
        await rig.settle()
        XCTAssertTrue(rig.server.listCalls.isEmpty)
        XCTAssertTrue(rig.presenter.presented.isEmpty)

        rig.foreground()
        await rig.waitForScreen()

        XCTAssertEqual(rig.server.listCalls.count, 1)
        XCTAssertNil(rig.server.listCalls[0], "unfiltered")
    }

    func testTwoForegroundsWithin30SecondsListOnce() async {
        rig.foreground()
        await rig.waitForLists(1)

        rig.now = rig.now.addingTimeInterval(29)
        rig.foreground()
        await rig.settle()
        XCTAssertEqual(rig.server.listCalls.count, 1)

        rig.now = rig.now.addingTimeInterval(2)
        rig.foreground()
        await rig.waitForLists(2)
        XCTAssertEqual(rig.server.listCalls.map { $0 == nil }, [true, true])
    }

    func testAWaitingHintOverridesTheThrottle() async {
        rig.foreground()
        await rig.waitForLists(1)

        rig.isActive = false
        rig.coordinator.hint(messageId: "m-9", trigger: .push)
        rig.foreground()
        await rig.waitForLists(2)

        XCTAssertNil(rig.server.listCalls[1], "the waiting hint makes the next foreground list unfiltered")
    }

    func testARefreshListsAtOnceIgnoringTheThrottle() async {
        rig.foreground()
        await rig.waitForLists(1)
        rig.coordinator.refresh()
        await rig.waitForLists(2)
        XCTAssertEqual(rig.eventNames, [])
    }

    func testATapOnAColdLaunchWithoutASessionListsOnceTheSessionIsSet() async {
        rig.isActive = false
        rig.hasSession = false
        rig.server.setList([rig.request("m-1")])

        rig.coordinator.tap(messageId: "m-1")
        await rig.settle()
        XCTAssertTrue(rig.server.listCalls.isEmpty)

        rig.hasSession = true
        rig.coordinator.sessionSet(ownerKey: "app|project|user-a")
        await rig.waitForLists(1)
        XCTAssertEqual(rig.server.listCalls, ["m-1"], "the hint that waited, not an unfiltered list")
        XCTAssertTrue(rig.presenter.presented.isEmpty, "not shown while the app is not active")

        rig.foreground()
        await rig.waitForScreen()
        XCTAssertEqual(rig.presenter.shownId, "m-1")
    }

    func testATapListsAtOnceWhateverTheActivityAndTheThrottle() async {
        rig.foreground()
        await rig.waitForLists(1)
        rig.isActive = false

        rig.coordinator.tap(messageId: "m-3")
        await rig.waitForLists(2)

        XCTAssertEqual(rig.server.listCalls[1], "m-3")
    }

    func testASessionSetListsOnceWhenActive() async {
        rig.coordinator.sessionSet(ownerKey: "app|project|user-a")
        await rig.waitForLists(1)
        XCTAssertNil(rig.server.listCalls[0])

        rig.isActive = false
        rig.coordinator.sessionSet(ownerKey: "app|project|user-a")
        await rig.settle()
        XCTAssertEqual(rig.server.listCalls.count, 1, "not while inactive")
    }

    func testATokenRefreshSessionSetWithin30SecondsDoesNotListAgain() async {
        rig.coordinator.sessionSet(ownerKey: "app|project|user-a")
        await rig.waitForLists(1)

        rig.now = rig.now.addingTimeInterval(10)
        rig.coordinator.sessionSet(ownerKey: "app|project|user-a")
        await rig.settle()
        XCTAssertEqual(rig.server.listCalls.count, 1, "the same user's session again within 30 s")

        rig.coordinator.sessionSet(ownerKey: "app|project|user-b")
        await rig.waitForLists(2)
        XCTAssertNil(rig.server.listCalls[1], "another user lists at once")
    }

    func testAFilteredListThatDoesNotReturnTheIdClosesItsScreen() async {
        rig.server.setList([rig.request("m-1")])
        rig.coordinator.hint(messageId: "m-1", trigger: .push)
        await rig.waitForScreen()

        rig.server.setList([])
        rig.coordinator.hint(messageId: "m-1", trigger: .push)
        await waitUntil { self.rig.eventNames.contains("withdrawn") }

        XCTAssertNil(rig.presenter.shownId)
        XCTAssertTrue(rig.coordinator.pendingRequests.isEmpty)
        XCTAssertTrue(rig.server.respondCalls.isEmpty, "nothing is sent")
    }

    func testAnUnfilteredListRemovesWhatItNoLongerReturnsAndKeepsPreviews() async {
        rig.coordinator.simulate(rig.request("sim-1", mode: .approve))
        rig.server.setList([rig.request("m-1"), rig.request("m-2")])
        rig.coordinator.refresh()
        await waitUntil { self.rig.coordinator.pendingRequests.count == 3 }

        rig.server.setList([rig.request("m-2")])
        rig.coordinator.refresh()
        await waitUntil { self.rig.eventNames.contains("withdrawn") }

        XCTAssertEqual(Set(rig.coordinator.pendingRequests.map(\.messageId)), ["sim-1", "m-2"])
    }

    func testAFilteredListLeavesOtherRequestsAlone() async {
        rig.server.setList([rig.request("m-1"), rig.request("m-2")])
        rig.coordinator.refresh()
        await waitUntil { self.rig.coordinator.pendingRequests.count == 2 }

        rig.server.setList([rig.request("m-2")])
        rig.coordinator.hint(messageId: "m-2", trigger: .push)
        await rig.settle()

        XCTAssertEqual(rig.coordinator.pendingRequests.count, 2)
    }

    func testARequestAlreadyExpiredOnArrivalIsNotAdopted() async {
        rig.server.setList([rig.request("m-1", expiresIn: -1)])
        rig.coordinator.hint(messageId: "m-1", trigger: .push)
        await rig.waitForLists(1)
        await rig.settle()

        XCTAssertTrue(rig.coordinator.pendingRequests.isEmpty)
        XCTAssertTrue(rig.events.isEmpty)
        XCTAssertTrue(rig.presenter.presented.isEmpty)
    }

    func testAnAnsweredRequestIsNotShownAgainByALaterList() async {
        rig.server.setList([rig.request("m-1")])
        rig.coordinator.hint(messageId: "m-1", trigger: .push)
        await rig.waitForScreen()
        rig.presenter.tap(.cancel)
        await rig.waitForResponds(1)

        rig.coordinator.refresh()
        await rig.waitForLists(2)
        await rig.settle()

        XCTAssertEqual(rig.presenter.presented.count, 1)
    }

    func testAListFailureEmitsAnEventAndIsNotRetried() async {
        rig.server.setList(.failure(GrpcWebError.grpcStatus(code: GrpcWebStatus.unavailable, message: "down")))
        rig.coordinator.hint(messageId: "m-1", trigger: .push)
        await waitUntil { self.rig.eventNames == ["listFailed"] }
        await rig.settle()

        XCTAssertEqual(rig.server.listCalls.count, 1)
        XCTAssertTrue(rig.timer.live.isEmpty)
        if case .listFailed(let reason) = rig.events.first { XCTAssertEqual(reason, "rpc_unavailable") }
    }

    func testTheSameHintTwiceListsOnce() async {
        rig.server.holdLists(true)
        rig.coordinator.hint(messageId: "m-1", trigger: .push)
        rig.coordinator.hint(messageId: "m-1", trigger: .push)
        await rig.waitForLists(1)
        await rig.settle()
        XCTAssertEqual(rig.server.listCalls.count, 1)

        rig.server.holdLists(false)
        rig.server.releaseLists()
        await rig.settle()
        rig.coordinator.hint(messageId: "m-1", trigger: .push)
        await rig.waitForLists(2)
    }

    func testDisabledSwitchesEveryIntakeOff() async {
        rig.coordinator.isEnabled = false
        rig.coordinator.hint(messageId: "m-1", trigger: .push)
        rig.coordinator.tap(messageId: "m-1")
        rig.coordinator.refresh()
        rig.foreground()
        await rig.settle()
        XCTAssertTrue(rig.server.listCalls.isEmpty)
    }

    func testAnotherOwnerInTheSessionIsAnotherUser() async {
        rig.server.setList([rig.request("m-1")])
        rig.coordinator.sessionSet(ownerKey: "app|project|user-a")
        await waitUntil { self.rig.coordinator.pendingRequests.count == 1 }

        rig.coordinator.sessionSet(ownerKey: "app|project|user-a")
        await rig.settle()
        XCTAssertEqual(rig.coordinator.pendingRequests.count, 1, "a token refresh of the same user keeps everything")

        rig.server.setList([])
        rig.coordinator.sessionSet(ownerKey: "app|project|user-b")
        await rig.waitForLists(2)
        await rig.settle()
        XCTAssertTrue(rig.coordinator.pendingRequests.isEmpty)
        XCTAssertNil(rig.presenter.shownId)
    }

    func testAListWhoseServerCallThrowsAnIdentityMismatchAdoptsAndShowsNothing() async {
        rig.server.setList(.failure(OtpIdentityMismatch()))
        rig.coordinator.hint(messageId: "m-1", trigger: .push)
        await rig.waitForLists(1)
        await waitUntil { self.rig.eventNames == ["listFailed"] }

        XCTAssertTrue(rig.coordinator.pendingRequests.isEmpty)
        XCTAssertTrue(rig.presenter.presented.isEmpty)
        if case .listFailed(let reason) = rig.events.first { XCTAssertEqual(reason, "identity_mismatch") }
    }

    func testAFilteredHintWithASessionButNoOwnerWaitsAndAnUnfilteredListResetsTheThrottle() async {
        rig.coordinator.lastOwner = nil
        rig.coordinator.hint(messageId: "m-1", trigger: .push)
        await rig.settle()
        XCTAssertTrue(rig.server.listCalls.isEmpty, "no owner yet: nothing is sent")
        XCTAssertEqual(rig.coordinator.waitingHints.map(\.messageId), ["m-1"])

        rig.coordinator.refresh()
        await rig.settle()
        XCTAssertTrue(rig.server.listCalls.isEmpty)
        XCTAssertNil(rig.coordinator.lastListAt)

        rig.coordinator.sessionSet(ownerKey: "app|project|user-a")
        await rig.waitForLists(1)
        XCTAssertEqual(rig.server.listCalls, ["m-1"])
    }

    // MARK: - Overlapping lists

    func testANewerOmissionWithdrawsARowAdoptedWhileItWasInFlight() async {
        let request = rig.request("x-1")
        rig.server.holdLists(true)
        rig.server.queueLists([request], [])
        rig.coordinator.refresh()
        await rig.waitForLists(1)
        rig.coordinator.hint(messageId: request.messageId, trigger: .push)
        await rig.waitForLists(2)

        rig.server.releaseList(call: 0)
        await waitUntil { self.rig.coordinator.pendingRequests.count == 1 }
        rig.server.releaseList(call: 1)
        await waitUntil { self.rig.coordinator.pendingRequests.isEmpty }
        XCTAssertTrue(rig.eventNames.contains("withdrawn"))
    }

    func testAnOlderListDoesNotBringBackWhatANewerUnfilteredListFoundAbsent() async {
        let missing = rig.request("x-1")
        rig.server.holdLists(true)
        rig.server.queueLists([missing], [])
        rig.coordinator.refresh()  // list 1, older: returns x
        await rig.waitForLists(1)
        rig.coordinator.refresh()  // list 2, newer: returns nothing
        await rig.waitForLists(2)

        rig.server.releaseList(call: 1)
        await rig.settle()
        rig.server.releaseList(call: 0)
        await rig.settle()

        XCTAssertTrue(rig.coordinator.pendingRequests.isEmpty, "x was absent in the newer response")
        XCTAssertTrue(rig.events.isEmpty)
    }

    func testAnOlderListDoesNotBringBackWhatANewerFilteredListFoundAbsent() async {
        let missing = rig.request("x-1")
        rig.server.holdLists(true)
        rig.server.queueLists([missing], [])
        rig.coordinator.refresh()
        await rig.waitForLists(1)
        rig.coordinator.hint(messageId: "x-1", trigger: .push)
        await rig.waitForLists(2)
        XCTAssertEqual(rig.server.listCalls, [nil, "x-1"])

        rig.server.releaseList(call: 1)
        await rig.settle()
        rig.server.releaseList(call: 0)
        await rig.settle()

        XCTAssertTrue(rig.coordinator.pendingRequests.isEmpty)
    }

    func testANewerListThatReturnsTheRequestAdoptsItWhateverTheOrderOfCompletion() async {
        let missing = rig.request("x-1")
        rig.server.holdLists(true)
        rig.server.queueLists([], [missing])
        rig.coordinator.refresh()  // older: nothing
        await rig.waitForLists(1)
        rig.coordinator.refresh()  // newer: x
        await rig.waitForLists(2)

        rig.server.releaseList(call: 1)
        await waitUntil { self.rig.coordinator.pendingRequests.count == 1 }
        rig.server.releaseList(call: 0)
        await rig.settle()

        XCTAssertEqual(rig.coordinator.pendingRequests.map(\.messageId), ["x-1"], "the older list does not withdraw it")
    }

    func testAnOlderOmissionCannotWithdrawAnExistingRequestConfirmedByANewerList() async {
        let request = rig.request("x-1")
        let id = request.messageId
        let coordinator = rig.coordinator!
        _ = coordinator.adopt(request, simulated: false, trigger: .refresh)
        rig.server.holdLists(true)
        rig.server.queueLists([], [request], [], [request])

        coordinator.refresh()
        await rig.waitForLists(1)
        coordinator.hint(messageId: id, trigger: .push)
        await rig.waitForLists(2)
        XCTAssertEqual(rig.server.listCalls, [nil, id])

        rig.server.releaseList(call: 1)
        await waitUntil { !coordinator.listsInFlight.contains(id) }
        XCTAssertEqual(coordinator.filteredCoverage[id]?.present, true)

        rig.server.releaseList(call: 0)
        await waitUntil { coordinator.newestFull != nil }
        XCTAssertEqual(coordinator.newestFull?.ids, [])
        XCTAssertEqual(coordinator.pendingRequests.map(\.messageId), [id])
        XCTAssertFalse(rig.eventNames.contains("withdrawn"))

        coordinator.hint(messageId: id, trigger: .push)
        await rig.waitForLists(3)
        coordinator.refresh()
        await rig.waitForLists(4)
        XCTAssertEqual(rig.server.listCalls, [nil, id, id, nil])

        rig.server.releaseList(call: 3)
        await waitUntil { coordinator.newestFull?.ids == [id] }

        rig.server.releaseList(call: 2)
        await waitUntil { !coordinator.listsInFlight.contains(id) }
        XCTAssertEqual(coordinator.pendingRequests.map(\.messageId), [id])
        XCTAssertFalse(rig.eventNames.contains("withdrawn"))
    }

}
