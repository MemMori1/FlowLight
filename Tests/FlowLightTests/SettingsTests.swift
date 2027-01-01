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

    func testLoadMissingReturnsDefault() {
        let url = URL(fileURLWithPath: "/tmp/definitely-not-exists-\(UUID().uuidString).json")
        XCTAssertEqual(AppSettings.load(from: url), AppSettings.default)
    }
}
