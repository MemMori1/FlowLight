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

extension DegradePolicyTests {
    func testRecoveryGateCooldownAndHealthyStreak() {
        var g = RecoveryGate()
        // 冷却 20 秒内不恢复（哪怕健康）
        for _ in 0..<15 {
            XCTAssertFalse(g.shouldRecover(badDelta: 0, secondsSinceLastDegrade: 10))
        }
        // 冷却后连续 10 秒健康才恢复
        for i in 0..<9 {
            XCTAssertFalse(g.shouldRecover(badDelta: 0, secondsSinceLastDegrade: 21 + Double(i)))
        }
        XCTAssertTrue(g.shouldRecover(badDelta: 1, secondsSinceLastDegrade: 31))
        // 不健康一秒清零计数
        var h = RecoveryGate()
        for i in 0..<9 {
            XCTAssertFalse(h.shouldRecover(badDelta: 0, secondsSinceLastDegrade: 21 + Double(i)))
        }
        XCTAssertFalse(h.shouldRecover(badDelta: 5, secondsSinceLastDegrade: 31))
        XCTAssertFalse(h.shouldRecover(badDelta: 0, secondsSinceLastDegrade: 32))
    }
}
