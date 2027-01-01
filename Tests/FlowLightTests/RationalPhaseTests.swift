import XCTest
@testable import FlowLightKit

final class RationalPhaseTests: XCTestCase {

    func testRationalPhases25() {
        // 24fps → 60fps：ratio 2.5，4 对源帧应产生 8 个插帧（+4 源帧 = 12 输出 = 4×2.5）
        var total = 0
        // 2.5×：k 交替 1,2,1,2 → 相位 [0.5] / [1/3, 2/3]
        let counts = [1, 2, 1, 2]
        for i in 0..<4 {
            let ph = FrameRatePlanner.rationalPhases(ratio: 2.5, pairIndex: i)
            XCTAssertEqual(ph.count, counts[i], "pair \(i)")
            total += ph.count
        }
        XCTAssertEqual(total, 6)
        XCTAssertEqual(FrameRatePlanner.rationalPhases(ratio: 2.5, pairIndex: 0), [0.5])
        let two = FrameRatePlanner.rationalPhases(ratio: 2.5, pairIndex: 1)
        XCTAssertEqual(two[0], 1.0 / 3.0, accuracy: 1e-5)
        XCTAssertEqual(two[1], 2.0 / 3.0, accuracy: 1e-5)
    }

    func testRationalPhasesInUnitInterval() {
        for ratio in [1.2, 1.5, 2.4, 2.5, 3.0, 4.8, 5.0] {
            for i in 0..<12 {
                for p in FrameRatePlanner.rationalPhases(ratio: ratio, pairIndex: i) {
                    XCTAssertGreaterThan(p, 0)
                    XCTAssertLessThan(p, 1)
                }
            }
        }
    }

    func testRationalOutputCountMatchesRatio() {
        for ratio in [2.4, 2.5, 3.0, 4.8, 5.0] {
            let pairs = 30
            var total = 0
            for i in 0..<pairs { total += FrameRatePlanner.rationalPhases(ratio: ratio, pairIndex: i).count }
            let outputs = total + pairs          // 插帧 + 源帧
            XCTAssertEqual(Double(outputs), Double(pairs) * ratio, accuracy: 0.51, "ratio \(ratio)")
        }
    }

    func testPlanPhasesForPairInteger() {
        let p = FrameRatePlanner.plan(sourceFPS: 30, displayHz: 60, capability: .integerOnly(maxMultiplier: 4))
        XCTAssertEqual(p.phases(forPair: 0), [0.5])
        XCTAssertEqual(p.phases(forPair: 7), [0.5])
    }

    func testPlanPhasesForPairRational() {
        let p = FrameRatePlanner.plan(sourceFPS: 24, displayHz: 60, capability: .rational(maxTargetFPS: 120))
        XCTAssertEqual(p.integerMultiplier, nil)
        XCTAssertEqual(p.ratio, 2.5, accuracy: 1e-6)
        XCTAssertEqual(p.phases(forPair: 0), [0.5])
        XCTAssertEqual(p.phases(forPair: 1).count, 2)
    }
}
