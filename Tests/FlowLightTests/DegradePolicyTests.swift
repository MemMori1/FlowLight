import XCTest
@testable import FlowLightKit

final class DegradePolicyTests: XCTestCase {
    func testHealthyNoDegrade() {
        XCTAssertEqual(DegradePolicy().evaluate(lateDelta: 0, consecutiveFailures: 0), .none)
        XCTAssertEqual(DegradePolicy().evaluate(lateDelta: 4, consecutiveFailures: 2), .none)
    }

    func testLateSpikeDegrades() {
        XCTAssertEqual(DegradePolicy().evaluate(lateDelta: 5, consecutiveFailures: 0), .degrade)
        XCTAssertEqual(DegradePolicy().evaluate(lateDelta: 100, consecutiveFailures: 0), .degrade)
    }

    func testConsecutiveFailuresDegrade() {
        XCTAssertEqual(DegradePolicy().evaluate(lateDelta: 0, consecutiveFailures: 3), .degrade)
    }
}
