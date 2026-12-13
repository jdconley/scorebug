import AVFoundation
import Foundation
import ScorebugCore
import ScorebugMedia
import XCTest

@MainActor final class CameraStreamModelTests: XCTestCase {
    private var server: CameraTestServer!
    private var publishers: [LadderTestPublisher] = []
    private var profiles: [PublishingVideoProfile] = []
    private var urls: [URL] = []
    private var failPublisherStarts = false
    private var now = 1_000.0
    private var thermal = QualityLadder.Thermal.nominal
    private let access = TeamAccess(endpoint: "http://localhost:18787", token: "test-token", teamId: "t1", deviceId: "camera-1")

    override func setUp() async throws {
        server = CameraTestServer(); publishers = []; profiles = []; urls = []
        failPublisherStarts = false; now = 1_000; thermal = .nominal
    }

    private func makeModel(storage: CameraClaimMemoryStorage = CameraClaimMemoryStorage()) -> CameraStreamModel {
        let server = self.server!
        return CameraStreamModel(storage: storage,
            clientFactory: { MatchHTTPClient(endpoint: $0, transport: { try await server.respond($0) }) },
            publisherFactory: { [unowned self] url, profile in
                let publisher = LadderTestPublisher(failsToStart: failPublisherStarts)
                publishers.append(publisher); profiles.append(profile); urls.append(url)
                return publisher
            },
            thermalReader: { [unowned self] in thermal },
            clock: { [unowned self] in now },
            healthCheckInterval: .milliseconds(2))
    }

    /// The camera claimed, filming, and the team stream live: the phone publishes.
    private func goLive(_ model: CameraStreamModel, _ context: CurrentCapture = captureContext()) async {
        await server.setStreamRunning(true)
        model.captureChanged(context)
        await model.claim(access: access, deviceName: "Camera iPhone")
        await eventually { model.status == .live }
    }

    /// Advances the synthetic SRT feed by half a second and lets the ladder observe it.
    private func tick(_ model: CameraStreamModel, bufferMs: Int = 100, retransmits: Int64 = 0, drops: Int64 = 0) async {
        guard let publisher = publishers.last else { return }
        publisher.advance(bufferMs: bufferMs, retransmits: retransmits, drops: drops)
        // The session's health loop reads, stores, sleeps and reads again. Once two reads have
        // started since the advance, the first of them has stored the new counters.
        let reads = publisher.statisticsReads
        await eventually { model.status != .live || publisher.statisticsReads >= reads + 2 }
        model.pollLocalHealth()
        await settle()
    }

    private func settle() async {
        for _ in 0..<20 { await Task.yield() }
        try? await Task.sleep(for: .milliseconds(5))
    }

    func testPublishesOnlyWhileTheStreamRuns() async throws {
        let model = makeModel()
        XCTAssertEqual(model.status, .off)
        await model.claim(access: access, deviceName: "Camera iPhone")
        let claims = await server.claims
        XCTAssertEqual(claims, ["Camera iPhone"])
        XCTAssertEqual(model.state?.role, .camera)
        XCTAssertEqual(model.status, .off, "no camera session yet")

        // The stream runs, but the camera session hasn't started: nothing to publish.
        await server.setStreamRunning(true)
        await model.poll()
        await settle()
        XCTAssertTrue(publishers.isEmpty)

        let context = captureContext()
        model.captureChanged(context)
        await eventually { model.status == .live }
        XCTAssertEqual(publishers.count, 1)
        XCTAssertEqual(profiles, [.hd720])
        XCTAssertEqual(model.quality, .p720)
        XCTAssertEqual(urls, [CameraTestServer.publishURL])

        // The stream ends: detached within that poll.
        await server.setStreamRunning(false)
        await model.poll()
        XCTAssertEqual(model.status, .recordingOnly)
        XCTAssertNil(model.quality)
        XCTAssertFalse(context.tap.offer(try XCTUnwrap(publishers.last).sample()))
        await eventually { self.publishers.last?.stops == 1 }

        // And starts again: a new SRT connection on the same tap.
        await server.setStreamRunning(true)
        await model.poll()
        await eventually { model.status == .live }
        XCTAssertEqual(publishers.count, 2)
    }

