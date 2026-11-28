import XCTest
@testable import ItsytvCore

final class AppleTVManagerPairingTests: XCTestCase {
    func testPairingStateDoesNotExpireAsAConnectionAttempt() {
        XCTAssertFalse(AppleTVManager.connectAttemptShouldExpire(status: .pairing))
    }

    func testConnectingStateStillExpiresWhenNoProtocolStateArrived() {
        XCTAssertTrue(AppleTVManager.connectAttemptShouldExpire(status: .connecting))
    }
}
