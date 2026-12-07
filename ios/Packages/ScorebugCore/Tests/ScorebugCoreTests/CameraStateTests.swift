import Foundation
import XCTest
import ScorebugCore

/// The camera's publish URL is a credential: it is checked as a publish destination when decoded,
/// and kept out of every description.
final class CameraStateTests: XCTestCase {
    /// Cloudflare Stream's SRT URL: its passphrase and its own stream ID.
    private let streamURL = "srt://live.cloudflare.com:778?passphrase=0123456789abcdef0123&streamid=f256e6ea9341d51eea64c9454659e576"

    private func state(publishUrl: String?) throws -> CameraState {
        let fixture = try Data(contentsOf: XCTUnwrap(Bundle.module.url(forResource: "team-stream-v1", withExtension: "json", subdirectory: "Fixtures")))
        let root = try XCTUnwrap(JSONSerialization.jsonObject(with: fixture) as? [String: Any])
        var object = try XCTUnwrap(root["cameraState"] as? [String: Any])
        object["publishUrl"] = publishUrl ?? NSNull()
        return try JSONDecoder().decode(CameraState.self, from: JSONSerialization.data(withJSONObject: object))
    }

    func testAcceptsTheStreamPublishURL() throws {
        let url = try XCTUnwrap(state(publishUrl: streamURL).publishURL)
        XCTAssertEqual(url.absoluteString, streamURL)
        XCTAssertEqual(url.host, "live.cloudflare.com")
        XCTAssertEqual(url.port, 778)
        XCTAssertNil(try state(publishUrl: nil).publishURL)
    }

    func testAcceptsIPv6AndDecodedQueryValues() throws {
        let url = try XCTUnwrap(state(publishUrl: "srt://[::1]:8890?pkt_size=1316&streamid=publish%3Ascorebug%3Dx").publishURL)
        XCTAssertEqual(url.host, "::1")
    }

    func testAnInvalidPublishDestinationDecodesAsNil() throws {
        for url in ["rtmp://x", "https://localhost:8890?streamid=abc", "srt:///?streamid=abc", "srt://localhost?streamid=abc",
                    "srt://localhost:0?streamid=abc", "srt://localhost:65536?streamid=abc",
                    "srt://user:password@localhost:8890?streamid=abc", "srt://localhost:8890?streamid=abc#fragment", "not a url"] {
            XCTAssertNil(try state(publishUrl: url).publishURL, url)
        }
    }

    func testRequiresOneIntactStreamID() throws {
        let stream = "f256e6ea9341d51eea64c9454659e576"
        let invalidQueries = [
            "", "streamid", "streamid=", "streamid=\(stream)&streamid=\(stream)", "streamid=\(stream)&streamid=",
            "streamid=\(stream)%0A", "streamid=\(stream)%00", "streamid=a%20b", "streamid=" + String(repeating: "a", count: 513),
        ]
        for query in invalidQueries {
            XCTAssertNil(try state(publishUrl: "srt://live.cloudflare.com:778?\(query)").publishURL, query)
        }
    }

    func testDescriptionsNeverShowThePublishURL() throws {
        let camera = try state(publishUrl: streamURL)
        var dumpOutput = ""
        dump(camera, to: &dumpOutput)
        for description in [String(describing: camera), String(reflecting: camera), dumpOutput] {
            XCTAssertFalse(description.contains("0123456789abcdef0123"))
            XCTAssertFalse(description.contains("srt://"))
        }
    }

    func testPreviewRequestDecodesAsAFrameRateOrNil() throws {
        let fixture = try Data(contentsOf: XCTUnwrap(Bundle.module.url(forResource: "team-stream-v1", withExtension: "json", subdirectory: "Fixtures")))
        let root = try XCTUnwrap(JSONSerialization.jsonObject(with: fixture) as? [String: Any])
        var object = try XCTUnwrap(root["cameraState"] as? [String: Any])
        XCTAssertNil(try JSONDecoder().decode(CameraState.self, from: JSONSerialization.data(withJSONObject: object)).preview)
        object["preview"] = ["fps": 2]
        let asked = try JSONDecoder().decode(CameraState.self, from: JSONSerialization.data(withJSONObject: object))
        XCTAssertEqual(asked.preview, PreviewRequest(fps: 2))
        object["preview"] = NSNull()
        XCTAssertNil(try JSONDecoder().decode(CameraState.self, from: JSONSerialization.data(withJSONObject: object)).preview)
    }
}
