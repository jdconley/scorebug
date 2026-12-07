import CoreGraphics
import Foundation
import ImageIO
import ScorebugCore
import UniformTypeIdentifiers
import XCTest

@MainActor final class CameraPreviewModelTests: XCTestCase {
    private var server: FakeScorebugServer!
    private let access = TeamAccess(endpoint: "https://scorebug.live", token: "session", teamId: "t1", deviceId: "scorer-phone")

    /// A clock the fake sleep moves forward, so a poll loop runs in no time.
    private final class Clock: @unchecked Sendable {
        var date = Date(timeIntervalSince1970: 1_000_000)
        var sleeps = 0
        var slept: [Duration] = []
        let limit: Int
        init(limit: Int) { self.limit = limit }
    }

    override func setUp() async throws { server = FakeScorebugServer() }

    private static func jpeg() -> Data {
        let context = CGContext(data: nil, width: 8, height: 8, bitsPerComponent: 8, bytesPerRow: 0,
                                space: CGColorSpaceCreateDeviceRGB(), bitmapInfo: CGImageAlphaInfo.noneSkipLast.rawValue)!
        context.setFillColor(CGColor(red: 0.1, green: 0.5, blue: 0.9, alpha: 1))
        context.fill(CGRect(x: 0, y: 0, width: 8, height: 8))
        let data = NSMutableData()
        let destination = CGImageDestinationCreateWithData(data, UTType.jpeg.identifier as CFString, 1, nil)!
        CGImageDestinationAddImage(destination, context.makeImage()!, nil)
        CGImageDestinationFinalize(destination)
        return data as Data
    }

    private func makeModel(_ clock: Clock, fps: Int = 1) -> CameraPreviewModel {
        let server = server!
        return CameraPreviewModel(
            access: access, fps: fps,
            client: { MatchHTTPClient(endpoint: try! ScoringEndpoint($0.endpoint), transport: { try await server.respond($0) }).team($0.teamId) },
            now: { clock.date },
            sleep: { duration in
                clock.sleeps += 1
                clock.slept.append(duration)
                if clock.sleeps >= clock.limit { throw CancellationError() }
                clock.date.addTimeInterval(Double(duration.components.seconds) + Double(duration.components.attoseconds) / 1e18)
            })
    }

    /// Runs one poll per reply: the fake sleep gives up after the last one.
    private func run(_ replies: [FakeScorebugServer.FrameReply], fps: Int = 1, clock: Clock? = nil) async -> CameraPreviewModel {
        await server.script(frames: replies)
        let model = makeModel(clock ?? Clock(limit: replies.count), fps: fps)
        await model.run()
        return model
    }

    func testAFrameShows() async {
        let jpeg = Self.jpeg()
        let model = await run([.frame(jpeg, tag: "\"a\"", ageMs: 400)], fps: 2)
        XCTAssertEqual(model.state, .showing)
        XCTAssertNotNil(model.image)
        XCTAssertEqual(model.jpeg, jpeg)
        XCTAssertEqual(model.capturedAt, Date(timeIntervalSince1970: 1_000_000).addingTimeInterval(-0.4))
        let requests = await server.frameRequests
        XCTAssertEqual(requests.first?.fps, "2")
        XCTAssertNil(requests.first?.ifNoneMatch)
    }

    func testTheSecondPollSendsTheTagAndUnchangedKeepsTheImage() async {
        let model = await run([.frame(Self.jpeg(), tag: "\"a\"", ageMs: 100), .unchanged, .unchanged])
        XCTAssertEqual(model.state, .showing)
        XCTAssertNotNil(model.image)
        let requests = await server.frameRequests
        XCTAssertEqual(requests.map(\.ifNoneMatch), [nil, "\"a\"", "\"a\""])
    }

    func testNoFrameForThreeSecondsMeansNoCamera() async {
        let model = await run([.frame(Self.jpeg(), tag: "\"a\"", ageMs: 100), .none, .none, .none, .none])
        XCTAssertEqual(model.state, .noCamera)
        XCTAssertNil(model.image)
        XCTAssertNil(model.jpeg)
    }

    func testThreePollsWithoutAFrameAreNotYetNoCamera() async {
        let model = await run([.none, .none, .none])
        XCTAssertEqual(model.state, .waiting)
    }

    func testAFrameAfterNoCameraShowsAgain() async {
        let model = await run([.none, .none, .none, .none, .frame(Self.jpeg(), tag: "\"b\"", ageMs: 50)])
        XCTAssertEqual(model.state, .showing)
        XCTAssertNotNil(model.image)
    }

