import CoreMedia
import Foundation
import ScorebugCore
import ScorebugMedia
import XCTest

@MainActor final class LiveModelTests: XCTestCase {
    private var root: URL!
    private var defaults: UserDefaults!
    private var server: FakeScorebugServer!
    private let access = TeamAccess(endpoint: "https://scorebug.live", token: "session", teamId: "t1", deviceId: "camera-phone")

    override func setUp() async throws {
        root = testRecordingRoot()
        defaults = UserDefaults(suiteName: "live.tests.\(UUID().uuidString)")
        server = FakeScorebugServer()
        await server.signedIn("jd@example.com", token: "session", team: "t1")
        await server.addMatch(makeSnapshot(id: "m1", scorer: "camera-phone", teams: ("Eagles", "Hawks")), team: "t1")
        await server.setStream("t1") { $0.onAir = "m1" }
    }
    override func tearDown() async throws { try? FileManager.default.removeItem(at: root) }

    /// The camera's latest recording source, to feed it frames.
    private final class LatestSource: @unchecked Sendable { var source: FilmTestSource? }
    private let latest = LatestSource()

    private func makeModel() async -> (LiveModel, SimulatedCamera, FakeImporter) {
        let server = server!
        let factory: AppModel.ClientFactory = { MatchHTTPClient(endpoint: $0, transport: { try await server.respond($0) }) }
        let day = MatchDayModel(source: .team(access, teamName: "Eagles", role: .owner), clientFactory: factory,
                                outbox: MatchOutbox(directory: root.appendingPathComponent("outbox", isDirectory: true)))
        await day.refresh()
        let preferences = AppPreferences(defaults: defaults)
        let latest = latest
        let backend = SimulatedCamera { _ in let source = FilmTestSource(); latest.source = source; return source }
        let camera = CameraModel(backend: backend, preferences: preferences)
        let importer = FakeImporter()
        let film = FilmModel(library: RecordingLibrary(rootDirectory: root, importer: importer),
                             configuredSourceFactory: { try backend.recordingSource(profile: $0) }, sinkFactory: testArchiveSink)
        let streaming = CameraStreamModel(storage: CameraClaimMemoryStorage(), clientFactory: factory)
        film.onCaptureChanged = { [weak streaming] in streaming?.captureChanged($0) }
        let live = LiveModel(access: access, day: day, film: film, camera: camera, streaming: streaming)
        return (live, backend, importer)
    }

    func testTheCameraOpensWithoutRecordingUntilTheShutter() async throws {
        let (live, backend, _) = await makeModel()
        await live.claimCamera(deviceName: "Bench iPhone", resume: false)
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
        XCTAssertTrue(live.tapsScore, "filming the match on air: taps score it")
        XCTAssertEqual(live.light, .rec, "the team stream is off: recording only")
        XCTAssertEqual(live.streamNote?.text, "Stream off")
        await live.stopRecording()
        XCTAssertTrue(backend.isOpen, "the picture stays after a recording")
        XCTAssertTrue(live.tapsScore)
        await live.startRecording()
        XCTAssertTrue(live.isRecording)
        await live.film.stop()
        XCTAssertEqual(live.film.recordings.count, 2)
    }

    func testTheShutterNamesTheVideoAfterTheMatchOnAir() async throws {
        let (live, _, importer) = await makeModel()
        await live.claimCamera(deviceName: "Bench iPhone", resume: false)
        let claims = await server.requests.filter { $0.path == "/v1/teams/t1/camera" }
        XCTAssertEqual(claims.first?.body?["deviceName"] as? String, "Bench iPhone")
        await live.camera.open()
        await live.startRecording()
        await live.stopRecording()
        await eventually { await importer.imports.count == 1 }
        let name = await importer.imports.first?.fileName
        XCTAssertTrue(name?.hasSuffix(" Eagles vs Hawks.mp4") == true, String(describing: name))
    }

