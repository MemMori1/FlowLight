import XCTest
@testable import FlowLightKit

final class DiagnosticsTests: XCTestCase {
    private func sample(inFPS: Double = 24, outFPS: Double = 71.5,
                        dropped: UInt64 = 0, sinceStart: Double = 60)
        -> FrameDropEventDetector.Sample {
        .init(inFPS: inFPS, outFPS: outFPS, targetFPS: 72,
              sourceFPS: 23.976, droppedDelta: dropped, secondsSinceStart: sinceStart)
    }

    func testHealthyNoEvent() {
        var d = FrameDropEventDetector()
        XCTAssertNil(d.evaluate(sample(), now: 100))
    }

    func testOutputDropWithLateDrops() {
        var d = FrameDropEventDetector()
        // 实测全屏突降形态：in 正常、out 56、head 丢帧一波
        XCTAssertEqual(d.evaluate(sample(outFPS: 56, dropped: 14), now: 100), .outputDrop)
    }

    func testOutputLowWithoutDropsNoEvent() {
        var d = FrameDropEventDetector()
        // 静态画面/重复帧出帧低但没迟到丢帧，不误报
        XCTAssertNil(d.evaluate(sample(outFPS: 50, dropped: 0), now: 100))
    }

    func testInputCollapse() {
        var d = FrameDropEventDetector()
        XCTAssertEqual(d.evaluate(sample(inFPS: 13, outFPS: 65, dropped: 2), now: 100), .inputDrop)
    }

    func testBothDrop() {
        var d = FrameDropEventDetector()
        XCTAssertEqual(d.evaluate(sample(inFPS: 13, outFPS: 37, dropped: 19), now: 100), .both)
    }

    func testGraceAndCooldown() {
        var d = FrameDropEventDetector()
        XCTAssertNil(d.evaluate(sample(outFPS: 40, dropped: 20, sinceStart: 5), now: 100))
        XCTAssertNotNil(d.evaluate(sample(outFPS: 40, dropped: 20), now: 100))
        XCTAssertNil(d.evaluate(sample(outFPS: 40, dropped: 20), now: 105))  // 冷却内
        XCTAssertNotNil(d.evaluate(sample(outFPS: 40, dropped: 20), now: 111)) // 冷却过
    }
}
