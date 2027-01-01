import CoreVideo
import XCTest
@testable import FlowLightKit

final class FrameAnalysisCalibrationTests: XCTestCase {

    private func makeFrame(shift: Int, sigma: Double, seed: UInt64, invert: Bool = false) -> CVPixelBuffer? {
        var pb: CVPixelBuffer?
        let attrs: [String: Any] = [kCVPixelBufferIOSurfacePropertiesKey as String: [String: Any]()]
        guard CVPixelBufferCreate(kCFAllocatorDefault, 640, 360, kCVPixelFormatType_420YpCbCr8BiPlanarVideoRange,
                                  attrs as CFDictionary, &pb) == kCVReturnSuccess, let buf = pb else { return nil }
        CVPixelBufferLockBaseAddress(buf, [])
        defer { CVPixelBufferUnlockBaseAddress(buf, []) }
        var s = seed == 0 ? 0x9E3779B97F4A7C15 : seed
        func rnd() -> UInt64 { s ^= s << 13; s ^= s >> 7; s ^= s << 17; return s }
        func normal() -> Double {
            var acc = 0.0
            for _ in 0..<4 { acc += Double(rnd() % 10_000) / 10_000.0 }
            return (acc - 2.0) * 1.732
        }
        guard let yBase = CVPixelBufferGetBaseAddressOfPlane(buf, 0) else { return buf }
        let stride = CVPixelBufferGetBytesPerRowOfPlane(buf, 0)
        let p = yBase.assumingMemoryBound(to: UInt8.self)
        for y in 0..<360 {
            for x in 0..<640 {
                // 平滑纹理（正弦叠加），保证 1px 位移有可测差异
                var v = 128 + 60 * sin(Double(x - shift) / 7.0) * cos(Double(y) / 9.0)
                if invert { v = 255 - v }
                if sigma > 0 { v += normal() * sigma }
                p[y * stride + x] = UInt8(max(16, min(235, v.rounded())))
            }
        }
        return buf
    }

    func testDuplicateWithNoise() throws {
        // 阈值 0.5（2027-01-01 下调）：只认近乎完全相同；σ=1 轻噪声仍算重复
        let a = try XCTUnwrap(makeFrame(shift: 0, sigma: 1, seed: 11))
        let b = try XCTUnwrap(makeFrame(shift: 0, sigma: 1, seed: 22))
        let r = FrameAnalysis.compare(a, b)
        XCTAssertTrue(r.isDuplicate, "带轻噪声的重复帧应判为重复帧（mad=\(r.mad)）")
        XCTAssertFalse(r.isSceneCut)
    }

    func testExactDuplicate() throws {
        let a = try XCTUnwrap(makeFrame(shift: 0, sigma: 0, seed: 11))
        let b = try XCTUnwrap(makeFrame(shift: 0, sigma: 0, seed: 22))
        let r = FrameAnalysis.compare(a, b)
        XCTAssertEqual(r.mad, 0, accuracy: 0.001)
        XCTAssertTrue(r.isDuplicate)
    }

    func testSmallMotionIsNotDuplicate() throws {
        let a = try XCTUnwrap(makeFrame(shift: 0, sigma: 2, seed: 33))
        let b = try XCTUnwrap(makeFrame(shift: 1, sigma: 2, seed: 44))
        let r = FrameAnalysis.compare(a, b)
        XCTAssertFalse(r.isDuplicate, "1px 运动不该判为重复帧（mad=\(r.mad)）")
        XCTAssertFalse(r.isSceneCut)
    }

    func testSceneCutDetected() throws {
        let a = try XCTUnwrap(makeFrame(shift: 0, sigma: 2, seed: 55))
        let b = try XCTUnwrap(makeFrame(shift: 0, sigma: 2, seed: 66, invert: true))
        let r = FrameAnalysis.compare(a, b)
        XCTAssertTrue(r.isSceneCut, "反相画面应判为切镜（mad=\(r.mad)）")
    }

    func testBlockSizeIsFour() {
        XCTAssertEqual(FrameAnalysis.blockSize, 4)
        XCTAssertLessThan(FrameAnalysis.duplicateThreshold, FrameAnalysis.sceneCutThreshold)
    }
}
