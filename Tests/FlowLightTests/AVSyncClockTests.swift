import XCTest
@testable import FlowLightKit

final class AVSyncClockTests: XCTestCase {

    func testTargetOccupancyDefaults() {
        let c = AVSyncClock(videoDelay: 0, userOffsetMs: 0, targetBuffer: 0.04)
        XCTAssertEqual(c.targetOccupancy, 0.04, accuracy: 1e-9)
    }

    func testTargetOccupancyWithInterpolationDelay() {
        let c = AVSyncClock(videoDelay: 1.0 / 30.0, userOffsetMs: 0, targetBuffer: 0.04)
        XCTAssertEqual(c.targetOccupancy, 0.04 + 1.0 / 30.0, accuracy: 1e-9)
    }

    func testUserOffsetShiftsTarget() {
        let c = AVSyncClock(videoDelay: 1.0 / 30.0, userOffsetMs: 100, targetBuffer: 0.04)
        XCTAssertEqual(c.targetOccupancy, 0.04 + 1.0 / 30.0 + 0.1, accuracy: 1e-9)
    }

    func testTargetClampsAtZero() {
        let c = AVSyncClock(videoDelay: 0, userOffsetMs: -500, targetBuffer: 0.04)
        XCTAssertEqual(c.targetOccupancy, 0, accuracy: 1e-9)
    }

    func testDrift() {
        let c = AVSyncClock(videoDelay: 1.0 / 30.0, userOffsetMs: 0, targetBuffer: 0.04)
        let target = c.targetOccupancy
        XCTAssertEqual(c.drift(occupancy: target), .ok)
        XCTAssertEqual(c.drift(occupancy: target + 0.01), .ok)
        XCTAssertEqual(c.drift(occupancy: target + 0.05), .high)
        XCTAssertEqual(c.drift(occupancy: target - 0.05), .low)
    }
}