    func testAnotherPhoneTakingOverStopsPublishingWithinAPoll() async throws {
        let model = makeModel()
        await goLive(model)
        await server.takeOver(by: "Bench iPhone")
        await model.poll()
        XCTAssertEqual(model.status, .moved("Bench iPhone"))
        XCTAssertNil(model.quality)
        await eventually { self.publishers.last?.stops == 1 }
        await model.poll()
        await settle()
        XCTAssertEqual(publishers.count, 1, "the moved phone never publishes again on its own")
        XCTAssertEqual(model.status, .moved("Bench iPhone"))

        // Take over: this phone claims again and publishes.
        await model.claim(access: access, deviceName: "Camera iPhone")
        await eventually { model.status == .live }
        XCTAssertEqual(publishers.count, 2)
    }

    func testMaxVideoHeightCapsLadderTo720pEvenWithCleanHeadroom() async throws {
        await server.setMaxVideoHeight(720)
        let model = makeModel()
        await goLive(model, captureContext())
        XCTAssertEqual(model.quality, .p720)

        // Feed >65s of clean headroom (normally enough for 720p -> 1080p promotion).
        for _ in 0..<140 {
            now += 0.5
            await tick(model, bufferMs: 40, retransmits: 0, drops: 0)
        }
        XCTAssertEqual(model.quality, .p720, "maxVideoHeight=720 must cap QualityLadder at 720p")
        XCTAssertTrue(publishers.last?.appliedProfiles.isEmpty == true)
    }

    /// A role this build doesn't know is not the camera: it never publishes, and isn't "moved".
    func testAnUnknownRoleNeverPublishes() async throws {
        let model = makeModel()
        await server.setStreamRunning(true)
        await server.setRoleOverride("observer")
        model.captureChanged(captureContext())
        await model.claim(access: access, deviceName: "Camera iPhone")
        await model.poll()
        await settle()
        XCTAssertEqual(model.state?.role, .unknown)
        XCTAssertEqual(model.status, .recordingOnly)
        XCTAssertTrue(publishers.isEmpty)
    }

    func testStatsRideTheHeartbeatAtMostEveryFiveSeconds() async throws {
        let model = makeModel()
        model.captureChanged(captureContext())
        await model.claim(access: access, deviceName: "Camera iPhone")
        await model.poll()
        var beats = await server.heartbeats
        XCTAssertEqual(beats.count, 1)
        XCTAssertNil(beats[0]["stats"], "no stats while not publishing")
        XCTAssertEqual(beats[0]["deviceId"] as? String, "camera-1")
        XCTAssertEqual(beats[0]["epoch"] as? Int, 1)

        await server.setStreamRunning(true)
        await model.poll()
        await eventually { model.status == .live }
        thermal = .fair
        await tick(model, bufferMs: 140, retransmits: 3)
        await tick(model, bufferMs: 140, retransmits: 3)
        await model.poll()
        beats = await server.heartbeats
        let stats = try XCTUnwrap(beats.last?["stats"] as? [String: Any])
        XCTAssertEqual(stats["rung"] as? String, "720p")
        XCTAssertEqual(stats["thermal"] as? String, "fair")
        XCTAssertEqual(stats["senderBufferMs"] as? Int, 140)
        XCTAssertEqual(stats["retransmittedPackets"] as? Int, 6)
        XCTAssertEqual(stats["droppedPackets"] as? Int, 0)
        let attempt = try XCTUnwrap(stats["publishingAttemptId"] as? String)
        XCTAssertNotNil(UUID(uuidString: attempt))

        await model.poll()
        beats = await server.heartbeats
        XCTAssertNil(beats.last?["stats"], "no second report within 5 s")
        now += 5
        await model.poll()
        beats = await server.heartbeats
        let again = try XCTUnwrap(beats.last?["stats"] as? [String: Any])
        XCTAssertEqual(again["publishingAttemptId"] as? String, attempt, "one attempt per SRT connection")
    }

