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

    func testBackendRejectsHDR() {
        let b = RIFEBackend()
        let cfg = InterpolationConfig(width: 1920, height: 1080, pixelFormat: .p010,
                                      phases: [0.5], multiplier: 2)
        XCTAssertThrowsError(try b.prepare(cfg))
    }
}
