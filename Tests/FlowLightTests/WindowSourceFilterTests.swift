import XCTest
@testable import FlowLightKit

final class WindowSourceFilterTests: XCTestCase {
    func testEligibleNormalWindow() {
        XCTAssertTrue(WindowSourceFilter.isEligible(width: 1280, height: 800,
                                                    processID: 123, ownProcessID: 999,
                                                    isOnScreen: true, hasApp: true))
    }

    func testFiltersOwnWindow() {
        XCTAssertFalse(WindowSourceFilter.isEligible(width: 1280, height: 800,
                                                     processID: 999, ownProcessID: 999,
                                                     isOnScreen: true, hasApp: true))
    }

    func testFiltersSmallOffscreenAndAppless() {
        XCTAssertFalse(WindowSourceFilter.isEligible(width: 120, height: 80,
                                                     processID: 123, ownProcessID: 999,
                                                     isOnScreen: true, hasApp: true))
        XCTAssertFalse(WindowSourceFilter.isEligible(width: 1280, height: 800,
                                                     processID: 123, ownProcessID: 999,
                                                     isOnScreen: false, hasApp: true))
        XCTAssertFalse(WindowSourceFilter.isEligible(width: 1280, height: 800,
                                                     processID: nil, ownProcessID: 999,
                                                     isOnScreen: true, hasApp: false))
    }

    func testPermittedByPreflightOrTitle() {
        XCTAssertTrue(WindowSourceFilter.isPermitted(preflight: true, otherWindowTitles: []))
        // preflight 缓存旧状态返回 false，但能看到其他应用窗口标题 = 已授权
        XCTAssertTrue(WindowSourceFilter.isPermitted(preflight: false,
                                                     otherWindowTitles: [nil, "", "  ", "文档"]))
        XCTAssertFalse(WindowSourceFilter.isPermitted(preflight: false,
                                                      otherWindowTitles: [nil, "", "   "]))
        XCTAssertFalse(WindowSourceFilter.isPermitted(preflight: false, otherWindowTitles: []))
    }

    func testPixelSizeEvenAndScaled() {
        let px = WindowSourceFilter.pixelSize(widthPoints: 801, heightPoints: 601, scale: 2)
        XCTAssertEqual(px.width, 1602)
        XCTAssertEqual(px.height, 1202)
        let odd = WindowSourceFilter.pixelSize(widthPoints: 333, heightPoints: 201, scale: 1)
        XCTAssertEqual(odd.width % 2, 0)
        XCTAssertEqual(odd.height % 2, 0)
    }

    func testPixelSizeClampsTo4K() {
        let px = WindowSourceFilter.pixelSize(widthPoints: 3840, heightPoints: 2160, scale: 2)
        XCTAssertLessThanOrEqual(px.width, 3840)
        XCTAssertLessThanOrEqual(px.height, 2160)
        XCTAssertEqual(px.width, 3840)
        XCTAssertEqual(px.height, 2160)
    }
}
