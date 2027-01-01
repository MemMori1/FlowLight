import XCTest
@testable import FlowLightKit

final class PhaseMathTests: XCTestCase {

    func testDelayLaw() {
        XCTAssertEqual(PhaseMath.delay(sourceFPS: 30), 1.0 / 30.0, accuracy: 1e-9)
        XCTAssertEqual(PhaseMath.delay(sourceFPS: 60), 1.0 / 60.0, accuracy: 1e-9)
    }

    func testOutputTime() {
        // 源 30fps：t0=0, t1=1/30，相位 0.5，Δ=1/30 → 输出时刻 = 1/60 + 1/30 = 0.05
        let t = PhaseMath.outputTime(source: 0, next: 1.0 / 30.0, phase: 0.5, delay: 1.0 / 30.0)
        XCTAssertEqual(t, 0.05, accuracy: 1e-9)
    }

    func testOutputTimeOrdering() {
        let d = PhaseMath.delay(sourceFPS: 30)
        let t0 = 10.0, t1 = 10.0 + 1.0 / 30.0
        var last = -1.0
        for phase in FrameRatePlanner.phases(multiplier: 4) {
            let t = PhaseMath.outputTime(source: t0, next: t1, phase: phase, delay: d)
            XCTAssertGreaterThan(t, last)
            last = t
        }
        // 源帧本身（相位 1.0）在最后
        let src = PhaseMath.outputTime(source: t0, next: t1, phase: 1.0, delay: d)
        XCTAssertGreaterThan(src, last)
    }

    func testLateThreshold() {
        XCTAssertEqual(PhaseMath.lateThreshold(frameInterval: 1.0 / 60.0), 1.5 / 60.0, accuracy: 1e-9)
    }
}