    /// Stats only count as sent once a heartbeat is answered: the server calls stats older than
    /// 10 s stale, so a lost report must not push the next one 5 s further out.
    func testAFailedHeartbeatsStatsGoOutWithTheNextOne() async throws {
        let model = makeModel()
        await goLive(model)
        await tick(model)
        await tick(model)
        await server.failHeartbeats(1)
        await model.poll()
        var beats = await server.heartbeats
        XCTAssertNotNil(beats.last?["stats"], "the failed heartbeat carried stats")
        XCTAssertEqual(model.status, .live)
        await model.poll()
        beats = await server.heartbeats
        XCTAssertEqual(beats.count, 2)
        XCTAssertNotNil(beats.last?["stats"], "the next heartbeat carries them again")
        await model.poll()
        beats = await server.heartbeats
        XCTAssertNil(beats.last?["stats"], "then at most every 5 s again")
    }

    func testOnAirChangesAreReported() async throws {
        let model = makeModel()
        var changes: [String] = []
        model.onAirChanged = { changes.append("\($0 ?? "nil")>\($1 ?? "nil")") }
        await model.claim(access: access, deviceName: "Camera iPhone")
        XCTAssertEqual(changes, [])
        XCTAssertEqual(model.currentTitle, "Wildcats warmup")

        await server.setOnAir("A", title: "Eagles vs Hawks")
        await model.poll()
        XCTAssertEqual(changes, ["nil>A"])
        XCTAssertEqual(model.currentTitle, "Eagles vs Hawks")
        await model.poll()
        XCTAssertEqual(changes, ["nil>A"])

        await server.setOnAir(nil)
        await model.poll()
        XCTAssertEqual(changes, ["nil>A", "A>nil"])
        XCTAssertEqual(model.closingTitle(for: "A"), "Eagles vs Hawks")
        XCTAssertEqual(model.currentTitle, "Wildcats warmup", "the next file has no match yet")

        await server.setOnAir("B", title: "Eagles vs Owls")
        await model.poll()
        await server.setOnAir("C", title: "Eagles vs Crows")
        await model.poll()
        XCTAssertEqual(changes, ["nil>A", "A>nil", "nil>B", "B>C"])
        XCTAssertEqual(model.closingTitle(for: "B"), "Eagles vs Owls")
    }

    /// Review focus 5: the match ends while the camera phone is offline for a minute.
    func testLateOnAirChangeStillRollsOverWithTheOldMatchName() async throws {
        let model = makeModel()
        await server.setOnAir("A", title: "Eagles vs Hawks")
        await goLive(model)
        var rollovers: [String] = []
        model.onAirChanged = { from, _ in
            if let from { rollovers.append(model.closingTitle(for: from)) }
        }
        await server.setOffline(true)
        await server.setOnAir(nil)
        for _ in 0..<30 {
            now += 2
            await model.poll()
        }
        XCTAssertEqual(rollovers, [])
        XCTAssertEqual(model.status, .live, "the SRT stream doesn't need the heartbeat")

        await server.setOffline(false)
        await model.poll()
        XCTAssertEqual(rollovers, ["Eagles vs Hawks"])
        await model.poll()
        XCTAssertEqual(rollovers, ["Eagles vs Hawks"])
    }

    func testAClaimIsResumedAfterARelaunchWithoutTakingOver() async throws {
        let storage = CameraClaimMemoryStorage()
        let first = makeModel(storage: storage)
        await first.claim(access: access, deviceName: "Camera iPhone")
        XCTAssertEqual(storage.value, SavedCameraClaim(endpoint: access.endpoint, sessionToken: access.token,
                                                       teamId: "t1", deviceId: "camera-1", epoch: 1))

        // Relaunched while another phone took over: it shows that, it doesn't take the camera back.
        await server.takeOver(by: "Bench iPhone")
        let relaunched = makeModel(storage: storage)
        let resumed = await relaunched.resume(access: access)
        XCTAssertTrue(resumed)
        XCTAssertEqual(relaunched.status, .moved("Bench iPhone"))
        let claims = await server.claims
        XCTAssertEqual(claims, ["Camera iPhone"])

        // Another team's access has nothing to resume.
        let other = makeModel(storage: storage)
        let otherTeam = TeamAccess(endpoint: access.endpoint, token: access.token, teamId: "t2", deviceId: "camera-1")
        let resumedOther = await other.resume(access: otherTeam)
        XCTAssertFalse(resumedOther)
        XCTAssertNil(other.state)

        relaunched.release()
        XCTAssertNil(storage.value)
        XCTAssertEqual(relaunched.status, .off)
    }

