import XCTest
@testable import FlowLightKit

final class RecordingAndCacheTests: XCTestCase {

    func testSegmentURLNaming() {
        let base = URL(fileURLWithPath: "/tmp/rec.mp4")
        XCTAssertEqual(Recorder.segmentURL(base: base, index: 2).lastPathComponent, "rec_seg002.mp4")
        // 已带 _segNNN 时先剥掉，避免 seg002_seg003 累积
        let second = Recorder.segmentURL(base: base, index: 2)
        XCTAssertEqual(Recorder.segmentURL(base: second, index: 3).lastPathComponent, "rec_seg003.mp4")
        // 保留原扩展名
        let mov = URL(fileURLWithPath: "/tmp/a.mov")
        XCTAssertEqual(Recorder.segmentURL(base: mov, index: 10).lastPathComponent, "a_seg010.mov")
    }

    func testCapabilityCacheRoundTrip() throws {
        let dir = NSTemporaryDirectory() + "fl-cache-test-\(UUID().uuidString)"
        setenv("FL_SUPPORT_DIR", dir, 1)
        defer { unsetenv("FL_SUPPORT_DIR"); try? FileManager.default.removeItem(atPath: dir) }

        var r = CapabilityReport(osBuild: "TESTBUILD", gpu: "Test GPU")
        r.llfi["1920x1080"] = ProbeResult(ok: true, ms: 11.5)
        r.opticalFlow["3840x2160"] = ProbeResult(ok: false, ms: 0, error: "nope")
        r.metalFXSpatial = true
        XCTAssertTrue(CapabilityCache.save(r))

        let loaded = try XCTUnwrap(CapabilityCache.load(osBuild: "TESTBUILD", gpu: "Test GPU"))
        XCTAssertEqual(loaded.osBuild, "TESTBUILD")
        XCTAssertEqual(loaded.llfi["1920x1080"]?.ms, 11.5)
        XCTAssertEqual(loaded.opticalFlow["3840x2160"]?.ok, false)
        XCTAssertTrue(loaded.metalFXSpatial)
        // 键不同 → 不命中
        XCTAssertNil(CapabilityCache.load(osBuild: "OTHERBUILD", gpu: "Test GPU"))
    }

    func testHDRSettingsDefaults() {
        let s = AppSettings()
        XCTAssertFalse(s.hdr.toneMapEnabled)
        XCTAssertEqual(s.hdr.whiteNits, 203, accuracy: 0.001)
        XCTAssertEqual(s.hdr.exposure, 1.0, accuracy: 0.001)
    }
}
