import Foundation
import ScorebugCore
import XCTest

@MainActor final class WatchBridgeTests: XCTestCase {
    private var server: FakeScorebugServer!
    private var outboxDirectory: URL!
    private var outbox: MatchOutbox!
    private let owner = TeamAccess(endpoint: "https://scorebug.live", token: "session", teamId: "t1", deviceId: "d1")
    private var sent: [WatchRemote.Envelope] = []
    private var cameraRequests = 0
    private var cameraStops = 0

    override func setUp() async throws {
        server = FakeScorebugServer()
        outboxDirectory = FileManager.default.temporaryDirectory.appendingPathComponent("watch-bridge-\(UUID().uuidString)", isDirectory: true)
        outbox = MatchOutbox(directory: outboxDirectory)
        sent = []
        cameraRequests = 0
        cameraStops = 0
        await server.signedIn("jd@example.com", token: "session", team: "t1", role: .owner)
    }

    override func tearDown() async throws {
        try? FileManager.default.removeItem(at: outboxDirectory)
    }

    private func makeDay(_ source: MatchDayModel.Source? = nil) -> MatchDayModel {
        let server = server!
        return MatchDayModel(
            source: source ?? .team(owner, teamName: "Wildcats", role: .owner),
            clientFactory: { MatchHTTPClient(endpoint: $0, transport: { try await server.respond($0) }) },
            outbox: outbox)
    }

    private func makeBridge(deliver: Bool = true) -> WatchBridge {
        WatchBridge(
            sendEnvelope: { [unowned self] env in
                if deliver { sent.append(env) }
                return deliver
            },
            onCameraRequested: { [unowned self] in cameraRequests += 1 },
            onStopCamera: { [unowned self] in cameraStops += 1 })
    }

    private func waitFor(_ what: String, _ done: () -> Bool) async throws {
        for _ in 0..<400 where !done() { try await Task.sleep(for: .milliseconds(10)) }
        XCTAssertTrue(done(), what)
    }

    func testBetweenMatchesPushesScheduleAndStreamWithoutActiveState() async throws {
        var m1 = makeSnapshot(id: "m1", status: .upcoming, teams: ("Wildcats", "Mustangs"),
                              scheduledAt: Date(timeIntervalSince1970: 1_765_040_100), order: 1)
        m1.court = "Ct 3"
        var m2 = makeSnapshot(id: "m2", status: .upcoming, teams: ("Wildcats", "Broncos"),
                              scheduledAt: Date(timeIntervalSince1970: 1_765_044_300), order: 2)
        m2.court = "Ct 1"
        await server.addMatch(m1, team: "t1")
        await server.addMatch(m2, team: "t1")
        await server.addMatch(makeSnapshot(id: "m0", status: .ended, teams: ("Wildcats", "Hawks"), order: 0), team: "t1")
        await server.setStream("t1") { stream in
            stream.state = .live
            stream.camera = TeamCamera(deviceId: "cam", deviceName: "Bench iPhone", epoch: 1, lastSeenAt: nil)
            stream.health = StreamHealth(status: .good, rung: .p1080, backlogMs: 120, updatedAt: nil)
        }

        let day = makeDay()
        let bridge = makeBridge()
        bridge.follow(day)
        await day.refresh()

        let latest = try XCTUnwrap(sent.last)
        XCTAssertTrue(latest.hasDay)
        XCTAssertNil(latest.state, "no active board between matches")
        XCTAssertEqual(latest.matches.map(\.id), ["m1", "m2"], "ended matches are omitted from picker")
        XCTAssertTrue(latest.matches[0].isNext)
        XCTAssertFalse(latest.matches[1].isNext)
        XCTAssertEqual(latest.matches[0].court, "Ct 3")
        XCTAssertEqual(latest.stream?.state, .live)
        XCTAssertEqual(latest.stream?.health, .good)
        XCTAssertEqual(latest.stream?.rung, .p1080)
        XCTAssertEqual(latest.stream?.backlogMs, 120)
        XCTAssertEqual(latest.stream?.cameraName, "Bench iPhone")
        XCTAssertTrue(latest.stream?.canWatchCamera == true)

        // Refreshing unchanged data deduplicates pushes.
        let countBefore = sent.count
        await day.refresh()
        XCTAssertEqual(sent.count, countBefore)
    }

    func testStartMatchIntentStartsUpcomingMatchAndPushesActiveState() async throws {
        await server.addMatch(makeSnapshot(id: "m1", status: .upcoming, teams: ("Wildcats", "Mustangs"), order: 1), team: "t1")
        await server.addMatch(makeSnapshot(id: "m2", status: .upcoming, teams: ("Wildcats", "Broncos"), order: 2), team: "t1")

        let day = makeDay()
        let bridge = makeBridge()
        bridge.follow(day)
        await day.refresh()

        _ = bridge.handle(.startMatch("m2"))
        try await waitFor("m2 becomes active on Watch") {
            self.sent.last?.state?.matchId == "m2" && self.sent.last?.state?.canScore == true
        }
        XCTAssertEqual(day.selected?.id, "m2")
        XCTAssertEqual(day.board?.snapshot?.status, .active)
        XCTAssertEqual(sent.last?.state?.left.shortName, "WILDCATS")
    }

