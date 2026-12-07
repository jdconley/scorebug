import CoreGraphics
import Foundation
import ImageIO
import ScorebugCore
import UniformTypeIdentifiers
import XCTest

@MainActor final class PhoneWatchRelayTests: XCTestCase {
    private var server: FakeScorebugServer!
    private let access = TeamAccess(endpoint: "https://scorebug.live", token: "session", teamId: "t1", deviceId: "scorer-phone")
    private var clock = Date(timeIntervalSince1970: 2_000_000)
    private var sent: [[String: Any]] = []
    private var previews = 0

    override func setUp() async throws { server = FakeScorebugServer() }

    private static func jpeg(_ shade: CGFloat) -> Data {
        let context = CGContext(data: nil, width: 8, height: 8, bitsPerComponent: 8, bytesPerRow: 0,
                                space: CGColorSpaceCreateDeviceRGB(), bitmapInfo: CGImageAlphaInfo.noneSkipLast.rawValue)!
        context.setFillColor(CGColor(red: shade, green: 0.5, blue: 0.9, alpha: 1))
        context.fill(CGRect(x: 0, y: 0, width: 8, height: 8))
        let data = NSMutableData()
        let destination = CGImageDestinationCreateWithData(data, UTType.jpeg.identifier as CFString, 1, nil)!
        CGImageDestinationAddImage(destination, context.makeImage()!, nil)
        CGImageDestinationFinalize(destination)
        return data as Data
    }

    /// A relay whose preview polls a scripted server quickly; `preview: false` means no team is open.
    private func makeRelay(preview: Bool = true,
                           expirySleep: @escaping (Duration) async throws -> Void = { try await Task.sleep(for: $0) }) -> WatchFrameRelay {
        let server = server!
        let access = access
        return WatchFrameRelay(
            makePreview: { [unowned self] in
                previews += 1
                guard preview else { return nil }
                return CameraPreviewModel(
                    access: access, fps: 1,
                    client: { MatchHTTPClient(endpoint: try! ScoringEndpoint($0.endpoint), transport: { try await server.respond($0) }).team($0.teamId) },
                    sleep: { _ in try await Task.sleep(for: .milliseconds(5)) })
            },
            send: { [unowned self] in sent.append($0) },
            now: { [unowned self] in clock },
            sleep: expirySleep)
    }

    private func waitFor(_ what: String, _ done: () -> Bool) async throws {
        for _ in 0..<400 where !done() { try await Task.sleep(for: .milliseconds(10)) }
        XCTAssertTrue(done(), what)
    }

    func testARequestRelaysEachNewFrame() async throws {
        let first = Self.jpeg(0.1), second = Self.jpeg(0.8)
        await server.script(frames: [.frame(first, tag: "\"a\"", ageMs: 0), .frame(second, tag: "\"b\"", ageMs: 0)])
        let relay = makeRelay()
        relay.requested()
        try await waitFor("two frames") { sent.count >= 2 }
        XCTAssertEqual(sent.compactMap { WatchRemote.decodeFrame($0)?.jpeg }, [first, second])
        relay.stop()
    }

    func testNothingIsSentAfterTheWindowWithoutARequest() async throws {
        await server.script(frames: [.frame(Self.jpeg(0.1), tag: "\"a\"", ageMs: 0)])
        let relay = makeRelay()
        relay.requested()
        try await waitFor("first frame") { sent.count == 1 }
        clock.addTimeInterval(11)
        await server.script(frames: [.frame(Self.jpeg(0.2), tag: "\"b\"", ageMs: 0), .frame(Self.jpeg(0.3), tag: "\"c\"", ageMs: 0)])
        try await waitFor("preview cancelled") { !relay.isRunning }
        try await Task.sleep(for: .milliseconds(100))
        XCTAssertEqual(sent.count, 1)
    }

    func testAnotherRequestKeepsTheWindowOpen() async throws {
        await server.script(frames: [.frame(Self.jpeg(0.1), tag: "\"a\"", ageMs: 0)])
        let relay = makeRelay()
        relay.requested()
        try await waitFor("first frame") { sent.count == 1 }
        clock.addTimeInterval(8)
        relay.requested()
        clock.addTimeInterval(8)
        await server.script(frames: [.frame(Self.jpeg(0.2), tag: "\"b\"", ageMs: 0)])
        try await waitFor("second frame") { sent.count == 2 }
        XCTAssertTrue(relay.isRunning)
        relay.stop()
    }

    func testNoPreviewSendsNothing() async throws {
        let relay = makeRelay(preview: false)
        relay.requested()
        try await Task.sleep(for: .milliseconds(50))
        XCTAssertTrue(sent.isEmpty)
        XCTAssertFalse(relay.isRunning)
    }

    func testASecondRequestDoesNotStartASecondPreview() async throws {
        let relay = makeRelay()
        relay.requested()
        relay.requested()
        relay.requested()
        XCTAssertEqual(previews, 1)
        relay.stop()
    }

    func testWindowExpiresWhenNoNewFramesArrive() async throws {
        var slept: Duration?
        let relay = makeRelay(expirySleep: { duration in
            slept = duration
            try await Task.sleep(for: .milliseconds(30))
        })
        relay.requested()
        XCTAssertTrue(relay.isRunning)
        try await waitFor("expiry timer stops relay") { !relay.isRunning }
        XCTAssertEqual(slept, .seconds(WatchFrameRelay.window))
        XCTAssertTrue(sent.isEmpty)
    }
}