    func testReleaseStopsPublishingAndHeartbeats() async throws {
        let model = makeModel()
        await goLive(model)
        model.release()
        XCTAssertNil(model.state)
        XCTAssertEqual(model.status, .recordingOnly)
        await eventually { self.publishers.last?.stops == 1 }
        let before = await server.requestCount
        await model.poll()
        let after = await server.requestCount
        XCTAssertEqual(after, before)
    }

    func testAClaimMadeOfflineIsRetriedByThePoll() async throws {
        let model = makeModel()
        await server.setOffline(true)
        await model.claim(access: access, deviceName: "Camera iPhone")
        XCTAssertNil(model.state)
        XCTAssertEqual(model.message, "Can't reach Scorebug. Still recording.")
        await server.setOffline(false)
        await model.poll()
        XCTAssertEqual(model.state?.role, .camera)
        XCTAssertNil(model.message)
        let claims = await server.claims
        XCTAssertEqual(claims, ["Camera iPhone"])
    }

    func testFourKRecordingStillStreamsAtMost1080p() async throws {
        let model = makeModel()
        let uhd = CurrentCapture(id: "recording-4k", startedAt: "2026-11-15T00:00:00Z", tap: PublishingTap(),
                                 profile: ArchiveProfile(CameraFormat(resolution: .uhd2160)))
        await goLive(model, uhd)
        XCTAssertEqual(profiles, [.hd720])
        for _ in 0..<130 { await tick(model, bufferMs: 50) }
        XCTAssertEqual(model.quality, .p1080)
        XCTAssertEqual(publishers.last?.appliedProfiles, [.hd1080])
    }

    func testSustainedSenderPressureStepsTheLiveEncoderDown() async throws {
        let model = makeModel()
        await goLive(model)
        for _ in 0..<4 { await tick(model) }
        for _ in 0..<8 { await tick(model, bufferMs: 1500) }
        XCTAssertEqual(model.quality, .p540)
        XCTAssertEqual(publishers.last?.appliedProfiles, [.sd540])
        XCTAssertEqual(model.status, .live)
    }

    func testLiveEncoderRecoversDespiteIsolatedResendBursts() async throws {
        let model = makeModel()
        let context = CurrentCapture(id: "hd", startedAt: "2026-11-15T00:00:00Z", tap: PublishingTap(),
                                     profile: ArchiveProfile(CameraFormat(resolution: .hd1080)))
        await goLive(model, context)
        for _ in 0..<8 { await tick(model, bufferMs: 1500) }
        XCTAssertEqual(model.quality, .p540)
        for index in 1...200 {
            let spike = index % 32 == 0
            await tick(model, bufferMs: spike ? 950 : 80, retransmits: spike ? 40 : 12)
        }
        XCTAssertEqual(publishers.count, 1)
        XCTAssertEqual(publishers.last?.appliedProfiles, [.sd540, .hd720, .hd1080])
        XCTAssertEqual(model.quality, .p1080)
        XCTAssertEqual(model.status, .live)
    }

    func testSeriousThermalStepsDown() async throws {
        let model = makeModel()
        await goLive(model)
        await tick(model)
        thermal = .serious
        await tick(model)
        XCTAssertEqual(model.quality, .p540)
    }

    func testDisconnectReconnectsWithBackoffOneRungBelowLastStable() async throws {
        let model = makeModel()
        let context = captureContext()
        await goLive(model, context)
        for _ in 0..<14 { await tick(model) }
        publishers.last?.disconnect()
        await eventually { self.publishers.last?.stops == 1 }
        model.pollLocalHealth()
        XCTAssertEqual(model.status, .reconnecting)
        XCTAssertNil(model.quality)
        model.pollLocalHealth()
        await settle()
        XCTAssertEqual(publishers.count, 1, "waits for the 1 s backoff")
        now += 1
        model.pollLocalHealth()
        await eventually { model.status == .live }
        XCTAssertEqual(profiles, [.hd720, .sd540])
        XCTAssertEqual(model.quality, .p540)
        // The second stream is attached to the same recording tap.
        XCTAssertTrue(context.tap.offer(try XCTUnwrap(publishers.last).sample()))
    }

