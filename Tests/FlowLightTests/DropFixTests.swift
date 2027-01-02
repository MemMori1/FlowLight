import XCTest
@testable import FlowLightKit

/// 2027-01-02 丢帧修复：强制倍率预算封顶 + 降级阶梯 + 看门狗持续判定 + warp 输出封顶。
final class DropFixTests: XCTestCase {

    func testForcedCapped60fpsSource() {
        // 屏幕源 60fps 强制 4×：目标 240 > 刷新率且超预算 → 封顶 120fps 实际 2×
        let p = FrameRatePlanner.forcedCapped(sourceFPS: 60, displayHz: 160, multiplier: 4)
        XCTAssertEqual(p.integerMultiplier, 2)
        XCTAssertEqual(p.targetFPS, 120, accuracy: 0.01)
        XCTAssertNotNil(p.note)
        // 3× 同理封顶 2×
        let q = FrameRatePlanner.forcedCapped(sourceFPS: 60, displayHz: 160, multiplier: 3)
        XCTAssertEqual(q.integerMultiplier, 2)
        // 2× 不封顶；120fps@160Hz 不整除 → 节拍提示（非封顶 note）
        let r = FrameRatePlanner.forcedCapped(sourceFPS: 60, displayHz: 160, multiplier: 2)
        XCTAssertEqual(r.integerMultiplier, 2)
        XCTAssertTrue(r.note?.contains("节拍") ?? false)
    }

    func testForcedCappedByDisplayHz() {
        // 30fps 源 60Hz 屏强制 4×：目标 120 呈现不出来 → 封顶 2×/60fps
        let p = FrameRatePlanner.forcedCapped(sourceFPS: 30, displayHz: 60, multiplier: 4)
        XCTAssertEqual(p.integerMultiplier, 2)
        XCTAssertEqual(p.targetFPS, 60, accuracy: 0.01)
        // 160Hz 屏 30fps 4× 目标 120 不封顶，但不整除 160 → 节拍提示
        let q = FrameRatePlanner.forcedCapped(sourceFPS: 30, displayHz: 160, multiplier: 4)
        XCTAssertEqual(q.integerMultiplier, 4)
        XCTAssertTrue(q.note?.contains("节拍") ?? false)
    }

    func testForcedDegradeLadder() {
        // 降级每升一级倍率降一档：4× → 3× → 2× → 直通
        XCTAssertEqual(FrameRatePlanner.forcedCapped(sourceFPS: 30, displayHz: 160, multiplier: 4, degradeLevel: 1).integerMultiplier, 3)
        XCTAssertEqual(FrameRatePlanner.forcedCapped(sourceFPS: 30, displayHz: 160, multiplier: 4, degradeLevel: 2).integerMultiplier, 2)
        XCTAssertTrue(FrameRatePlanner.forcedCapped(sourceFPS: 30, displayHz: 160, multiplier: 4, degradeLevel: 3).isPassthrough)
        XCTAssertTrue(FrameRatePlanner.forcedCapped(sourceFPS: 30, displayHz: 160, multiplier: 2, degradeLevel: 1).isPassthrough)
    }

    func testWatchdogGateGraceAndSustained() {
        var g = WatchdogGate()
        // 宽限 10 秒内再多迟到也不降级（冷启动）
        XCTAssertFalse(g.shouldDegrade(lateDelta: 100, secondsSinceStart: 8, secondsSinceLastDegrade: 100))
        // 宽限后单秒尖峰不降级，要连续 2 秒
        XCTAssertFalse(g.shouldDegrade(lateDelta: 100, secondsSinceStart: 11, secondsSinceLastDegrade: 100))
        XCTAssertTrue(g.shouldDegrade(lateDelta: 100, secondsSinceStart: 12, secondsSinceLastDegrade: 100))
        // 降级后计数清零；冷却期内不重复降级
        XCTAssertFalse(g.shouldDegrade(lateDelta: 100, secondsSinceStart: 13, secondsSinceLastDegrade: 1))
        XCTAssertFalse(g.shouldDegrade(lateDelta: 100, secondsSinceStart: 14, secondsSinceLastDegrade: 2))
        // 健康一秒清零连续计数
        var h = WatchdogGate()
        XCTAssertFalse(h.shouldDegrade(lateDelta: 100, secondsSinceStart: 11, secondsSinceLastDegrade: 100))
        XCTAssertFalse(h.shouldDegrade(lateDelta: 0, secondsSinceStart: 12, secondsSinceLastDegrade: 100))
        XCTAssertFalse(h.shouldDegrade(lateDelta: 100, secondsSinceStart: 13, secondsSinceLastDegrade: 100))
    }

    func testBadDeltaWeightsSkippedQuarter() {
        XCTAssertEqual(DegradePolicy.badDelta(droppedDelta: 5, skippedDelta: 0), 5)
        XCTAssertEqual(DegradePolicy.badDelta(droppedDelta: 0, skippedDelta: 5), 1)
        XCTAssertEqual(DegradePolicy.badDelta(droppedDelta: 0, skippedDelta: 20), 5)
        XCTAssertEqual(DegradePolicy.badDelta(droppedDelta: 3, skippedDelta: 8), 5)
    }

    func testWarpOutputCap() {
        // ≤2560×1440 不动
        XCTAssertEqual(MetalFlowBackend.cappedOutputSize(width: 1920, height: 1080).0, 1920)
        XCTAssertEqual(MetalFlowBackend.cappedOutputSize(width: 2560, height: 1440).1, 1440)
        // 4K 封顶到 2560×1440
        let (w, h) = MetalFlowBackend.cappedOutputSize(width: 3840, height: 2160)
        XCTAssertEqual(w, 2560)
        XCTAssertEqual(h, 1440)
        // 3200×1800 窗口源封顶且保持偶数
        let (w2, h2) = MetalFlowBackend.cappedOutputSize(width: 3200, height: 1800)
        XCTAssertLessThanOrEqual(w2, 2560)
        XCTAssertLessThanOrEqual(h2, 1440)
        XCTAssertEqual(w2 % 2, 0)
        XCTAssertEqual(h2 % 2, 0)
    }
}
