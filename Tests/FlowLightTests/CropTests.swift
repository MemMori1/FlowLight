import CoreMedia
import CoreVideo
import XCTest
@testable import FlowLightKit

final class CropTests: XCTestCase {

    // MARK: - 几何

    func testOffIsFull() {
        let r = CropGeometry.rect(mode: .off, sourceWidth: 1920, sourceHeight: 1080)
        XCTAssertTrue(r.isFull(sourceWidth: 1920, sourceHeight: 1080))
    }

    func testRatio16x9From43Source() {
        // 4:3 源裁 16:9：宽不变，高 = 1440*9/16 = 810，上下各裁 135→偶数对齐
        let r = CropGeometry.rect(mode: .ratio16x9, sourceWidth: 1440, sourceHeight: 1080)
        XCTAssertEqual(r.width, 1440)
        XCTAssertEqual(r.height, 810)
        XCTAssertEqual(r.x, 0)
        XCTAssertEqual(r.y % 2, 0)
        XCTAssertEqual(Double(r.width) / Double(r.height), 16.0 / 9.0, accuracy: 0.01)
    }

    func testRatio4x3From169Source() {
        let r = CropGeometry.rect(mode: .ratio4x3, sourceWidth: 1920, sourceHeight: 1080)
        XCTAssertEqual(r.height, 1080)
        XCTAssertEqual(r.width, 1440)
        XCTAssertEqual(r.x, 240)
        XCTAssertEqual(r.y, 0)
    }

    func testRatioMatchingSourceIsFull() {
        let r = CropGeometry.rect(mode: .ratio16x9, sourceWidth: 1920, sourceHeight: 1080)
        XCTAssertTrue(r.isFull(sourceWidth: 1920, sourceHeight: 1080))
    }

    func testFillUsesTargetAspect() {
        // 显示区 21:9，16:9 源全幅填满：裁上下
        let r = CropGeometry.rect(mode: .fill, sourceWidth: 1920, sourceHeight: 1080,
                                  targetAspect: 21.0 / 9.0)
        XCTAssertEqual(r.width, 1920)
        XCTAssertLessThan(r.height, 1080)
        XCTAssertEqual(Double(r.width) / Double(r.height), 21.0 / 9.0, accuracy: 0.01)
        // 无效目标比例回退 16:9
        let bad = CropGeometry.rect(mode: .fill, sourceWidth: 1920, sourceHeight: 1080,
                                    targetAspect: 0)
        XCTAssertTrue(bad.isFull(sourceWidth: 1920, sourceHeight: 1080))
    }

    func testAutoWithoutDetectionIsFull() {
        let r = CropGeometry.rect(mode: .auto, sourceWidth: 1920, sourceHeight: 1080,
                                  detected: nil)
        XCTAssertTrue(r.isFull(sourceWidth: 1920, sourceHeight: 1080))
    }

    func testEvenAlignment() {
        for mode in CropMode.allCases where mode != .off {  // off=全幅，源本身奇数尺寸原样
            let r = CropGeometry.rect(mode: mode, sourceWidth: 1919, sourceHeight: 1079,
                                      targetAspect: 1.5,
                                      detected: CropRect(x: 3, y: 141, width: 1901, height: 801))
            XCTAssertEqual(r.x % 2, 0, "\(mode)")
            XCTAssertEqual(r.y % 2, 0, "\(mode)")
            XCTAssertEqual(r.width % 2, 0, "\(mode)")
            XCTAssertEqual(r.height % 2, 0, "\(mode)")
        }
    }

    // MARK: - 黑边检测（纯函数）

    private func fractions(_ n: Int, blackRanges: [Range<Int>],
                           black: Double = 0, content: Double = 0.5) -> [Double] {
        (0..<n).map { i in blackRanges.contains { $0.contains(i) } ? black : content }
    }

    func testLetterboxDetection() {
        let rows = fractions(1080, blackRanges: [0..<140, 940..<1080])
        let cols = fractions(1920, blackRanges: [])
        let r = BlackBarDetector.rect(width: 1920, height: 1080,
                                      rowBrightFraction: rows, colBrightFraction: cols)
        XCTAssertEqual(r, CropRect(x: 0, y: 140, width: 1920, height: 800))
    }

    func testPillarboxDetection() {
        let rows = fractions(1080, blackRanges: [])
        let cols = fractions(1920, blackRanges: [0..<240, 1680..<1920])
        let r = BlackBarDetector.rect(width: 1920, height: 1080,
                                      rowBrightFraction: rows, colBrightFraction: cols)
        XCTAssertEqual(r, CropRect(x: 240, y: 0, width: 1440, height: 1080))
    }

    func testThinBarNotCropped() {
        let rows = fractions(1080, blackRanges: [0..<4, 1076..<1080])
        let cols = fractions(1920, blackRanges: [])
        let r = BlackBarDetector.rect(width: 1920, height: 1080,
                                      rowBrightFraction: rows, colBrightFraction: cols)
        XCTAssertTrue(r.isFull(sourceWidth: 1920, sourceHeight: 1080))
    }

