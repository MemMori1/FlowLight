import XCTest
@testable import FlowLightKit

final class FrameRatePlannerTests: XCTestCase {

    func test30at60Integer() {
        let p = FrameRatePlanner.plan(sourceFPS: 30, displayHz: 60, capability: .integerOnly(maxMultiplier: 4))
        XCTAssertEqual(p.integerMultiplier, 2)
        XCTAssertEqual(p.targetFPS, 60, accuracy: 0.01)
        XCTAssertTrue(p.judderFree)
        XCTAssertFalse(p.isPassthrough)
    }

    func test30at120Prefers4x() {
        let p = FrameRatePlanner.plan(sourceFPS: 30, displayHz: 120, capability: .integerOnly(maxMultiplier: 4))
        XCTAssertEqual(p.integerMultiplier, 4)
        XCTAssertEqual(p.targetFPS, 120, accuracy: 0.01)
        XCTAssertTrue(p.judderFree)
    }

    func test60at120() {
        let p = FrameRatePlanner.plan(sourceFPS: 60, displayHz: 120, capability: .integerOnly(maxMultiplier: 4))
        XCTAssertEqual(p.integerMultiplier, 2)
        XCTAssertTrue(p.judderFree)
    }

    func test24at60IntegerOnlyIsJudder() {
        let p = FrameRatePlanner.plan(sourceFPS: 24, displayHz: 60, capability: .integerOnly(maxMultiplier: 4))
        XCTAssertFalse(p.judderFree)
        XCTAssertNotNil(p.note)
    }

    func test24at60Rational() {
        let p = FrameRatePlanner.plan(sourceFPS: 24, displayHz: 60, capability: .rational(maxTargetFPS: 120))
        XCTAssertEqual(p.ratio, 2.5, accuracy: 0.001)
        XCTAssertNil(p.integerMultiplier)
        XCTAssertEqual(p.targetFPS, 60, accuracy: 0.01)
        XCTAssertTrue(p.judderFree)
    }

    func test24at120RationalIs5x() {
        let p = FrameRatePlanner.plan(sourceFPS: 24, displayHz: 120, capability: .rational(maxTargetFPS: 120))
        XCTAssertEqual(p.integerMultiplier, 5)
        XCTAssertTrue(p.judderFree)
    }

    func testPassthroughWhenSourceMatchesDisplay() {
        let p = FrameRatePlanner.plan(sourceFPS: 60, displayHz: 60, capability: .integerOnly(maxMultiplier: 4))
        XCTAssertTrue(p.isPassthrough)
        XCTAssertEqual(p.integerMultiplier, 1)
        XCTAssertTrue(p.judderFree)
    }

    func test24at144IntegerOnlyNeverUses3x() {
        // LLFI 只有 2×/4×：144Hz 下 24fps 应给 2× → 48fps（48 整除 144），而不是 3×
        let p = FrameRatePlanner.plan(sourceFPS: 24, displayHz: 144, capability: .integerOnly(maxMultiplier: 4))
        XCTAssertEqual(p.integerMultiplier, 2)
        XCTAssertEqual(p.targetFPS, 48, accuracy: 0.01)
        XCTAssertTrue(p.judderFree)
    }

    func testForcedMultiplier() {
        let p = FrameRatePlanner.forced(sourceFPS: 30, displayHz: 60, multiplier: 2)
        XCTAssertEqual(p.integerMultiplier, 2)
        XCTAssertEqual(p.targetFPS, 60, accuracy: 0.01)
        XCTAssertTrue(p.judderFree)
        XCTAssertEqual(p.phases, [0.5])

        let off = FrameRatePlanner.forced(sourceFPS: 30, displayHz: 60, multiplier: 1)
        XCTAssertTrue(off.isPassthrough)
        XCTAssertTrue(off.phases.isEmpty)

        let four = FrameRatePlanner.forced(sourceFPS: 30, displayHz: 120, multiplier: 4)
        XCTAssertEqual(four.phases, [0.25, 0.5, 0.75])
    }

    func testPhases() {
        XCTAssertEqual(FrameRatePlanner.phases(multiplier: 2), [0.5])
        XCTAssertEqual(FrameRatePlanner.phases(multiplier: 4), [0.25, 0.5, 0.75])
        XCTAssertEqual(FrameRatePlanner.phases(multiplier: 1), [])
        // 3× 两相位（MetalFlow）
        let three = FrameRatePlanner.phases(multiplier: 3)
        XCTAssertEqual(three.count, 2)
        XCTAssertEqual(three[0], 1.0 / 3.0, accuracy: 1e-6)
        XCTAssertEqual(three[1], 2.0 / 3.0, accuracy: 1e-6)
    }