    func testStartMatchIntentOnActiveMatchSwitchesSelection() async throws {
        await server.addMatch(makeSnapshot(id: "m1", status: .active, scorer: "d1", teams: ("Wildcats", "Mustangs"), order: 1), team: "t1")
        await server.addMatch(makeSnapshot(id: "m2", status: .active, scorer: "d1", teams: ("Wildcats", "Broncos"), order: 2), team: "t1")
        await server.setStream("t1") { stream in
            stream.state = .live
            stream.onAir = "m1"
        }

        let day = makeDay()
        let bridge = makeBridge()
        bridge.follow(day)
        await day.refresh()
        XCTAssertEqual(sent.last?.state?.matchId, "m1")

        _ = bridge.handle(.startMatch("m2"))
        try await waitFor("m2 selected on Watch") { self.sent.last?.state?.matchId == "m2" }
        XCTAssertEqual(day.selected?.id, "m2")
    }

    func testTakeOverAndUndoFromPromptIntents() async throws {
        await server.addMatch(makeSnapshot(id: "m1", home: 24, away: 20, status: .active, scorer: "other-phone"), team: "t1")
        let day = makeDay()
        let bridge = makeBridge()
        bridge.follow(day)
        await day.refresh()
        XCTAssertEqual(sent.last?.state?.canScore, false)

        _ = bridge.handle(.takeOver)
        try await waitFor("Watch took over scoring") { self.sent.last?.state?.canScore == true }

        _ = bridge.handle(.point(.team1))
        try await waitFor("Set point prompt appears") { self.sent.last?.state?.prompt != nil }
        XCTAssertEqual(sent.last?.state?.prompt?.winner, .team1)
        XCTAssertEqual(sent.last?.state?.prompt?.winnerPoints, 25)
        XCTAssertEqual(sent.last?.state?.prompt?.loserPoints, 20)

        let reply = bridge.handle(.undo)
        XCTAssertNil(reply.state?.prompt, "Undo from set point clears prompt immediately")
        try await waitFor("Score undone back to 24") { self.sent.last?.state?.left.points == 24 }
    }

    func testHeldPointRoundTripsAndOnlyAppliesToTheOriginalScore() async throws {
        await server.addMatch(makeSnapshot(id: "m1", status: .active, scorer: "d1"), team: "t1")
        let day = makeDay()
        let bridge = makeBridge()
        bridge.follow(day)
        await day.refresh()
        let original = try XCTUnwrap(bridge.envelope().state)
        let point = WatchRemote.HeldPoint(team: .team2, score: original)
        let message = try WatchRemote.message(WatchRemote.Intent.heldPoint(point))
        let intent = try XCTUnwrap(WatchRemote.decode(WatchRemote.Intent.self, from: message))
        let reply = try WatchRemote.message(bridge.handle(intent))
        let ack = try XCTUnwrap(WatchRemote.decode(WatchRemote.Envelope.self, from: reply))
        XCTAssertEqual(ack.heldPointAccepted, true)
        XCTAssertEqual(ack.state?.team(for: .team2).points, 1)
        XCTAssertNil(bridge.envelope().heldPointAccepted, "Pushes cannot acknowledge taps")
        let stale = bridge.handle(intent)
        XCTAssertEqual(stale.heldPointAccepted, false)
        XCTAssertEqual(stale.state?.team(for: .team2).points, 1)
        await day.board?.saved()
    }

    func testOfflineQueuedCountFlowsToWatchEnvelope() async throws {
        await server.addMatch(makeSnapshot(id: "m1", status: .active, scorer: "d1", teams: ("Wildcats", "Mustangs")), team: "t1")
        let day = makeDay()
        let bridge = makeBridge()
        bridge.follow(day)
        await day.refresh()
        XCTAssertEqual(sent.last?.state?.connection, .online)

        await server.set(commandsUnreachable: "m1")
        _ = bridge.handle(.point(.team1))
        _ = bridge.handle(.point(.team2))
        try await waitFor("Watch sees offline queued count") {
            self.sent.last?.state?.connection != .online && (self.sent.last?.state?.queuedCount ?? 0) >= 2
        }
        XCTAssertEqual(sent.last?.state?.left.points, 1)
        XCTAssertEqual(sent.last?.state?.right.points, 1)
    }

    func testUnfollowChecksIdentityAndCameraIntentRelays() async throws {
        let dayA = makeDay()
        let dayB = makeDay()
        let bridge = makeBridge()
        bridge.follow(dayA)
        bridge.follow(dayB)

        bridge.unfollow(dayA)
        XCTAssertTrue(bridge.day === dayB, "stale unfollow must not detach the newer day")

        _ = bridge.handle(.watchCamera)
        XCTAssertEqual(cameraRequests, 1)

        bridge.unfollow(dayB)
        XCTAssertNil(bridge.day)
        XCTAssertEqual(sent.last?.hasDay, false)
        XCTAssertGreaterThan(cameraStops, 0)
    }

    func testGuestDayDisablesCameraAndOmitsMatchPicker() async throws {
        await server.addMatch(makeSnapshot(id: "m1", status: .active, scorer: "guest-d1"))
        let credential = await server.issueCredential(gameId: "m1", deviceId: "guest-d1", role: .score)
        let session = MatchSession(endpoint: "https://scorebug.live", credential: credential, layout: CourtLayout(), startedAt: Date())
        let day = makeDay(.guest(session))
        let bridge = makeBridge()
        bridge.follow(day)
        await day.refresh()

        let latest = try XCTUnwrap(sent.last)
        XCTAssertTrue(latest.hasDay)
        XCTAssertEqual(latest.state?.matchId, "m1")
        XCTAssertTrue(latest.matches.isEmpty)
        XCTAssertEqual(latest.stream?.canWatchCamera, false)
    }
}
