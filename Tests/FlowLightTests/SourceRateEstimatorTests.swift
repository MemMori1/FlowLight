import XCTest
@testable import FlowLightKit

final class SourceRateEstimatorTests: XCTestCase {

    /// 24fps 内容只投递唯一帧（间隔 41.7ms）→ 识别 24。
    func testDetects24UniqueOnly() {
        var est = SourceRateEstimator()
        var confirmed: Double?
        for i in 0..<120 {
            if let c = est.feed(hostTime: Double(i) / 24.0, isDuplicate: false) { confirmed = c }
        }
        XCTAssertEqual(confirmed ?? 0, 24, accuracy: 0.01)
    }

    /// 23.976 内容以 30Hz 网格投递（每秒约 6 帧重复）→ 唯一帧率仍识别 23.976/24，
    /// 不是名义 30（2027-01-02 电影源被当 30 的回归）。
    func testDetects23976DeliveredAt30Grid() {
        var est = SourceRateEstimator()
        var confirmed: Double?
        var lastContent = -1
        for i in 0..<300 {   // 10 秒 30Hz 投递
            let t = Double(i) / 30.0
            let content = Int(t * 23.976)
            let dup = content == lastContent
            lastContent = content
            if let c = est.feed(hostTime: t, isDuplicate: dup) { confirmed = c }
        }
        XCTAssertNotNil(confirmed)
        XCTAssertEqual(confirmed ?? 0, 23.976, accuracy: 0.1)
    }

    /// 25 / 30 / 60 标准帧率识别。
    func testDetects25_30_60() {
        for fps in [25.0, 30.0, 60.0] {
            var est = SourceRateEstimator()
            var confirmed: Double?
            for i in 0..<Int(fps * 5) {
                if let c = est.feed(hostTime: Double(i) / fps, isDuplicate: false) { confirmed = c }
            }
            XCTAssertEqual(confirmed ?? 0, fps, accuracy: 0.01, "fps \(fps)")
        }
    }

    /// 静态画面（全重复）不确认，不误触发重规划。
    func testStaticSceneNoConfirm() {
        var est = SourceRateEstimator()
        _ = est.feed(hostTime: 0, isDuplicate: false)
        for i in 1..<300 {
            XCTAssertNil(est.feed(hostTime: Double(i) / 30.0, isDuplicate: true))
        }
        XCTAssertNil(est.confirmedFPS)
    }

    /// 非标准帧率（游戏 43fps）不吸附、不确认。
    func testNonStandardNoSnap() {
        var est = SourceRateEstimator()
        var confirmed: Double?
        for i in 0..<300 {
            if let c = est.feed(hostTime: Double(i) / 43.0, isDuplicate: false) { confirmed = c }
        }
        XCTAssertNil(confirmed)
    }

    func testSnap() {
        XCTAssertEqual(SourceRateEstimator.snap(23.98) ?? 0, 23.976, accuracy: 0.001)
        XCTAssertEqual(SourceRateEstimator.snap(24.1) ?? 0, 24, accuracy: 0.001)
        XCTAssertEqual(SourceRateEstimator.snap(29.9) ?? 0, 29.97, accuracy: 0.001)
        XCTAssertNil(SourceRateEstimator.snap(43))
        XCTAssertNil(SourceRateEstimator.snap(3))
    }
}

extension SourceRateEstimatorTests {
    func testMeanIntervalOnQuantizedGrid() {
        // 23.976fps 内容以 30Hz 网格投递：dt 33/66ms 交替，均值应 ≈41.7ms
        var est = SourceRateEstimator()
        for k in 0..<120 {
            let t = (Double(k) * 30.0 / 23.976).rounded() / 30.0
            est.feed(hostTime: t, isDuplicate: false)
        }
        let mean = est.meanInterval
        XCTAssertNotNil(mean)
        XCTAssertEqual(mean!, 1.0 / 23.976, accuracy: 0.002)
    }
}