    func testAllBlackNotCropped() {
        let rows = fractions(1080, blackRanges: [0..<1080])
        let cols = fractions(1920, blackRanges: [0..<1920])
        let r = BlackBarDetector.rect(width: 1920, height: 1080,
                                      rowBrightFraction: rows, colBrightFraction: cols)
        XCTAssertTrue(r.isFull(sourceWidth: 1920, sourceHeight: 1080))
    }

    func testSubtitleInBarKept() {
        // 下黑边 940..<1080 里 980..<1010 有字幕行（亮占比 3%）→ 内容底边到字幕下沿
        var rows = fractions(1080, blackRanges: [0..<140, 940..<1080])
        for y in 980..<1010 { rows[y] = 0.03 }
        let cols = fractions(1920, blackRanges: [])
        let r = BlackBarDetector.rect(width: 1920, height: 1080,
                                      rowBrightFraction: rows, colBrightFraction: cols)
        XCTAssertEqual(r.y, 140)
        XCTAssertEqual(r.y + r.height, 1010)
    }

    func testDarkSceneGuard() {
        // 内容只剩 20% 高（暗场误判）→ 不裁
        let rows = fractions(1080, blackRanges: [0..<430, 650..<1080])
        let cols = fractions(1920, blackRanges: [])
        let r = BlackBarDetector.rect(width: 1920, height: 1080,
                                      rowBrightFraction: rows, colBrightFraction: cols)
        XCTAssertTrue(r.isFull(sourceWidth: 1920, sourceHeight: 1080))
    }

    // MARK: - 黑边检测（像素缓冲）

    private func makeNV12(width: Int, height: Int, barTop: Int, barBottom: Int) -> CVPixelBuffer {
        var pb: CVPixelBuffer?
        CVPixelBufferCreate(kCFAllocatorDefault, width, height,
                            kCVPixelFormatType_420YpCbCr8BiPlanarVideoRange,
                            [kCVPixelBufferIOSurfacePropertiesKey as String: [String: Any]()] as CFDictionary,
                            &pb)
        let buffer = pb!
        CVPixelBufferLockBaseAddress(buffer, [])
        let base = CVPixelBufferGetBaseAddressOfPlane(buffer, 0)!
        let stride = CVPixelBufferGetBytesPerRowOfPlane(buffer, 0)
        let p = base.assumingMemoryBound(to: UInt8.self)
        for y in 0..<height {
            let v: UInt8 = (y < barTop || y >= height - barBottom) ? 16 : 180
            memset(p + y * stride, Int32(v), width)
        }
        let uvBase = CVPixelBufferGetBaseAddressOfPlane(buffer, 1)!
        memset(uvBase, 128, CVPixelBufferGetBytesPerRowOfPlane(buffer, 1) * height / 2)
        CVPixelBufferUnlockBaseAddress(buffer, [])
        return buffer
    }

    func testDetectFromNV12Buffer() {
        let buf = makeNV12(width: 640, height: 480, barTop: 60, barBottom: 60)
        let r = BlackBarDetector.detect(buf)
        XCTAssertEqual(r, CropRect(x: 0, y: 60, width: 640, height: 360))
    }

    func testDetectNoBarsIsFull() {
        let buf = makeNV12(width: 640, height: 480, barTop: 0, barBottom: 0)
        let r = BlackBarDetector.detect(buf)
        XCTAssertEqual(r, CropRect.full(width: 640, height: 480))
    }

    // MARK: - 稳定器

    func testStabilizerNeedsConfirmation() {
        var st = CropStabilizer()
        let a = CropRect(x: 0, y: 140, width: 1920, height: 800)
        XCTAssertNil(st.feed(a, sourceWidth: 1920, sourceHeight: 1080))
        XCTAssertEqual(st.feed(a, sourceWidth: 1920, sourceHeight: 1080), a)
        // 缩小（黑边变厚）要 4 次确认，暗场一两帧不跳
        let b = CropRect(x: 0, y: 200, width: 1920, height: 680)
        for _ in 0..<3 {
            XCTAssertEqual(st.feed(b, sourceWidth: 1920, sourceHeight: 1080), a)
        }
        XCTAssertEqual(st.feed(b, sourceWidth: 1920, sourceHeight: 1080), b)
        // 扩大（内容变多）2 次确认
        let c = CropRect(x: 0, y: 0, width: 1920, height: 1080)
        XCTAssertEqual(st.feed(c, sourceWidth: 1920, sourceHeight: 1080), b)
        XCTAssertEqual(st.feed(c, sourceWidth: 1920, sourceHeight: 1080), c)
    }

    // MARK: - 像素裁剪

