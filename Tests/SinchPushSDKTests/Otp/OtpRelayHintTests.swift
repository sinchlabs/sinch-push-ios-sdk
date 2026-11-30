import XCTest
@testable import SinchPushSDK

@MainActor
final class OtpRelayHintTests: XCTestCase {
    func testRelayDeliversHintWithoutGenericPresentation() async {
        let relay = RelayTestHarness()
        let published = PublisherCollector(relay.manager.messageSubject)
        let otp = OtpRig()
        otp.server.setList([otp.request("otp-1")])
        relay.manager.onOtpHint = { message in
            otp.coordinator.hint(messageId: OtpPushHint.messageId(metadata: message.metadata) ?? message.id,
                                 trigger: .relay)
        }
        relay.manager.setOtpIntakeEnabled(true)
        relay.start()
        await relay.handshake()

        relay.deliverMessage(id: "relay-1", metadata: [
            "owner": "sinch", "sinch.push.kind": "otp", "sinch.push.subscriber_id": "sub-1",
            "sinch.push.message_id": "otp-1"
        ])
        await otp.waitForScreen()

        XCTAssertEqual(otp.server.listCalls, ["otp-1"])
        XCTAssertEqual(otp.eventNames, ["received(relay)", "shown"])
        XCTAssertTrue(published.values.isEmpty)
        XCTAssertTrue(relay.manager.client.currentPendingMessages.isEmpty)
        XCTAssertTrue(relay.presenter.posted.isEmpty)
        XCTAssertEqual(relay.factory.current?.reports.map(\.messageID), ["relay-1"])
    }
}
