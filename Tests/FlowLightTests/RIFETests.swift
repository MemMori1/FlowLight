import XCTest
@testable import FlowLightKit

final class RIFETests: XCTestCase {
    func testEngineDefaultsAuto() {
        XCTAssertEqual(InterpolationSettings().engine, .auto)
        XCTAssertEqual(SourceProfile().interpEngine, "auto")
    }

    func testOldJSONWithoutEngineDecodes() throws {
        let json = #"{"interpolation":{"mode":"x2"}}"#.data(using: .utf8)!
        let s = try JSONDecoder().decode(AppSettings.self, from: json)
        XCTAssertEqual(s.interpolation.mode, .x2)
        XCTAssertEqual(s.interpolation.engine, .auto)
    }

    func testEngineRoundTrip() throws {
        var s = AppSettings()
        s.interpolation.engine = .rife
        let data = try JSONEncoder().encode(s)
        let back = try JSONDecoder().decode(AppSettings.self, from: data)
        XCTAssertEqual(back.interpolation.engine, .rife)
    }

    func testUnknownEngineFallsBackAuto() throws {
        let json = #"{"interpolation":{"mode":"auto","engine":"futureEngine"}}"#.data(using: .utf8)!
        let s = try JSONDecoder().decode(AppSettings.self, from: json)
        XCTAssertEqual(s.interpolation.engine, .auto)
    }

    func testBackendRejectsX3() {
        let b = RIFEBackend()
        let cfg = InterpolationConfig(width: 1920, height: 1080, pixelFormat: .nv12,
                                      phases: [1.0 / 3, 2.0 / 3], multiplier: 3)
        XCTAssertThrowsError(try b.prepare(cfg))
    }

    // MARK: - 字幕锁定 mask（2027-01-02 RIFE 字幕闪烁）

    /// 合成 fit 图：背景灰阶随 shift 平移（模拟移动背景），可选在底部字幕带
    /// 画白字块+黑描边。BGRA 灰阶填充。
    private func synthFrame(w: Int, h: Int, shift: Int, subtitleX: Int?) -> [UInt8] {
        var buf = [UInt8](repeating: 0, count: w * h * 4)
        for y in 0..<h {
            for x in 0..<w {
                // 中段亮度纹理背景，平移后同点差大
                let g = UInt8(90 + ((x + shift) % 16) * 4)
                let i = (y * w + x) * 4
                buf[i] = g; buf[i + 1] = g; buf[i + 2] = g; buf[i + 3] = 255
            }
        }
        if let sx = subtitleX {
            // 黑描边框 + 白字芯，位于底部字幕带
            for y in (h * 3 / 4)..<(h * 3 / 4 + 24) {
                for x in sx..<(sx + 64) {
                    let core = y >= h * 3 / 4 + 4 && y < h * 3 / 4 + 20 && x >= sx + 4 && x < sx + 60
                    let g: UInt8 = core ? 245 : 10
                    let i = (y * w + x) * 4
                    buf[i] = g; buf[i + 1] = g; buf[i + 2] = g; buf[i + 3] = 255
                }
            }
        }
        return buf
    }

    func testSubtitleMaskLocksStaticSubtitle() {
        let w = 320, h = 180
        let prev = synthFrame(w: w, h: h, shift: 0, subtitleX: 100)
        let cur = synthFrame(w: w, h: h, shift: 8, subtitleX: 100)
        let mask = RIFEBackend.subtitleLockMask(prev: prev, cur: cur, width: w, height: h)
        // 白字芯中心应强锁
        XCTAssertGreaterThan(mask[(h * 3 / 4 + 12) * w + 132], 200)
        // 黑描边应锁
        XCTAssertGreaterThan(mask[(h * 3 / 4 + 2) * w + 132], 150)
        // 字幕带内移动背景不应锁
        XCTAssertLessThan(mask[(h * 3 / 4 + 12) * w + 20], 30)
        // 画面中部（非字幕带）不锁
        XCTAssertEqual(mask[(h / 2) * w + 132], 0)
    }

    func testSubtitleMaskIgnoresMovingSubtitle() {
        let w = 320, h = 180
        // 字幕整体横移 40px（滚动字幕/刚切换）：不应锁定
        let prev = synthFrame(w: w, h: h, shift: 0, subtitleX: 60)
        let cur = synthFrame(w: w, h: h, shift: 0, subtitleX: 100)
        let mask = RIFEBackend.subtitleLockMask(prev: prev, cur: cur, width: w, height: h)
        XCTAssertLessThan(mask[(h * 3 / 4 + 12) * w + 132], 60)
    }

    func testSubtitleMaskIgnoresStaticMidGray() {
        let w = 320, h = 180
        // 全静止中灰画面（无字幕）：不锁，不冻画面
        let prev = synthFrame(w: w, h: h, shift: 0, subtitleX: nil)
        let mask = RIFEBackend.subtitleLockMask(prev: prev, cur: prev, width: w, height: h)
        XCTAssertLessThan(mask.max() ?? 0, 30)
    }

    func testBackendRejectsHDR() {
        let b = RIFEBackend()
        let cfg = InterpolationConfig(width: 1920, height: 1080, pixelFormat: .p010,
                                      phases: [0.5], multiplier: 2)
        XCTAssertThrowsError(try b.prepare(cfg))
    }
}