    func testAnOldFrameMeansNoCamera() async {
        let model = await run([.frame(Self.jpeg(), tag: "\"a\"", ageMs: 6000)])
        XCTAssertEqual(model.state, .noCamera)
        XCTAssertNil(model.image)
    }

    func testAnUnchangedFrameThatGrowsOldMeansNoCamera() async {
        let model = await run([.frame(Self.jpeg(), tag: "\"a\"", ageMs: 100)] + Array(repeating: .unchanged, count: 6))
        XCTAssertEqual(model.state, .noCamera)
        XCTAssertNil(model.image)
    }

    func testNetworkErrorsKeepTheImageThenGiveNoCamera() async {
        let brief = await run([.frame(Self.jpeg(), tag: "\"a\"", ageMs: 0), .unreachable, .status(500)])
        XCTAssertEqual(brief.state, .showing, "two seconds of errors keep the last image")
        XCTAssertNotNil(brief.image)

        let long = await run([.frame(Self.jpeg(), tag: "\"a\"", ageMs: 0)] + Array(repeating: .unreachable, count: 6))
        XCTAssertEqual(long.state, .noCamera)
        XCTAssertNil(long.image)
    }

    func testOnFrameFiresOncePerNewTag() async {
        let first = Self.jpeg(), second = Self.jpeg() + Data([0])
        await server.script(frames: [.frame(first, tag: "\"a\"", ageMs: 200), .unchanged, .frame(second, tag: "\"b\"", ageMs: 100), .unchanged])
        let model = makeModel(Clock(limit: 4))
        var seen: [(Data, Date)] = []
        model.onFrame = { seen.append(($0, $1)) }
        await model.run()
        XCTAssertEqual(seen.map(\.0), [first, second])
        XCTAssertEqual(seen.map(\.1), [Date(timeIntervalSince1970: 1_000_000 - 0.2), Date(timeIntervalSince1970: 1_000_002 - 0.1)])
    }

    func testCancellingStopsTheRequests() async throws {
        await server.script(frames: [.frame(Self.jpeg(), tag: "\"a\"", ageMs: 0)])
        let server = server!
        let model = CameraPreviewModel(
            access: access, fps: 20,
            client: { MatchHTTPClient(endpoint: try! ScoringEndpoint($0.endpoint), transport: { try await server.respond($0) }).team($0.teamId) })
        let task = Task { await model.run() }
        while await server.frameRequests.count < 3 { try await Task.sleep(for: .milliseconds(10)) }
        task.cancel()
        await task.value
        let stopped = await server.frameRequests.count
        try await Task.sleep(for: .milliseconds(200))
        let later = await server.frameRequests.count
        XCTAssertEqual(later, stopped)
    }

    func testErrorsBackOffUpToEightSecondsAndAnAnswerResets() async {
        let clock = Clock(limit: 10)
        _ = await run(Array(repeating: .unreachable, count: 6) + [.unchanged, .unreachable, .unreachable, .unreachable], clock: clock)
        XCTAssertEqual(clock.slept.prefix(9).map { $0 / .seconds(1) }, [2, 4, 8, 8, 8, 8, 1, 2, 4])
        let requests = await server.frameRequests.count
        XCTAssertEqual(requests, 10, "the requests thin out, they do not stop")
    }

    func testAGoneCameraIsPolledEveryTwoSecondsUntilAFrameArrives() async {
        let clock = Clock(limit: 7)
        let model = await run([.none, .none, .none, .none, .none, .none, .frame(Self.jpeg(), tag: "\"a\"", ageMs: 0)], clock: clock)
        XCTAssertEqual(clock.slept.map { $0 / .seconds(1) }, [1, 1, 1, 2, 2, 2, 1])
        XCTAssertEqual(model.state, .showing)
    }

    func testAStaleFrameKeepsItsTag() async {
        _ = await run([.frame(Self.jpeg(), tag: "\"a\"", ageMs: 6000), .unchanged])
        let requests = await server.frameRequests
        XCTAssertEqual(requests.map(\.ifNoneMatch), [nil, "\"a\""])
    }

    func testTheClientIsBuiltOncePerRun() async {
        let server = server!
        var built = 0
        let clock = Clock(limit: 4)
        let model = CameraPreviewModel(
            access: access, fps: 1,
            client: { built += 1; return MatchHTTPClient(endpoint: try! ScoringEndpoint($0.endpoint), transport: { try await server.respond($0) }).team($0.teamId) },
            now: { clock.date }, sleep: { _ in clock.sleeps += 1; if clock.sleeps >= 4 { throw CancellationError() } })
        await model.run()
        XCTAssertEqual(built, 1)
    }
}
