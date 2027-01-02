import AVFoundation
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

final class ReplayBufferTests: XCTestCase {

    func testTrimKeepsLastKeyframeBeforeCutoff() {
        // 10fps、每 2 秒一关键帧（0,2,4,6,8,10），窗口 5 秒，latest=10 → cutoff=5
        // 保留从 t=4 的关键帧起（片段约 6 秒 ≥ 窗口，首帧关键帧）
        let pts = (0...100).map { Double($0) / 10 }
        let keys = pts.map { $0.truncatingRemainder(dividingBy: 2) == 0 }
        let idx = ReplayBuffer.trimIndex(ptsSeconds: pts, keyframes: keys, window: 5)
        XCTAssertEqual(pts[idx], 4.0, accuracy: 0.001)
        XCTAssertTrue(keys[idx])
    }

    func testTrimBufferNotYetFull() {
        // 缓冲只有 3 秒、窗口 60：cutoff 为负，从第一个关键帧（0）起全留
        let pts = (0...30).map { Double($0) / 10 }
        let keys = pts.map { $0 == 0 || $0 == 2 }
        XCTAssertEqual(ReplayBuffer.trimIndex(ptsSeconds: pts, keyframes: keys, window: 60), 0)
    }

    func testTrimNoKeyframeDropsAll() {
        XCTAssertEqual(ReplayBuffer.trimIndex(ptsSeconds: [0, 0.1], keyframes: [false, false], window: 60), 2)
        XCTAssertEqual(ReplayBuffer.trimIndex(ptsSeconds: [], keyframes: [], window: 60), 0)
    }

    func testReplaySettingsOldJSONDefaults() throws {
        // 旧 settings.json 的 recording 没有回溯字段 → 默认关/60，不丢整份设置
        let json = #"{"recording":{"codec":"hevc10","bitrateMbps":45,"includeAudio":true,"source":"display"}}"#
        let s = try JSONDecoder().decode(AppSettings.self, from: Data(json.utf8))
        XCTAssertEqual(s.recording.bitrateMbps, 45)
        XCTAssertEqual(s.recording.source, "display")
        XCTAssertFalse(s.recording.replayEnabled)
        XCTAssertEqual(s.recording.replaySeconds, 60)
    }

    func testReplayHotkeySeededOnce() throws {
        // 旧版 bindings 没有 replay → 种上 ⌥⌘B
        let old = #"{"shortcuts":{"globalEnabled":true,"bindings":{"record":{"keyCode":15,"modifiers":2304,"display":"⌥⌘R"}}}}"#
        let s = try JSONDecoder().decode(AppSettings.self, from: Data(old.utf8))
        XCTAssertEqual(s.shortcuts.bindings["replay"]?.display, "⌥⌘B")
        XCTAssertTrue(s.shortcuts.replayBindingSeeded)
        // 已种过且用户清除了 → 不再种回来
        let cleared = #"{"shortcuts":{"globalEnabled":true,"replayBindingSeeded":true,"bindings":{}}}"#
        let s2 = try JSONDecoder().decode(AppSettings.self, from: Data(cleared.utf8))
        XCTAssertNil(s2.shortcuts.bindings["replay"])
    }

    /// 集成：真编码 2 秒合成帧 → 保存 → 文件可读、时长约 2 秒。
    func testEncodeAndSaveClip() throws {
        let buf = ReplayBuffer()
        buf.configure(.init(width: 320, height: 240, fps: 30, bitrateMbps: 4,
                            windowSeconds: 30, pixelFormat: .nv12))
        XCTAssertTrue(buf.isActive)
        let fmt = VideoFormat(width: 320, height: 240, nominalFPS: 30, pixelFormat: .nv12)
        for i in 0..<60 {
            var pb: CVPixelBuffer?
            let st = CVPixelBufferCreate(kCFAllocatorDefault, 320, 240,
                                         kCVPixelFormatType_420YpCbCr8BiPlanarVideoRange,
                                         [kCVPixelBufferIOSurfacePropertiesKey: [String: Any]()] as CFDictionary, &pb)
            XCTAssertEqual(st, kCVReturnSuccess)
            let buffer = try XCTUnwrap(pb)
            CVPixelBufferLockBaseAddress(buffer, [])
            if let y = CVPixelBufferGetBaseAddressOfPlane(buffer, 0) {
                memset(y, Int32(40 + i * 3), CVPixelBufferGetBytesPerRowOfPlane(buffer, 0) * 240)
            }
            if let uv = CVPixelBufferGetBaseAddressOfPlane(buffer, 1) {
                memset(uv, 128, CVPixelBufferGetBytesPerRowOfPlane(buffer, 1) * 120)
            }
            CVPixelBufferUnlockBaseAddress(buffer, [])
            buf.append(FramePacket(id: UInt64(i), pts: CMTime(value: CMTimeValue(i), timescale: 30),
                                   hostTime: MonotonicClock.ticks(fromSeconds: Double(i) / 30),
                                   format: fmt, buffer: buffer))
        }
        // 等编码回调把帧送进环
        let deadline = Date().addingTimeInterval(5)
        while buf.status().frames < 55, Date() < deadline {
            Thread.sleep(forTimeInterval: 0.05)
        }
        XCTAssertGreaterThanOrEqual(buf.status().frames, 55)
        XCTAssertGreaterThan(buf.status().bufferedSeconds, 1.5)

        let url = URL(fileURLWithPath: NSTemporaryDirectory())
            .appendingPathComponent("fl-replay-test-\(UUID().uuidString).mp4")
        defer { try? FileManager.default.removeItem(at: url) }
        let exp = expectation(description: "save replay")
        var saved: ReplayBuffer.SavedClip?
        buf.save(to: url) { result in
            if case .success(let clip) = result { saved = clip }
            exp.fulfill()
        }
        wait(for: [exp], timeout: 10)
        let clip = try XCTUnwrap(saved)
        XCTAssertGreaterThan(clip.bytes, 0)
        XCTAssertGreaterThan(clip.seconds, 1.5)
        let asset = AVURLAsset(url: url)
        XCTAssertGreaterThan(CMTimeGetSeconds(asset.duration), 1.5)
        XCTAssertFalse(asset.tracks(withMediaType: .video).isEmpty)
        buf.stop()
    }
}
