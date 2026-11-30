import ScorebugMedia
import XCTest

final class CameraFormatTests: XCTestCase {
    func testZoomButtonsFollowTheLenses() {
        // iPhone Pro: ultra wide, main, 4x telephoto (raw factors 2 and 8).
        XCTAssertEqual(CameraCapabilities.lenses(switchOvers: [2, 8], wide: 2, hasUltraWide: true, maximum: 15), [0.5, 1, 2, 4])
        // A 2x telephoto already covers the middle.
        XCTAssertEqual(CameraCapabilities.lenses(switchOvers: [2, 4], wide: 2, hasUltraWide: true, maximum: 15), [0.5, 1, 2])
        XCTAssertEqual(CameraCapabilities.lenses(switchOvers: [2], wide: 2, hasUltraWide: true, maximum: 5), [0.5, 1, 2])
        // One lens, and one that can't zoom.
        XCTAssertEqual(CameraCapabilities.lenses(switchOvers: [], wide: 1, hasUltraWide: false, maximum: 5), [1, 2])
        XCTAssertEqual(CameraCapabilities.lenses(switchOvers: [], wide: 1, hasUltraWide: false, maximum: 1), [1])
    }

    func testOfferedFormatsStayWithinWhatRecordingEncodes() {
        XCTAssertEqual(CameraFormat.candidates.count, 9)
        XCTAssertFalse(CameraFormat.candidates.contains(CameraFormat(resolution: .uhd2160, framesPerSecond: 120)))
        XCTAssertEqual(CameraFormat(), CameraFormat(resolution: .hd1080, framesPerSecond: 30))
    }
}