    func testPixelCropNV12() {
        let buf = makeNV12(width: 640, height: 480, barTop: 60, barBottom: 60)
        let packet = FramePacket(id: 7, pts: CMTime(value: 1, timescale: 30), hostTime: 0,
                                 format: VideoFormat(width: 640, height: 480,
                                                     nominalFPS: 30, pixelFormat: .nv12),
                                 buffer: buf)
        let out = PixelBufferCrop.crop(packet, rect: CropRect(x: 0, y: 60, width: 640, height: 360))
        XCTAssertEqual(out.format.width, 640)
        XCTAssertEqual(out.format.height, 360)
        XCTAssertEqual(CVPixelBufferGetWidth(out.buffer), 640)
        XCTAssertEqual(CVPixelBufferGetHeight(out.buffer), 360)
        CVPixelBufferLockBaseAddress(out.buffer, .readOnly)
        let base = CVPixelBufferGetBaseAddressOfPlane(out.buffer, 0)!
        let stride = CVPixelBufferGetBytesPerRowOfPlane(out.buffer, 0)
        let p = base.assumingMemoryBound(to: UInt8.self)
        XCTAssertEqual(p[0], 180)                       // 首行已是内容
        XCTAssertEqual(p[359 * stride], 180)            // 末行也是内容
        CVPixelBufferUnlockBaseAddress(out.buffer, .readOnly)
        // 全幅矩形原样返回（不拷贝）
        let same = PixelBufferCrop.crop(packet, rect: .full(width: 640, height: 480))
        XCTAssertTrue(same.buffer === buf)
    }

    func testPixelCropBGRAOffset() {
        var pb: CVPixelBuffer?
        CVPixelBufferCreate(kCFAllocatorDefault, 100, 80, kCVPixelFormatType_32BGRA,
                            [kCVPixelBufferIOSurfacePropertiesKey as String: [String: Any]()] as CFDictionary,
                            &pb)
        let buf = pb!
        CVPixelBufferLockBaseAddress(buf, [])
        let base = CVPixelBufferGetBaseAddress(buf)!
        let stride = CVPixelBufferGetBytesPerRow(buf)
        let p = base.assumingMemoryBound(to: UInt8.self)
        for y in 0..<80 {
            for x in 0..<100 {
                p[y * stride + x * 4] = UInt8(x)        // B = x
                p[y * stride + x * 4 + 1] = UInt8(y)    // G = y
            }
        }
        CVPixelBufferUnlockBaseAddress(buf, [])
        let packet = FramePacket(id: 1, pts: .zero, hostTime: 0,
                                 format: VideoFormat(width: 100, height: 80,
                                                     nominalFPS: 30, pixelFormat: .bgra8),
                                 buffer: buf)
        let pool = CropBufferPool()
        let out = PixelBufferCrop.crop(packet, rect: CropRect(x: 10, y: 20, width: 40, height: 30),
                                       pool: pool)
        XCTAssertEqual(CVPixelBufferGetWidth(out.buffer), 40)
        XCTAssertEqual(CVPixelBufferGetHeight(out.buffer), 30)
        CVPixelBufferLockBaseAddress(out.buffer, .readOnly)
        let obase = CVPixelBufferGetBaseAddress(out.buffer)!
        let ostride = CVPixelBufferGetBytesPerRow(out.buffer)
        let op = obase.assumingMemoryBound(to: UInt8.self)
        XCTAssertEqual(op[0], 10)
        XCTAssertEqual(op[1], 20)
        XCTAssertEqual(op[29 * ostride + 39 * 4], 49)
        XCTAssertEqual(op[29 * ostride + 39 * 4 + 1], 49)
        CVPixelBufferUnlockBaseAddress(out.buffer, .readOnly)
    }

    // MARK: - 设置兼容

    func testCropSettingsRoundTripAndOldJSON() throws {
        var s = AppSettings.default
        s.cropMode = .auto
        s.hideCursor = false
        var prof = SourceProfile()
        prof.cropMode = "ratio4x3"; prof.hideCursor = false
        s.sourceProfiles["window-app:infuse"] = prof
        let back = try JSONDecoder().decode(AppSettings.self, from: JSONEncoder().encode(s))
        XCTAssertEqual(back, s)
        XCTAssertEqual(back.cropMode, .auto)
        XCTAssertFalse(back.hideCursor)

        // 旧 settings.json 无新字段：默认不裁剪 + 隐藏光标（旧版硬编码行为）
        let old = try JSONDecoder().decode(AppSettings.self,
            from: Data(#"{"schemaVersion":1}"#.utf8))
        XCTAssertEqual(old.cropMode, .off)
        XCTAssertTrue(old.hideCursor)

        // 未知 cropMode 回退 off，不丢整份设置
        let unknown = try JSONDecoder().decode(AppSettings.self,
            from: Data(#"{"cropMode":"zoom2x","hideCursor":false}"#.utf8))
        XCTAssertEqual(unknown.cropMode, .off)
        XCTAssertFalse(unknown.hideCursor)
    }
}
