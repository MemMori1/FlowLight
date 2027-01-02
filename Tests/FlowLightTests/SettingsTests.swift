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

extension SettingsTests {
    func testProfilesAndHotkeysRoundTrip() throws {
        var s = AppSettings.default
        var prof = SourceProfile()
        prof.name = "Infuse"; prof.interpolationMode = "x3"; prof.metalFX = false
        s.sourceProfiles["window-app:infuse"] = prof
        s.shortcuts.bindings["record"] = HotkeyBinding(keyCode: 15, modifiers: 2304, display: "⌥⌘R")
        let back = try JSONDecoder().decode(AppSettings.self, from: JSONEncoder().encode(s))
        XCTAssertEqual(back, s)
        XCTAssertEqual(back.sourceProfiles["window-app:infuse"]?.interpolationMode, "x3")
    }
    func testOldJSONGetsProfileAndHotkeyDefaults() throws {
        let json = #"{"schemaVersion":1,"showHUD":true,"shortcuts":{"toggle":"⌥⌘S"}}"#
        let s = try JSONDecoder().decode(AppSettings.self, from: Data(json.utf8))
        XCTAssertTrue(s.sourceProfiles.isEmpty)
        XCTAssertTrue(s.profileAutoApply)
        XCTAssertTrue(s.shortcuts.globalEnabled)
        XCTAssertEqual(s.shortcuts.bindings["interp"]?.display, "⌥⌘I")
        XCTAssertEqual(s.shortcuts.bindings.count, 5)  // +replay 回溯保存
    }
    func testFiltersRoundTripAndOldJSONDefaults() throws {
        var s = AppSettings.default
        s.filters.animeEnabled = true; s.filters.animeStrength = 0.9
        s.filters.sharpenEnabled = true; s.filters.sharpenStrength = 1.2
        var prof = SourceProfile(); prof.filters = s.filters
        s.sourceProfiles["window-app:infuse"] = prof
        let back = try JSONDecoder().decode(AppSettings.self, from: JSONEncoder().encode(s))
        XCTAssertEqual(back, s)
        XCTAssertTrue(back.filters.anyEnabled)
        let old = try JSONDecoder().decode(AppSettings.self,
            from: Data(#"{"schemaVersion":1}"#.utf8))
        XCTAssertEqual(old.filters, FilterSettings())
        XCTAssertFalse(old.filters.anyEnabled)
    }
    func testProfileKeyByApp() {
        XCTAssertEqual(SourceProfile.key(sourceID: "window:42", appName: "Infuse"), "window-app:infuse")
        XCTAssertEqual(SourceProfile.key(sourceID: "uvc:abc", appName: nil), "uvc:abc")
        XCTAssertEqual(SourceProfile.key(sourceID: "screen:1", appName: nil), "screen:1")
    }
}

extension SettingsTests {
    func testOutputModeRoundTripAndOldDefaults() throws {
        var s = AppSettings.default
        s.interpolation.outputMode = .targetFPS
        s.interpolation.targetFPS = 80
        var prof = SourceProfile()
        prof.outputMode = "targetFPS"; prof.targetFPS = 53.33
        s.sourceProfiles["window-app:infuse"] = prof
        let back = try JSONDecoder().decode(AppSettings.self, from: JSONEncoder().encode(s))
        XCTAssertEqual(back, s)
        XCTAssertEqual(back.interpolation.outputMode, .targetFPS)
        XCTAssertEqual(back.sourceProfiles["window-app:infuse"]?.targetFPS ?? 0, 53.33, accuracy: 0.01)
        // 旧 JSON 无出帧方式字段：默认按倍率、目标 80，不丢设置
        let old = try JSONDecoder().decode(AppSettings.self,
            from: Data(#"{"interpolation":{"mode":"x3"}}"#.utf8))
        XCTAssertEqual(old.interpolation.mode, .x3)
        XCTAssertEqual(old.interpolation.outputMode, .multiplier)
        XCTAssertEqual(old.interpolation.targetFPS, 80)
        // 未知 outputMode 回退 multiplier
        let bad = try JSONDecoder().decode(InterpolationSettings.self,
            from: Data(#"{"outputMode":"weird","targetFPS":72}"#.utf8))
        XCTAssertEqual(bad.outputMode, .multiplier)
        XCTAssertEqual(bad.targetFPS, 72)
    }
}

extension SettingsTests {
    func testLastSourceRoundTripAndOldDefaults() throws {
        var s = AppSettings.default
        s.lastSource = LastSourceSettings(id: "window:123", title: "Infuse · 电影", appName: "Infuse")
        let back = try JSONDecoder().decode(AppSettings.self, from: JSONEncoder().encode(s))
        XCTAssertEqual(back, s)
        XCTAssertTrue(back.lastSource.isUsable)
        // 旧 JSON 无 lastSource：默认空（空状态引导），不丢其他设置
        let old = try JSONDecoder().decode(AppSettings.self,
            from: Data(#"{"showHUD":false}"#.utf8))
        XCTAssertFalse(old.showHUD)
        XCTAssertFalse(old.lastSource.isUsable)
        // 旧版测试图案 id 不可用：不恢复、走空状态/采集卡自动选
        let legacy = LastSourceSettings(id: "test:1080", title: "测试图案", appName: "")
        XCTAssertFalse(legacy.isUsable)
    }
}