    func testForced3x() {
        let p = FrameRatePlanner.forced(sourceFPS: 30, displayHz: 120, multiplier: 3)
        XCTAssertEqual(p.integerMultiplier, 3)
        XCTAssertEqual(p.targetFPS, 90, accuracy: 0.01)
        XCTAssertEqual(p.phases(forPair: 0).count, 2)
        XCTAssertEqual(p.phases(forPair: 5).count, 2)
    }

    // MARK: - 自适应目标帧率

    func testAdaptive30at160() {
        // 节拍对齐：120fps 不整除 160Hz（停留 1/1/2 刷新交替 = judder），
        // 对齐到整数分频 80fps（2.67×，恒停 2 刷新），数字低但节拍均匀。
        let p = FrameRatePlanner.adaptive(sourceFPS: 30, displayHz: 160)
        XCTAssertEqual(p.targetFPS, 80, accuracy: 0.01)
        XCTAssertEqual(p.ratio, 80.0 / 30.0, accuracy: 0.001)
        XCTAssertNil(p.integerMultiplier)
        XCTAssertTrue(p.judderFree)
        XCTAssertFalse(p.isPassthrough)
    }

    func testAdaptive23976at160AlignsTo80() {
        // 电影源 23.976：上限 95.9 → 对齐 80fps（3.34×），节拍均匀
        let p = FrameRatePlanner.adaptive(sourceFPS: 23.976, displayHz: 160)
        XCTAssertEqual(p.targetFPS, 80, accuracy: 0.01)
        XCTAssertTrue(p.judderFree)
    }

    func testForced24x3at160JudderNote() {
        // 24×3=72fps@160Hz 不整除：提示切 144Hz（72×2）或用自适应
        let p = FrameRatePlanner.forced(sourceFPS: 24, displayHz: 160, multiplier: 3)
        XCTAssertEqual(p.targetFPS, 72, accuracy: 0.01)
        XCTAssertFalse(p.judderFree)
        XCTAssertTrue(p.note?.contains("144") ?? false)
        // 72@144 整除，无提示
        let q = FrameRatePlanner.forced(sourceFPS: 24, displayHz: 144, multiplier: 3)
        XCTAssertTrue(q.judderFree)
        XCTAssertNil(q.note)
    }

    func testAdaptive24at120() {
        // 上限 96 不整除 120 → 对齐 60fps（2.5×，恒停 2 刷新）
        let p = FrameRatePlanner.adaptive(sourceFPS: 24, displayHz: 120)
        XCTAssertEqual(p.targetFPS, 60, accuracy: 0.01)
        XCTAssertTrue(p.judderFree)
        // 24@160 上限 96 → 对齐 80fps
        let q = FrameRatePlanner.adaptive(sourceFPS: 24, displayHz: 160)
        XCTAssertEqual(q.targetFPS, 80, accuracy: 0.01)
        XCTAssertTrue(q.judderFree)
    }

    func testAdaptive60at160CappedAt120() {
        // 源 ≥59fps 封顶 120，再对齐分频 → 80fps（1.33×，恒停 2 刷新）
        let p = FrameRatePlanner.adaptive(sourceFPS: 60, displayHz: 160)
        XCTAssertEqual(p.targetFPS, 80, accuracy: 0.01)
        XCTAssertTrue(p.judderFree)
        XCTAssertNotNil(p.note)
    }

    func testAdaptive30at60() {
        let p = FrameRatePlanner.adaptive(sourceFPS: 30, displayHz: 60)
        XCTAssertEqual(p.targetFPS, 60, accuracy: 0.01)
        XCTAssertEqual(p.integerMultiplier, 2)
        XCTAssertTrue(p.judderFree)
    }

    func testAdaptivePassthroughWhenSourceAtOrAboveRefresh() {
        XCTAssertTrue(FrameRatePlanner.adaptive(sourceFPS: 60, displayHz: 60).isPassthrough)
        XCTAssertTrue(FrameRatePlanner.adaptive(sourceFPS: 160, displayHz: 160).isPassthrough)
        XCTAssertTrue(FrameRatePlanner.adaptive(sourceFPS: 120, displayHz: 120).isPassthrough)
        // 120@160：封顶 120 ≤ 源 → 直通（不做 1.33× 预算风险插帧）
        XCTAssertTrue(FrameRatePlanner.adaptive(sourceFPS: 120, displayHz: 160).isPassthrough)
    }

    func testAdaptiveRational50at160() {
        // 目标填满 160Hz，3.20× 有理倍率（MetalFlow），相位节拍平均 2.2 插帧/对
        let p = FrameRatePlanner.adaptive(sourceFPS: 50, displayHz: 160)
        XCTAssertEqual(p.targetFPS, 160, accuracy: 0.01)
        XCTAssertEqual(p.ratio, 3.2, accuracy: 0.001)
        XCTAssertNil(p.integerMultiplier)
        XCTAssertTrue(p.judderFree)
        XCTAssertTrue(p.phases.isEmpty)   // 有理倍率无固定相位表，逐对生成
        var total = 0
        for i in 0..<10 { total += p.phases(forPair: i).count }
        XCTAssertEqual(total, 22)         // 10 对 × 3.2 = 32 输出 − 10 源帧
    }

