import XCTest
@testable import ItsytvCore

final class AppleTVManagerPairingTests: XCTestCase {
    func testPairingStateDoesNotExpireAsAConnectionAttempt() {
        XCTAssertFalse(AppleTVManager.connectAttemptShouldExpire(status: .pairing, linkReady: false))
    }

    func testConnectingStateStillExpiresWhenNoProtocolStateArrived() {
        XCTAssertTrue(AppleTVManager.connectAttemptShouldExpire(status: .connecting, linkReady: false))
    }

    func testConnectedCompanionLinkDoesNotExpireDuringVerification() {
        XCTAssertFalse(AppleTVManager.connectAttemptShouldExpire(status: .connecting, linkReady: true))
    }
}
