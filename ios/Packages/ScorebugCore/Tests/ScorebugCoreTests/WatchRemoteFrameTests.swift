import Foundation
import XCTest
import ScorebugCore

final class WatchRemoteFrameTests: XCTestCase {
    func testAFrameRoundTrips() throws {
        let jpeg = Data((0..<2_000).map { UInt8($0 % 251) })
        let at = Date(timeIntervalSince1970: 1_765_000_000.25)
        let message = try XCTUnwrap(WatchRemote.frameMessage(jpeg: jpeg, capturedAt: at))
        XCTAssertEqual(message["frame"] as? Data, jpeg)
        XCTAssertEqual(message["frameAt"] as? Double, 1_765_000_000.25)
        let decoded = try XCTUnwrap(WatchRemote.decodeFrame(message))
        XCTAssertEqual(decoded.jpeg, jpeg)
        XCTAssertEqual(decoded.capturedAt, at)
    }

    func testAFrameOverTheLimitIsNotSent() {
        XCTAssertNotNil(WatchRemote.frameMessage(jpeg: Data(count: 60_000), capturedAt: Date()))
        XCTAssertNil(WatchRemote.frameMessage(jpeg: Data(count: 70_000), capturedAt: Date()))
    }

    func testDecodeRejectsMalformedFrames() {
        XCTAssertNil(WatchRemote.decodeFrame([:]))
        XCTAssertNil(WatchRemote.decodeFrame(["frame": Data([1]), "frameAt": "now"]))
        XCTAssertNil(WatchRemote.decodeFrame(["frame": Data(count: 70_000), "frameAt": 1.0]))
    }

    func testWatchCameraIntentRoundTrips() throws {
        let data = try JSONEncoder().encode(WatchRemote.Intent.watchCamera)
        XCTAssertEqual(try JSONSerialization.jsonObject(with: data) as? NSDictionary, ["type": "watchCamera"])
        XCTAssertEqual(try JSONDecoder().decode(WatchRemote.Intent.self, from: data), .watchCamera)
    }
}