    func testAnotherPhoneTakingTheCameraSaysSo() async throws {
        let (live, _, _) = await makeModel()
        await live.claimCamera(deviceName: "Bench iPhone", resume: false)
        XCTAssertFalse(live.isMoved)
        await server.setStream("t1") { $0.camera?.epoch += 1; $0.camera?.deviceName = "Coach iPad" }
        await live.streaming.poll()
        XCTAssertTrue(live.isMoved)
        XCTAssertEqual(live.movedTo, "Coach iPad")
        XCTAssertNil(live.banner, "the status says it, not a banner")
        await live.claimCamera(deviceName: "Bench iPhone", resume: false)
        XCTAssertFalse(live.isMoved, "Take over brings it back")
    }

    func testAnotherPhoneTakingTheCameraSavesThisPhonesVideo() async throws {
        let (live, _, importer) = await makeModel()
        await live.claimCamera(deviceName: "Bench iPhone", resume: false)
        await live.camera.open()
        await live.startRecording()
        XCTAssertTrue(live.isRecording)
        await server.setStream("t1") { $0.camera?.epoch += 1; $0.camera?.deviceName = "Coach iPad" }
        await live.streaming.poll()
        await eventually { await importer.imports.count == 1 }
        XCTAssertFalse(live.isRecording, "the video stops with the camera role")
        let name = await importer.imports.first?.fileName
        XCTAssertTrue(name?.hasSuffix(" Eagles vs Hawks.mp4") == true, String(describing: name))
        XCTAssertFalse(live.canPressShutter, "Take over first")
        await live.startRecording()
        XCTAssertFalse(live.isRecording)
    }

    func testARolloverShowsWhereTheVideoWentForAMoment() async throws {
        let (live, _, importer) = await makeModel()
        await live.claimCamera(deviceName: "Bench iPhone", resume: false)
        await live.camera.open()
        await live.startRecording()
        await server.end("m1")
        await live.streaming.poll()
        // The next file starts on the next frame.
        var frame: Int64 = 1
        let deadline = ContinuousClock.now + .seconds(5)
        while await importer.imports.isEmpty, ContinuousClock.now < deadline {
            latest.source?.send(try testVideoSample(at: CMTime(value: frame, timescale: 30)))
            frame += 10
            try await Task.sleep(for: .milliseconds(5))
        }
        await eventually { await importer.imports.count == 1 }
        await eventually { live.toast?.text == "Saved to Photos: Eagles vs Hawks" }
        XCTAssertTrue(live.toast?.saved == true)
        XCTAssertTrue(live.isRecording, "filming carries on into the next file")
        await eventually(timeout: .seconds(6)) { live.toast == nil }
        await live.film.stop()
    }

    func testTheLightIsLiveOnlyWhenViewersSeeThisCamera() async throws {
        await server.setStream("t1") { $0.state = .live }
        let (live, _, _) = await makeModel()
        await live.claimCamera(deviceName: "Bench iPhone", resume: false)
        await live.camera.open()
        XCTAssertEqual(live.light, .off)
        XCTAssertEqual(live.streamNote?.text, "Stream live")
        XCTAssertEqual(live.streamNote?.warning, true, "viewers miss this camera")
    }

    func testLeavingSavesTheVideoAndReleasesTheCamera() async throws {
        let (live, _, _) = await makeModel()
        await live.claimCamera(deviceName: "Bench iPhone", resume: false)
        await live.camera.open()
        await live.startRecording()
        await live.leave()
        XCTAssertFalse(live.isRecording)
        XCTAssertEqual(live.film.recordings.count, 1)
        XCTAssertNil(live.streaming.state, "no longer the camera")
        let snapshot = await server.snapshot("m1")
        XCTAssertEqual(snapshot?.status, .active, "the match carries on")
    }

    func testAMatchAlreadyUnderWayScoresOnTap() async {
        await server.addMatch(makeSnapshot(id: "m1", home: 3, away: 1, scorer: "camera-phone"), team: "t1")
        let (live, _, _) = await makeModel()
        XCTAssertTrue(live.tapsScore)
    }
}