    func testFailedReconnectAttemptsBackOffTwoThenFourSeconds() async throws {
        let model = makeModel()
        await goLive(model)
        failPublisherStarts = true
        publishers.last?.disconnect()
        await eventually { self.publishers.last?.stops == 1 }
        model.pollLocalHealth()
        await settle()
        now += 1; model.pollLocalHealth()
        await eventually { self.publishers.count == 2 }
        await settle()
        XCTAssertEqual(model.status, .reconnecting)
        now += 1.5; model.pollLocalHealth(); await settle()
        XCTAssertEqual(publishers.count, 2, "the second retry waits 2 s")
        now += 0.5; model.pollLocalHealth()
        await eventually { self.publishers.count == 3 }
        await settle()
        XCTAssertEqual(model.status, .reconnecting)
        failPublisherStarts = false
        now += 3; model.pollLocalHealth(); await settle()
        XCTAssertEqual(publishers.count, 3, "the third retry waits 4 s")
        now += 1; model.pollLocalHealth()
        await eventually { model.status == .live }
        XCTAssertEqual(publishers.count, 4)
    }

    func testCameraSessionEndDetachesTheStreamImmediately() async throws {
        let model = makeModel()
        let context = captureContext()
        await goLive(model, context)
        model.captureChanged(nil)
        XCTAssertEqual(model.status, .off)
        XCTAssertFalse(context.tap.offer(try XCTUnwrap(publishers.last).sample()))
        await eventually { self.publishers.last?.stops == 1 }
    }

    // MARK: Preview frames

    private func goCamera(_ model: CameraStreamModel, _ context: CurrentCapture) async {
        model.captureChanged(context)
        await model.claim(access: access, deviceName: "Camera iPhone")
        await eventually { model.state?.role == .camera }
    }

    func testPreviewRequestTurnsFramesOnAndOff() async throws {
        let model = makeModel()
        let context = captureContext()
        await server.setPreview(2)
        await goCamera(model, context)
        XCTAssertEqual(context.frames.fps, 2)
        await server.setPreview(nil)
        await model.poll()
        XCTAssertNil(context.frames.fps)
        await server.setPreview(1)
        await model.poll()
        XCTAssertEqual(context.frames.fps, 1)
    }

    func testAPreviewAnswerBeforeTheCaptureStartsAppliesToIt() async throws {
        let model = makeModel()
        await server.setPreview(2)
        await model.claim(access: access, deviceName: "Camera iPhone")
        let context = captureContext()
        model.captureChanged(context)
        XCTAssertEqual(context.frames.fps, 2)
    }

    func testMovedTurnsFramesOff() async throws {
        let model = makeModel()
        let context = captureContext()
        await server.setPreview(2)
        await goCamera(model, context)
        await server.takeOver(by: "Bench iPhone")
        await model.poll()
        XCTAssertEqual(model.status, .moved("Bench iPhone"))
        XCTAssertNil(context.frames.fps)
    }

    func testReleaseTurnsFramesOff() async throws {
        let model = makeModel()
        let context = captureContext()
        await server.setPreview(2)
        await goCamera(model, context)
        model.release()
        XCTAssertNil(context.frames.fps)
    }

    func testFramesUploadAsTheCameraWithItsEpoch() async throws {
        let model = makeModel()
        let context = captureContext()
        await server.setPreview(2)
        await goCamera(model, context)
        let jpeg = Data([0xFF, 0xD8, 1])
        try XCTUnwrap(context.frames.onFrame)(jpeg)
        await framesUploaded(1)
        let frames = await server.frames, queries = await server.frameQueries
        XCTAssertEqual(frames, [jpeg])
        XCTAssertEqual(queries, [["deviceId": "camera-1", "epoch": "1"]])
    }

    func testOnlyTheNewestFrameWaitingIsUploaded() async throws {
        let model = makeModel()
        let context = captureContext()
        await server.setPreview(2)
        await goCamera(model, context)
        await server.holdFrameUploads(true)
        let send = try XCTUnwrap(context.frames.onFrame)
        send(Data([1]))
        await framesUploaded(1)
        send(Data([2])); send(Data([3])); send(Data([4]))
        await settle()
        let held = await server.frames
        XCTAssertEqual(held, [Data([1])], "one upload at a time")
        await server.holdFrameUploads(false)
        await framesUploaded(2)
        await settle()
        let all = await server.frames
        XCTAssertEqual(all, [Data([1]), Data([4])])
    }