    func testAdaptiveInteger3x40at120() {
        // 恰为 3×：integerMultiplier=3，管线走 MetalFlow 两相位（LLFI 无 3×）
        let p = FrameRatePlanner.adaptive(sourceFPS: 40, displayHz: 120)
        XCTAssertEqual(p.targetFPS, 120, accuracy: 0.01)
        XCTAssertEqual(p.integerMultiplier, 3)
        XCTAssertEqual(p.phases(forPair: 0).count, 2)
    }

    func testAdaptiveDegradeCap120() {
        // 看门狗降级一级：maxTargetFPS=120 再对齐分频 → 80fps
        let p = FrameRatePlanner.adaptive(sourceFPS: 50, displayHz: 160, maxTargetFPS: 120)
        XCTAssertEqual(p.targetFPS, 80, accuracy: 0.01)
        XCTAssertEqual(p.ratio, 1.6, accuracy: 0.001)
        XCTAssertNil(p.integerMultiplier)
        let q = FrameRatePlanner.adaptive(sourceFPS: 40, displayHz: 160, maxTargetFPS: 120)
        XCTAssertEqual(q.targetFPS, 80, accuracy: 0.01)
        XCTAssertEqual(q.integerMultiplier, 2)
    }
}

extension FrameRatePlannerTests {
    // MARK: - 按特定帧率（整除档）

    func testTargetTiers160() {
        let tiers = FrameRatePlanner.targetTiers(displayHz: 160)
        XCTAssertEqual(tiers.count, 6)
        XCTAssertEqual(tiers[0], 160, accuracy: 0.01)
        XCTAssertEqual(tiers[1], 80, accuracy: 0.01)
        XCTAssertEqual(tiers[2], 160.0 / 3, accuracy: 0.01)
        XCTAssertEqual(tiers[3], 40, accuracy: 0.01)
        XCTAssertEqual(FrameRatePlanner.targetTiers(displayHz: 60), [60, 30])
        XCTAssertEqual(FrameRatePlanner.snappedTarget(80, displayHz: 144), 72, accuracy: 0.01)
    }

    func testFixedTarget24To80at160() {
        let p = FrameRatePlanner.fixedTarget(sourceFPS: 23.976, displayHz: 160, targetFPS: 80)
        XCTAssertEqual(p.targetFPS, 80, accuracy: 0.01)
        XCTAssertEqual(p.ratio, 80.0 / 23.976, accuracy: 0.001)
        XCTAssertNil(p.integerMultiplier)
        XCTAssertTrue(p.judderFree)
        var total = 0
        for i in 0..<10 { total += p.phases(forPair: i).count }
        XCTAssertGreaterThan(total, 20)
    }

    func testFixedTargetInteger2x() {
        // 40→80 恰 2×：integerMultiplier 有值，可走 LLFI/RIFE
        let p = FrameRatePlanner.fixedTarget(sourceFPS: 40, displayHz: 160, targetFPS: 80)
        XCTAssertEqual(p.integerMultiplier, 2)
        XCTAssertEqual(p.phases, [0.5])
    }

    func testFixedTargetCapsAt4x() {
        // 24→160 是 6.67× 超预算：封顶 96fps 并说明，不假装出到 160
        let p = FrameRatePlanner.fixedTarget(sourceFPS: 24, displayHz: 160, targetFPS: 160)
        XCTAssertEqual(p.targetFPS, 96, accuracy: 0.01)
        XCTAssertEqual(p.ratio, 4, accuracy: 0.001)
        XCTAssertFalse(p.judderFree)
        XCTAssertTrue(p.note?.contains("封顶") ?? false)
    }

    func testFixedTargetAtOrBelowSourcePassthrough() {
        XCTAssertTrue(FrameRatePlanner.fixedTarget(
            sourceFPS: 60, displayHz: 160, targetFPS: 53.33).isPassthrough)
        XCTAssertTrue(FrameRatePlanner.fixedTarget(
            sourceFPS: 30, displayHz: 160, targetFPS: 26.67).isPassthrough)
    }

    func testFixedTargetDegradeStepsDownTiers() {
        let p1 = FrameRatePlanner.fixedTarget(sourceFPS: 24, displayHz: 160,
                                              targetFPS: 80, degradeLevel: 1)
        XCTAssertEqual(p1.targetFPS, 160.0 / 3, accuracy: 0.01)
        XCTAssertTrue(p1.note?.contains("降级") ?? false)
        // 降到 ≤源直通
        XCTAssertTrue(FrameRatePlanner.fixedTarget(
            sourceFPS: 30, displayHz: 160, targetFPS: 40, degradeLevel: 2).isPassthrough)
    }
}
