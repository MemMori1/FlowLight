import XCTest
@testable import FlowLightKit

final class SettingsTests: XCTestCase {

    func testDefaults() {
        let s = AppSettings.default
        XCTAssertEqual(s.schemaVersion, 1)
        XCTAssertEqual(s.interpolation.mode, .auto)
        XCTAssertEqual(s.interpolation.sigma, 4.0)
        XCTAssertEqual(s.audio.bufferMs, 40)
        XCTAssertEqual(s.recording.bitrateMbps, 60)
    }

    func testRoundTrip() throws {
        var s = AppSettings.default
        s.interpolation.mode = .x4
        s.audio.offsetMs = -25
        let data = try JSONEncoder().encode(s)
        let back = try JSONDecoder().decode(AppSettings.self, from: data)
        XCTAssertEqual(back, s)
    }

    func testSaveLoad() throws {
        let url = URL(fileURLWithPath: NSTemporaryDirectory()).appendingPathComponent("flowlight-settings-test.json")
        var s = AppSettings.default
        s.display.mode = .window
        try s.save(to: url)
        let back = AppSettings.load(from: url)
        XCTAssertEqual(back, s)
        try? FileManager.default.removeItem(at: url)
    }

    func testNewModesRoundTrip() throws {
        for mode in [InterpolationSettings.Mode.adaptive, .x3] {
            var s = AppSettings.default
            s.interpolation.mode = mode
            let data = try JSONEncoder().encode(s)
            let back = try JSONDecoder().decode(AppSettings.self, from: data)
            XCTAssertEqual(back.interpolation.mode, mode)
        }
    }

    func testOldSettingsJSONStillDecodes() throws {
        // 旧版 settings.json：mode 只有 auto/off/x2/x4，hdr 无 peakNits —— 必须照常读入不丢设置
        let json = """
        {"schemaVersion":1,"showHUD":false,"preferHDR":true,
         "hdr":{"toneMapEnabled":true,"whiteNits":180,"exposure":1.2},
         "interpolation":{"mode":"x4","quality":"quality","sigma":5,"maxFlow":96,"confMin":0.03},
         "upscale":{"enabled":false,"mode":"auto"},
         "audio":{"enabled":true,"offsetMs":-20,"bufferMs":60},
         "recording":{"codec":"proRes422","bitrateMbps":120,"includeAudio":false,"source":"display"},
         "display":{"mode":"window"},
         "shortcuts":{"toggle":"⌥⌘S","hud":"⌥⌘H","screenshot":"⌥⌘P"},
         "advanced":{"forceBackend":"auto"},
         "deviceProfiles":{}}
        """
        let s = try JSONDecoder().decode(AppSettings.self, from: Data(json.utf8))
        XCTAssertEqual(s.interpolation.mode, .x4)
        XCTAssertEqual(s.interpolation.sigma, 5)
        XCTAssertEqual(s.hdr.peakNits, 1000)   // 缺字段用默认
        XCTAssertFalse(s.showHUD)
        XCTAssertEqual(s.audio.offsetMs, -20)
    }

    func testUnknownModeFallsBackToAuto() throws {
        // 新版写、旧版读（或手改坏值）：未知 mode 回退 auto，不丢整份设置
        let json = #"{"mode":"x8","quality":"ultra","sigma":7}"#
        let s = try JSONDecoder().decode(InterpolationSettings.self, from: Data(json.utf8))
        XCTAssertEqual(s.mode, .auto)
        XCTAssertEqual(s.quality, .balanced)
        XCTAssertEqual(s.sigma, 7)
    }

    func testSaveCreatesMissingDirectory() throws {
        let dir = URL(fileURLWithPath: NSTemporaryDirectory())
            .appendingPathComponent("flowlight-settings-\(UUID().uuidString)/nested")
        let url = dir.appendingPathComponent("settings.json")
        var s = AppSettings.default
        s.interpolation.mode = .adaptive
        try s.save(to: url)
        XCTAssertEqual(AppSettings.load(from: url).interpolation.mode, .adaptive)
        try? FileManager.default.removeItem(at: dir.deletingLastPathComponent())
    }

    func testLoadMissingReturnsDefault() {
        let url = URL(fileURLWithPath: "/tmp/definitely-not-exists-\(UUID().uuidString).json")
        XCTAssertEqual(AppSettings.load(from: url), AppSettings.default)
    }
}