    func testAnUploadAnswerChangesTheRateAtOnce() async throws {
        let model = makeModel()
        let context = captureContext()
        await server.setPreview(2)
        await goCamera(model, context)
        await server.setPreview(nil)
        try XCTUnwrap(context.frames.onFrame)(Data([1]))
        await eventually { context.frames.fps == nil }
    }

    func testNotCameraAnswerTurnsFramesOff() async throws {
        let model = makeModel()
        let context = captureContext()
        await server.setPreview(2)
        await goCamera(model, context)
        await server.takeOver(by: "Bench iPhone")
        try XCTUnwrap(context.frames.onFrame)(Data([1]))
        await eventually { context.frames.fps == nil }
        XCTAssertNil(model.message, "frame errors are never shown")
    }

    func testAFrameWaitingIsDroppedWhenTheServerStopsAsking() async throws {
        let model = makeModel()
        let context = captureContext()
        await server.setPreview(2)
        await goCamera(model, context)
        await server.holdFrameUploads(true)
        let send = try XCTUnwrap(context.frames.onFrame)
        send(Data([1]))
        await framesUploaded(1)
        send(Data([2]))
        await settle()
        await server.setPreview(nil)
        await server.holdFrameUploads(false)
        await eventually { context.frames.fps == nil }
        await settle()
        let count = await server.frames.count
        XCTAssertEqual(count, 1, "nobody is looking: the waiting frame is not sent")
    }

    func testAFrameWaitingIsDroppedWhenTheUploadAnswers409() async throws {
        let model = makeModel()
        let context = captureContext()
        await server.setPreview(2)
        await goCamera(model, context)
        await server.holdFrameUploads(true)
        let send = try XCTUnwrap(context.frames.onFrame)
        send(Data([1]))
        await framesUploaded(1)
        send(Data([2]))
        await settle()
        await server.takeOver(by: "Bench iPhone")
        await server.holdFrameUploads(false)
        await eventually { context.frames.fps == nil }
        await settle()
        let count = await server.frames.count
        XCTAssertEqual(count, 1)
    }

    func testFramesAreDroppedWhenNoOneIsLooking() async throws {
        let model = makeModel()
        let context = captureContext()
        await goCamera(model, context)
        try XCTUnwrap(context.frames.onFrame)(Data([1]))
        await settle()
        let count = await server.frames.count
        XCTAssertEqual(count, 0)
    }

    private func framesUploaded(_ count: Int) async {
        let deadline = ContinuousClock.now + .seconds(5)
        while await server.frames.count < count, ContinuousClock.now < deadline { try? await Task.sleep(for: .milliseconds(2)) }
        let uploaded = await server.frames.count
        XCTAssertGreaterThanOrEqual(uploaded, count)
    }

    private func eventually(_ condition: @escaping () -> Bool, file: StaticString = #filePath, line: UInt = #line) async {
        let deadline = ContinuousClock.now + .seconds(5)
        while !condition(), ContinuousClock.now < deadline {
            try? await Task.sleep(for: .milliseconds(2))
        }
        XCTAssertTrue(condition(), "Condition did not become true", file: file, line: line)
    }
}

func captureContext() -> CurrentCapture { CurrentCapture(id: "recording-1", startedAt: "2026-09-14T00:00:00Z", tap: PublishingTap()) }

final class CameraClaimMemoryStorage: CameraClaimStorage {
    var value: SavedCameraClaim?
    init(_ value: SavedCameraClaim? = nil) { self.value = value }
    func load() throws -> SavedCameraClaim? { value }
    func save(_ value: SavedCameraClaim?) throws { self.value = value }
}

