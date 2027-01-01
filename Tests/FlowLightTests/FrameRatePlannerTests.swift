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
    }
}
