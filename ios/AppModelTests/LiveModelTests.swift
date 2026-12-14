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

    private func makeModel(sinkFactory: @escaping RecordingLibrary.SinkFactory = testArchiveSink) async
        -> (LiveModel, SimulatedCamera, FakeImporter) {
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
                             configuredSourceFactory: { try backend.recordingSource(profile: $0) }, sinkFactory: sinkFactory)
        let streaming = CameraStreamModel(storage: CameraClaimMemoryStorage(), clientFactory: factory)
        film.onCaptureChanged = { [weak streaming] in streaming?.captureChanged($0) }
        let live = LiveModel(access: access, day: day, film: film, camera: camera, streaming: streaming)
        live.toastDuration = .milliseconds(300)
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

    /// The app going to the background saves the video the way the shutter does (RootView).
    func testGoingToTheBackgroundNamesTheVideoAfterTheMatchOnAir() async throws {
        let (live, _, importer) = await makeModel()
        await live.claimCamera(deviceName: "Bench iPhone", resume: false)
        await live.camera.open()
        await live.startRecording()
        await live.film.stop(namedBy: live.streaming)
        await eventually { await importer.imports.count == 1 }
        let name = await importer.imports.first?.fileName
        XCTAssertTrue(name?.hasSuffix(" Eagles vs Hawks.mp4") == true, String(describing: name))
    }

    func testGoingToTheBackgroundWithNothingOnAirNamesItAWarmup() async throws {
        await server.setStream("t1") { $0.onAir = nil }
        let (live, _, importer) = await makeModel()
        await live.claimCamera(deviceName: "Bench iPhone", resume: false)
        await live.camera.open()
        await live.startRecording()
        await live.film.stop(namedBy: live.streaming)
        await eventually { await importer.imports.count == 1 }
        let name = await importer.imports.first?.fileName
        XCTAssertTrue(name?.hasSuffix(" warmup.mp4") == true, String(describing: name))
        XCTAssertFalse(name?.hasSuffix(" Scorebug.mp4") == true)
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

    func testAnotherPhoneTakingTheCameraLeavesThisPhoneRecording() async throws {
        let (live, _, importer) = await makeModel()
        await live.claimCamera(deviceName: "Bench iPhone", resume: false)
        await live.camera.open()
        await live.startRecording()
        try await takeCamera(from: live)
        XCTAssertTrue(live.isRecording, "it keeps its local recording until you stop it")
        XCTAssertEqual(live.light, .rec, "recording only: viewers see the other phone")
        XCTAssertNil(live.streamNote, "the moved notice says it")
        XCTAssertTrue(live.canPressShutter)
        let imported = await importer.imports.count
        XCTAssertEqual(imported, 0)

        // The shutter still stops it, saved under the match on air.
        await live.stopRecording()
        await eventually { await importer.imports.count == 1 }
        let name = await importer.imports.first?.fileName
        XCTAssertTrue(name?.hasSuffix(" Eagles vs Hawks.mp4") == true, String(describing: name))

        // And starts another, record-only.
        await live.startRecording()
        XCTAssertTrue(live.isRecording)
        XCTAssertEqual(live.light, .rec)
        XCTAssertNil(live.streaming.quality, "not publishing")
        await live.film.stop()
    }

    func testAMovedPhoneStillRollsOverWhenTheMatchOnAirEnds() async throws {
        let (live, _, importer) = await makeModel()
        await live.claimCamera(deviceName: "Bench iPhone", resume: false)
        await live.camera.open()
        await live.startRecording()
        try await takeCamera(from: live)
        // The heartbeat still tells a moved phone what's on air: its files follow the matches.
        await server.end("m1")
        await live.streaming.poll()
        try await feedUntilImported(importer)
        let name = await importer.imports.first?.fileName
        XCTAssertTrue(name?.hasSuffix(" Eagles vs Hawks.mp4") == true, String(describing: name))
        XCTAssertTrue(live.isRecording, "filming carries on into the next file")
        XCTAssertTrue(live.isMoved)
        await live.film.stop()
    }

    /// The scorer ended the match offline; it reached the server a minute later, with the time it
    /// really ended. The match's video stops there, and the rest is saved as a warmup.
    func testAMatchEndedOfflineIsCutWhereItEnded() async throws {
        // Each file is 120 s of 2 s segments.
        let (live, _, importer) = await makeModel(sinkFactory: segmentedTestSink(count: 60))
        await live.claimCamera(deviceName: "Bench iPhone", resume: false)
        await live.camera.open()
        await live.startRecording()
        // The camera hears 60 s after the end, by its clock. Whole seconds: the server's dates
        // carry milliseconds only.
        let heardAt = Date(timeIntervalSinceReferenceDate: Date().timeIntervalSinceReferenceDate.rounded(.down))
        live.film.now = { heardAt }
        let endedAt = heardAt.addingTimeInterval(-60)
        await server.end("m1", at: endedAt)
        await live.streaming.poll()
        try await feedUntilImported(importer, count: 2)
        let names = await importer.imports.map(\.fileName)
        // Named like any footage with nothing on air, for when the match ended.
        XCTAssertEqual(names.first, RecordingName.fileName(startedAt: endedAt, title: live.streaming.warmupTitle))
        XCTAssertTrue(live.streaming.warmupTitle.hasSuffix(" warmup"))
        XCTAssertTrue(names.last?.hasSuffix(" Eagles vs Hawks.mp4") == true, String(describing: names))
        XCTAssertTrue(live.isRecording, "filming carries on into the next file")
        await live.film.stop()
        await eventually { live.film.recordings.count == 3 && live.film.savingIDs.isEmpty }
        XCTAssertEqual(live.film.recordings.map(\.duration).sorted(), [60, 60, 120], "cut a minute before the end")
    }

    /// The scorer ended the match and started the next one, both offline: they reach the server
    /// together, so the footage after the end is the next match's start, and is named for it.
    func testALateEndWithTheNextMatchOnAirNamesTheRestForThatMatch() async throws {
        await server.addMatch(makeSnapshot(id: "m2", status: .upcoming, scorer: "camera-phone", teams: ("Eagles", "Falcons")), team: "t1")
        let (live, _, importer) = await makeModel(sinkFactory: segmentedTestSink(count: 60))
        await live.claimCamera(deviceName: "Bench iPhone", resume: false)
        await live.camera.open()
        await live.startRecording()
        let heardAt = Date(timeIntervalSinceReferenceDate: Date().timeIntervalSinceReferenceDate.rounded(.down))
        live.film.now = { heardAt }
        let endedAt = heardAt.addingTimeInterval(-60)
        await server.end("m1", at: endedAt)
        await server.setStream("t1") { $0.onAir = "m2" }
        await live.streaming.poll()
        try await feedUntilImported(importer, count: 2)
        let names = await importer.imports.map(\.fileName)
        XCTAssertEqual(names.first, RecordingName.fileName(startedAt: endedAt, title: live.streaming.closingTitle(for: "m2")))
        XCTAssertTrue(names.first?.hasSuffix(" Eagles vs Falcons.mp4") == true, String(describing: names))
        XCTAssertTrue(names.last?.hasSuffix(" Eagles vs Hawks.mp4") == true, String(describing: names))
        await live.film.stop()
    }

    /// The rollover gave up (its next file didn't start): its lookup of the end time reads the
    /// schedule no more.
    func testACancelledEndLookupReadsNoMore() async throws {
        let (live, _, _) = await makeModel()
        func scheduleReads() async -> Int { await server.requests.filter { $0.path.hasSuffix("/schedule") }.count }
        let before = await scheduleReads()
        let lookup = Task { await live.endedAt(of: "m1") }
        lookup.cancel()
        let cancelled = await lookup.value
        XCTAssertNil(cancelled)
        let afterCancelled = await scheduleReads()
        XCTAssertEqual(afterCancelled, before)
        // Uncancelled, the same lookup reads twice for a match still on air.
        let ended = await live.endedAt(of: "m1")
        XCTAssertNil(ended)
        let afterUncancelled = await scheduleReads()
        XCTAssertEqual(afterUncancelled, before + 2)
    }

    /// An ordinary end (heard on the next heartbeat) closes the whole file as the match.
    func testAMatchEndedJustNowIsNotCut() async throws {
        let (live, _, importer) = await makeModel(sinkFactory: segmentedTestSink(count: 60))
        await live.claimCamera(deviceName: "Bench iPhone", resume: false)
        await live.camera.open()
        await live.startRecording()
        await server.end("m1")
        await live.streaming.poll()
        try await feedUntilImported(importer)
        // The rollover's save is done once nothing is saving.
        await eventually { live.film.savingIDs.isEmpty }
        let names = await importer.imports.map(\.fileName)
        XCTAssertEqual(names.count, 1)
        XCTAssertTrue(names.first?.hasSuffix(" Eagles vs Hawks.mp4") == true, String(describing: names))
        await live.film.stop()
    }

    func testARolloverShowsWhereTheVideoWentForAMoment() async throws {
        let (live, _, importer) = await makeModel()
        await live.claimCamera(deviceName: "Bench iPhone", resume: false)
        await live.camera.open()
        await live.startRecording()
        await server.end("m1")
        await live.streaming.poll()
        try await feedUntilImported(importer)
        await eventually { live.toast?.text == "Saved to Photos: Eagles vs Hawks" }
        XCTAssertTrue(live.toast?.saved == true)
        XCTAssertNil(live.banner)
        XCTAssertTrue(live.isRecording, "filming carries on into the next file")
        await eventually { live.toast == nil }
        await live.film.stop()
    }

    func testARecordingProblemStaysUntilDismissed() async throws {
        let (live, _, importer) = await makeModel()
        await importer.refuse()
        await live.claimCamera(deviceName: "Bench iPhone", resume: false)
        await live.camera.open()
        await live.startRecording()
        await live.stopRecording()
        let problem = "Not saved to Photos. Allow Scorebug to add photos in Settings, then tap Save."
        await eventually { live.recordingProblem == problem }
        XCTAssertEqual(live.banner, problem)
        XCTAssertNotEqual(live.toast?.text, problem, "a problem isn't a passing toast")
        try await Task.sleep(for: live.toastDuration * 3)
        XCTAssertNil(live.toast, "the news has gone")
        XCTAssertEqual(live.banner, problem, "the problem hasn't")
        live.dismissProblem()
        XCTAssertNil(live.banner)

        // A new recording starting moves on from an old problem too.
        await live.startRecording()
        await live.stopRecording()
        await eventually { live.recordingProblem == problem }
        await live.startRecording()
        XCTAssertNil(live.recordingProblem)
        await live.film.stop()
    }

    /// Another phone takes the camera; this one hears it on its next heartbeat.
    private func takeCamera(from live: LiveModel) async throws {
        await server.setStream("t1") { $0.camera?.epoch += 1; $0.camera?.deviceName = "Coach iPad" }
        await live.streaming.poll()
        XCTAssertEqual(live.movedTo, "Coach iPad")
    }

    /// Frames for the camera until a closed file reaches Photos (the next file starts on a frame).
    private func feedUntilImported(_ importer: FakeImporter, count: Int = 1) async throws {
        var frame: Int64 = 1
        let deadline = ContinuousClock.now + .seconds(5)
        while await importer.imports.isEmpty, ContinuousClock.now < deadline {
            latest.source?.send(try testVideoSample(at: CMTime(value: frame, timescale: 30)))
            frame += 10
            try await Task.sleep(for: .milliseconds(5))
        }
        await eventually { await importer.imports.count == count }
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

    func testStopRecordingAndStreamDiscardsPostMatchTailAndEndsStream() async throws {
        await server.setStream("t1") { $0.state = .live }
        let (live, _, importer) = await makeModel()
        await live.day.refresh()
        await live.claimCamera(deviceName: "Tripod iPhone", resume: false)
        await live.camera.open()
        await live.startRecording()
        XCTAssertFalse(live.hasPostMatchTail)

        await server.end("m1")
        await live.streaming.poll()
        try await feedUntilImported(importer, count: 1)
        await eventually { live.film.savingIDs.isEmpty }
        XCTAssertTrue(live.hasPostMatchTail, "after rollover with no next match, the new clip is a post-match tail")

        await live.stopRecordingAndStream()
        XCTAssertFalse(live.isRecording)
        XCTAssertEqual(live.day.stream?.state, .off, "the team stream ends alongside the camera")
        let imports = await importer.imports
        XCTAssertEqual(imports.count, 1, "no short post-match warmup clip is saved to Photos")
        XCTAssertTrue(imports.first?.fileName.hasSuffix(" Eagles vs Hawks.mp4") == true)
    }

    func testNewMatchComingOnAirClearsPostMatchTailFlag() async throws {
        await server.addMatch(makeSnapshot(id: "m2", status: .upcoming, scorer: "camera-phone", teams: ("Eagles", "Falcons")), team: "t1")
        let (live, _, importer) = await makeModel()
        await live.claimCamera(deviceName: "Tripod iPhone", resume: false)
        await live.camera.open()
        await live.startRecording()

        await server.end("m1")
        await live.streaming.poll()
        try await feedUntilImported(importer, count: 1)
        XCTAssertTrue(live.hasPostMatchTail)

        await server.setStream("t1") { $0.onAir = "m2" }
        await live.streaming.poll()
        XCTAssertFalse(live.hasPostMatchTail, "starting a new match turns the file into real match footage")

        await live.stopRecording(discardPostMatchTail: true)
        await eventually { await importer.imports.count == 2 }
        let names = await importer.imports.map(\.fileName)
        XCTAssertTrue(names[1].hasSuffix(" Eagles vs Falcons.mp4") == true, String(describing: names))
    }
}