/// Fake SRT publisher with a controllable cumulative-counter feed.
final class LadderTestPublisher: MediaPublisher, @unchecked Sendable {
    private let lock = NSLock()
    private let failsToStart: Bool
    private var active = false
    private var stopCount = 0, reads = 0
    private var applied: [PublishingVideoProfile] = []
    private var stats = PublishingTransportStatistics(sampledAt: 0, sentPackets: 0, retransmittedPackets: 0,
        droppedPackets: 0, senderBufferMilliseconds: 100, rttMilliseconds: 30, sendRateMbps: 3)
    init(failsToStart: Bool = false) { self.failsToStart = failsToStart }
    var stops: Int { lock.withLock { stopCount } }
    var statisticsReads: Int { lock.withLock { reads } }
    var appliedProfiles: [PublishingVideoProfile] { lock.withLock { applied } }
    var isPublishing: Bool { get async { lock.withLock { active } } }
    func start() async throws {
        if failsToStart { throw URLError(.cannotConnectToHost) }
        lock.withLock { active = true }
    }
    func append(_ sample: CapturedMediaSample) async throws {}
    func stop() async { lock.withLock { stopCount += 1; active = false } }
    func disconnect() { lock.withLock { active = false } }
    func transportStatistics() async -> PublishingTransportStatistics? { lock.withLock { reads += 1; return stats } }
    func setVideoProfile(_ profile: PublishingVideoProfile) async throws { lock.withLock { applied.append(profile) } }
    func advance(bufferMs: Int, retransmits: Int64, drops: Int64) {
        lock.withLock {
            stats = .init(sampledAt: stats.sampledAt + 0.5, sentPackets: stats.sentPackets + 150,
                retransmittedPackets: stats.retransmittedPackets + retransmits, droppedPackets: stats.droppedPackets + drops,
                senderBufferMilliseconds: bufferMs, rttMilliseconds: 30, sendRateMbps: 3)
        }
    }
    func sample() throws -> CapturedMediaSample { try testVideoSample(at: CMTime(value: 1, timescale: 30)) }
}

/// A 16x16 video frame at `time`.
func testVideoSample(at time: CMTime) throws -> CapturedMediaSample {
    var pixel: CVPixelBuffer?
    XCTAssertEqual(CVPixelBufferCreate(kCFAllocatorDefault, 16, 16, kCVPixelFormatType_32BGRA, nil, &pixel), kCVReturnSuccess)
    let buffer = try XCTUnwrap(pixel)
    var format: CMVideoFormatDescription?
    XCTAssertEqual(CMVideoFormatDescriptionCreateForImageBuffer(allocator: kCFAllocatorDefault,
        imageBuffer: buffer, formatDescriptionOut: &format), noErr)
    var timing = CMSampleTimingInfo(duration: CMTime(value: 1, timescale: 30),
        presentationTimeStamp: time, decodeTimeStamp: .invalid)
    var sample: CMSampleBuffer?
    XCTAssertEqual(CMSampleBufferCreateReadyWithImageBuffer(allocator: kCFAllocatorDefault,
        imageBuffer: buffer, formatDescription: try XCTUnwrap(format), sampleTiming: &timing,
        sampleBufferOut: &sample), noErr)
    return try CapturedMediaSample(sampleBuffer: XCTUnwrap(sample), kind: .video)
}

