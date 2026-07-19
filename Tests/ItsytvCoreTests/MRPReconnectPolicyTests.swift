import XCTest
@testable import ItsytvCore

final class MRPReconnectPolicyTests: XCTestCase {
    func testRetriesUseBoundedExponentialBackoff() {
        XCTAssertEqual(AppleTVManager.mrpRetryDelay(forAttempt: 1), 1)
        XCTAssertEqual(AppleTVManager.mrpRetryDelay(forAttempt: 2), 2)
        XCTAssertEqual(AppleTVManager.mrpRetryDelay(forAttempt: 3), 4)
        XCTAssertNil(AppleTVManager.mrpRetryDelay(forAttempt: 4))
    }

    func testInvalidRetryAttemptsAreRejected() {
        XCTAssertNil(AppleTVManager.mrpRetryDelay(forAttempt: 0))
        XCTAssertNil(AppleTVManager.mrpRetryDelay(forAttempt: -1))
    }
}
