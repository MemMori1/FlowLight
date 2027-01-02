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
    func testWatchdogNoDegradeWhenP50WithinBudget() {
        // 全屏源塌陷场景：迟到很多但 p50 24ms << 预算 41.7ms，不降级
        var g = WatchdogGate()
        for i in 0..<5 {
            XCTAssertFalse(g.shouldDegrade(lateDelta: 20, secondsSinceStart: 60 + Double(i),
                                           secondsSinceLastDegrade: 60,
                                           interpP50Ms: 24, pairBudgetMs: 41.7))
        }
        // p50 逼近预算（真跟不上）：连续 2 秒超阈值降级
        var h = WatchdogGate()
        XCTAssertFalse(h.shouldDegrade(lateDelta: 20, secondsSinceStart: 60,
                                       secondsSinceLastDegrade: 60,
                                       interpP50Ms: 40, pairBudgetMs: 41.7))
        XCTAssertTrue(h.shouldDegrade(lateDelta: 20, secondsSinceStart: 61,
                                      secondsSinceLastDegrade: 60,
                                      interpP50Ms: 40, pairBudgetMs: 41.7))
        // p50 未知：旧行为
        var k = WatchdogGate()
        XCTAssertFalse(k.shouldDegrade(lateDelta: 20, secondsSinceStart: 60,
                                       secondsSinceLastDegrade: 60))
        XCTAssertTrue(k.shouldDegrade(lateDelta: 20, secondsSinceStart: 61,
                                      secondsSinceLastDegrade: 60))
    }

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