/// The team's camera routes: `POST /v1/teams/:t/camera` and `…/camera/heartbeat`. The latest
/// claim is the camera; a heartbeat with an older epoch hears `moved`.
actor CameraTestServer {
    static let publishURL = URL(string: "srt://localhost:19000?passphrase=test&streamid=camera-publish")!
    var requestCount = 0
    /// The device name of each claim, in order.
    var claims: [String] = []
    /// Each heartbeat body, as sent.
    var heartbeats: [[String: Any]] = []
    private var camera: (deviceId: String, deviceName: String, epoch: Int)?
    private var streamRunning = false
    private var onAir: CameraState.OnAir?
    private var offline = false
    private var roleOverride: String?
    private var maxVideoHeight: Int?
    private var failingHeartbeats = 0
    private var previewFPS: Int?
    private var holdingFrames = false
    /// Each uploaded frame, in order.
    var frames: [Data] = []
    /// The deviceId and epoch of each frame upload.
    var frameQueries: [[String: String]] = []

    /// What claims and heartbeats (and frame answers) ask for: nil when no one is looking.
    func setPreview(_ fps: Int?) { previewFPS = fps }
    /// Frame uploads wait (as if the network were slow) until released.
    func holdFrameUploads(_ value: Bool) { holdingFrames = value }

    func setStreamRunning(_ value: Bool) { streamRunning = value }
    func setOffline(_ value: Bool) { offline = value }
    func setRoleOverride(_ role: String?) { roleOverride = role }
    func setMaxVideoHeight(_ height: Int?) { maxVideoHeight = height }
    /// The next `count` heartbeats are received, then answered 503.
    func failHeartbeats(_ count: Int) { failingHeartbeats = count }
    func setOnAir(_ matchId: String?, title: String = "") {
        onAir = matchId.map { CameraState.OnAir(matchId: $0, title: title) }
    }
    /// Another phone claims the camera.
    func takeOver(by name: String) {
        camera = ("other-phone", name, (camera?.epoch ?? 0) + 1)
    }

    func respond(_ request: URLRequest) async throws -> (Data, URLResponse) {
        requestCount += 1
        if offline { throw URLError(.notConnectedToInternet) }
        let path = request.url!.path
        if path == "/v1/teams/t1/camera/frame", request.httpMethod == "PUT" {
            return try await respondToFrame(request)
        }
        let body = try JSONSerialization.jsonObject(with: request.httpBody ?? Data("{}".utf8)) as? [String: Any] ?? [:]
        let phone: (deviceId: String, epoch: Int)
        if path == "/v1/teams/t1/camera" {
            let name = body["deviceName"] as! String
            claims.append(name)
            camera = (body["deviceId"] as! String, name, (camera?.epoch ?? 0) + 1)
            phone = (camera!.deviceId, camera!.epoch)
        } else if path == "/v1/teams/t1/camera/heartbeat" {
            heartbeats.append(body)
            if failingHeartbeats > 0 {
                failingHeartbeats -= 1
                return (Data("{\"error\":\"unavailable\"}".utf8), HTTPURLResponse(url: request.url!, statusCode: 503, httpVersion: nil, headerFields: nil)!)
            }
            phone = (body["deviceId"] as! String, body["epoch"] as! Int)
        } else {
            return (Data("{\"error\":\"not_found\"}".utf8), HTTPURLResponse(url: request.url!, statusCode: 404, httpVersion: nil, headerFields: nil)!)
        }
        let isCamera = camera?.deviceId == phone.deviceId && camera?.epoch == phone.epoch
        let stream = TeamStreamView(id: streamRunning ? "stream-1" : nil, state: streamRunning ? .live : .off,
            startedAt: nil, endsAt: nil, endingSoon: false, onAirMatchId: onAir?.matchId, nextMatchId: nil,
            showCameraBetweenMatches: false,
            camera: camera.map { TeamCamera(deviceId: $0.deviceId, deviceName: $0.deviceName, epoch: $0.epoch, lastSeenAt: nil) },
            health: nil, youtube: nil, posterURL: nil)
        let state = CameraState(role: isCamera ? .camera : .moved, movedTo: isCamera ? nil : camera?.deviceName,
            epoch: camera?.epoch ?? 0, publishURL: isCamera && streamRunning ? Self.publishURL : nil,
            onAir: onAir, next: nil, teamName: "Wildcats", stream: stream,
            preview: isCamera ? previewFPS.map(PreviewRequest.init) : nil, serverTime: Date(),
            maxVideoHeight: maxVideoHeight)
        var data = try JSONEncoder().encode(state)
        if let roleOverride {
            var object = try JSONSerialization.jsonObject(with: data) as! [String: Any]
            object["role"] = roleOverride
            data = try JSONSerialization.data(withJSONObject: object)
        }
        return (data, HTTPURLResponse(url: request.url!, statusCode: 200, httpVersion: nil, headerFields: nil)!)
    }

    private func respondToFrame(_ request: URLRequest) async throws -> (Data, URLResponse) {
        let items = URLComponents(url: request.url!, resolvingAgainstBaseURL: false)?.queryItems ?? []
        let query = Dictionary(uniqueKeysWithValues: items.map { ($0.name, $0.value ?? "") })
        frameQueries.append(query)
        frames.append(request.httpBody ?? Data())
        while holdingFrames { try await Task.sleep(for: .milliseconds(2)) }
        func answer(_ status: Int, _ json: String) -> (Data, URLResponse) {
            (Data(json.utf8), HTTPURLResponse(url: request.url!, statusCode: status, httpVersion: nil, headerFields: nil)!)
        }
        guard camera?.deviceId == query["deviceId"], camera?.epoch == Int(query["epoch"] ?? "") else {
            return answer(409, "{\"error\":\"not_camera\"}")
        }
        return answer(200, previewFPS.map { "{\"preview\":{\"fps\":\($0)}}" } ?? "{\"preview\":null}")
    }
}
