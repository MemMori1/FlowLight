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
        // 高倍率兜底 0.75 个源帧间隔：120fps 输出 + 30fps 源 → 25ms（而非 12.5ms）
        XCTAssertEqual(PhaseMath.lateThreshold(frameInterval: 1.0 / 120.0, sourceFPS: 30),
                       0.75 / 30.0, accuracy: 1e-9)
        // 2× 不受影响：60fps 输出 + 30fps 源 → 25ms
        XCTAssertEqual(PhaseMath.lateThreshold(frameInterval: 1.0 / 60.0, sourceFPS: 30),
                       1.5 / 60.0, accuracy: 1e-9)
    }

    func testDelayHighRatioHeadroom() {
        // 2× 及以下保持 Δ
        XCTAssertEqual(PhaseMath.delay(sourceFPS: 30, ratio: 2), 1.0 / 30.0, accuracy: 1e-9)
        XCTAssertEqual(PhaseMath.delay(sourceFPS: 60, ratio: 2), 1.0 / 60.0, accuracy: 1e-9)
        // 30fps 4×：首槽距提交 = delay − Δ + Δ/4 = 32ms（2027-01-02 先由 26ms 提 42ms 止血，
        // 后端优化后 p50 ~19ms/p99 ~24ms，再降 32ms 压延迟）
        let d4 = PhaseMath.delay(sourceFPS: 30, ratio: 4)
        XCTAssertEqual(d4 - 1.0 / 30.0 + 1.0 / 120.0, 0.032, accuracy: 1e-9)
        // 30fps 3×：首槽距提交 = delay − Δ + Δ/3 = 32ms
        let d3 = PhaseMath.delay(sourceFPS: 30, ratio: 3)
        XCTAssertEqual(d3 - 1.0 / 30.0 + 1.0 / 90.0, 0.032, accuracy: 1e-9)
        // 有理 3.2× @50fps：首槽（相位≈1/3.2）距提交 32ms
        let dr = PhaseMath.delay(sourceFPS: 50, ratio: 3.2)
        XCTAssertEqual(dr - 1.0 / 50.0 + 1.0 / 160.0, 0.032, accuracy: 1e-9)
    }
}

extension PhaseMathTests {
    func testBackendHeadroom2x() {
        // MetalFlow 大源 p50 25.3ms：24fps 2× 首槽余量须 ≥36ms（旧版 Δ/2=20.8ms 必然过期）
        let d = PhaseMath.delay(sourceFPS: 23.976, ratio: 2, headroom: PhaseMath.metalFlowHeadroom)
        XCTAssertEqual(d - 1.0 / 23.976 + 0.5 / 23.976, 0.046, accuracy: 1e-9)
        // LLFI 30fps 2×：Δ/2=16.7ms 已够 16ms 余量，延迟保持 Δ 不白加
        XCTAssertEqual(PhaseMath.delay(sourceFPS: 30, ratio: 2, headroom: PhaseMath.llfiHeadroom),
                       1.0 / 30.0, accuracy: 1e-9)
        // 直通不加延迟
        XCTAssertEqual(PhaseMath.delay(sourceFPS: 24, ratio: 1, headroom: PhaseMath.metalFlowHeadroom),
                       1.0 / 24.0, accuracy: 1e-9)
    }
}
