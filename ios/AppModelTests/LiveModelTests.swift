import Foundation
import ScorebugCore
import ScorebugMedia
import XCTest

@MainActor final class LiveModelTests: XCTestCase {
    private var root: URL!
    private var defaults: UserDefaults!
    private var server: FakeScorebugServer!
    /// Set to hold every request to the server, like a gym with no signal.
    private let network = HeldNetwork()

    override func setUp() async throws {
        root = testRecordingRoot()
        defaults = UserDefaults(suiteName: "live.tests.\(UUID().uuidString)")
        server = FakeScorebugServer()
        await server.addMatch(makeSnapshot())
    }
    override func tearDown() async throws { try? FileManager.default.removeItem(at: root) }

    private func makeModel(recordOnly: Bool = true) async -> (LiveModel, SimulatedCamera) {
        let credential = await server.issueCredential(gameId: "m1", deviceId: "phone", role: .score)
        let session = MatchSession(kind: .filming, endpoint: "https://score.example.com", credential: credential,
                                   recordOnly: recordOnly, layout: CourtLayout(), startedAt: Date())
        let server = server!, network = network
        let client = MatchHTTPClient(endpoint: try! ScoringEndpoint(session.endpoint), transport: { request in
            await network.wait()
            return try await server.respond(request)
        })
        let board = ScoreboardModel(session: session, client: client, pendingStore: MemoryPendingCommandStore())
        await board.start()
        let preferences = AppPreferences(defaults: defaults)
        let backend = SimulatedCamera { _ in FilmTestSource() }
        let camera = CameraModel(backend: backend, preferences: preferences)
        let film = FilmModel(library: RecordingLibrary(rootDirectory: root, importer: FakeImporter()),
                             configuredSourceFactory: { try backend.recordingSource(profile: $0) }, sinkFactory: testArchiveSink)
        let streaming = CaptureStreamingModel(storage: CaptureMemoryStorage(nil), pendingStore: CaptureMemoryPending())
        return (LiveModel(session: session, access: nil, scoreboard: board, film: film, camera: camera,
                          streaming: streaming, preferences: preferences), backend)
    }

    func testTheCameraOpensWithoutRecordingUntilTheShutter() async {
        let (live, backend) = await makeModel()
        XCTAssertFalse(live.canPressShutter)
        await live.startRecording()
        XCTAssertEqual(live.film.state, .idle, "nothing to film before the camera is open")
        await live.camera.open()
        XCTAssertTrue(backend.isOpen)
        XCTAssertFalse(live.isRecording)
        XCTAssertFalse(live.tapsScore, "before filming, a tap focuses")
        XCTAssertTrue(live.canPressShutter)
        live.camera.update { $0.format = CameraFormat(framesPerSecond: 60) }
        await Task.yield()
        await live.startRecording()
        XCTAssertTrue(live.isRecording)
        XCTAssertEqual(live.film.currentCapture?.profile.framesPerSecond, 60)
        XCTAssertTrue(live.tapsScore)
        await live.stopRecording()
        XCTAssertTrue(backend.isOpen, "the picture stays after a recording")
        XCTAssertTrue(live.scoreboard.isActive, "the match stays open")
        XCTAssertTrue(live.tapsScore)
        XCTAssertFalse(live.finishing)
        await live.startRecording()
        XCTAssertTrue(live.isRecording)
        await live.film.stop()
        XCTAssertEqual(live.film.recordings.count, 2)
    }

    func testEndSavesTheVideoWithoutWaitingForTheServer() async {
        let (live, _) = await makeModel()
        await live.camera.open()
        await live.startRecording()
        await network.hold()
        let closing = live.finish(endMatch: true)
        XCTAssertNotNil(closing)
        XCTAssertNil(live.finish(endMatch: true), "ends once")
        let deadline = Date().addingTimeInterval(5)
        while !live.isSaved, Date() < deadline { try? await Task.sleep(for: .milliseconds(5)) }
        XCTAssertTrue(live.isSaved)
        XCTAssertTrue(live.scoreboard.isActive, "the server hasn't answered yet")
        while live.film.recordings.isEmpty, Date() < deadline { try? await Task.sleep(for: .milliseconds(5)) }
        // Finished, and on its way to (or already in) Photos.
        XCTAssertTrue([.completed, .inPhotos].contains(live.film.recordings.first?.status),
                      String(describing: live.film.recordings.first?.status))
        await network.release()
        await closing?.value
        XCTAssertTrue(live.scoreboard.isEnded)
    }

    func testLeavingKeepsTheMatchOpenAndNeedsTheRecordingStopped() async {
        let (live, _) = await makeModel()
        await live.camera.open()
        await live.startRecording()
        XCTAssertNil(live.leave())
        await live.stopRecording()
        let closing = live.leave()
        XCTAssertNotNil(closing)
        await closing?.value
        let snapshot = await server.snapshot("m1")
        XCTAssertEqual(snapshot?.status, .active)
    }

    func testAMatchAlreadyUnderWayScoresOnTap() async {
        await server.addMatch(makeSnapshot(home: 3, away: 1))
        let (live, _) = await makeModel()
        XCTAssertTrue(live.tapsScore)
    }
}

private actor HeldNetwork {
    private var held = false
    private var waiters: [CheckedContinuation<Void, Never>] = []
    func hold() { held = true }
    func release() { held = false; waiters.forEach { $0.resume() }; waiters = [] }
    func wait() async {
        guard held else { return }
        await withCheckedContinuation { waiters.append($0) }
    }
}
