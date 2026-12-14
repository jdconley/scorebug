import Foundation
import Combine
import ScorebugCore
import XCTest

@MainActor final class MatchDayModelTests: XCTestCase {
    private var server: FakeScorebugServer!
    private var outboxDirectory: URL!
    /// This test's process: a relaunch makes a new outbox over the same directory.
    private var outbox: MatchOutbox!
    private let owner = TeamAccess(endpoint: "https://scorebug.live", token: "session", teamId: "t1", deviceId: "d1")
    private let member = TeamAccess(endpoint: "https://scorebug.live", token: "mom-session", teamId: "t1", deviceId: "d2")
    private let team = Team(id: "t1", name: "Cascade 14 Black", shortName: "CASCADE", color: "#2563EB", slug: "cascade-k3f9x")

    override func tearDown() async throws { try? FileManager.default.removeItem(at: outboxDirectory) }

    override func setUp() async throws {
        server = FakeScorebugServer()
        outboxDirectory = FileManager.default.temporaryDirectory.appendingPathComponent("outbox-\(UUID().uuidString)", isDirectory: true)
        outbox = MatchOutbox(directory: outboxDirectory)
        await server.signedIn("jd@example.com", token: "session", team: "t1", role: .owner)
        await server.signedIn("mom@example.com", token: "mom-session", team: "t1", role: .member)
    }

    private func factory(holding held: HeldReply? = nil) -> AppModel.ClientFactory {
        let server = server!
        return { MatchHTTPClient(endpoint: $0, transport: { request in
            let reply = try await server.respond(request)
            if let held, request.url?.path.hasSuffix("/schedule") == true { await held.hold() }
            return reply
        }) }
    }

    private func makeDay(_ source: MatchDayModel.Source? = nil, ids: [String] = ["n1", "n2", "n3"],
                         holding held: HeldReply? = nil, boards: Bool = true, outbox: MatchOutbox? = nil) -> MatchDayModel {
        var ids = ids
        return MatchDayModel(source: source ?? .team(owner, teamName: "Cascade 14 Black", role: .owner),
                             clientFactory: factory(holding: held), outbox: outbox ?? self.outbox,
                             boards: boards, newID: { ids.removeFirst() })
    }

    /// The same phone after a relaunch: nothing in memory, the same files.
    private func relaunch() -> MatchDayModel { makeDay(outbox: MatchOutbox(directory: outboxDirectory)) }

    /// What is queued in a match's log on disk.
    private func queuedOnDisk(_ id: String) throws -> Int? {
        try JSONFileOperationLogStore(url: outbox.url(for: id)).load()?.pending.count
    }

    private func makeMemberDay() -> MatchDayModel { makeDay(.team(member, teamName: "Cascade 14 Black", role: .member)) }

    /// Waits until the board's changes have reached the log and the server answered or failed.
    private func settle(_ board: ScoreboardModel?) async {
        guard let board else { return }
        await board.saved()
        await board.log.flushed()
        await board.show()
    }

    // MARK: Selection

    func testSelectsOnAirElseNext() async throws {
        await server.addMatch(makeSnapshot(id: "m1", status: .upcoming, teams: ("Eagles", "Hawks"), order: 1), team: "t1")
        await server.addMatch(makeSnapshot(id: "m2", status: .upcoming, teams: ("Eagles", "Owls"),
                                           scheduledAt: Date().addingTimeInterval(3600), order: 2), team: "t1")
        let day = makeDay()
        await day.refresh()
        XCTAssertEqual(day.matches.map(\.id), ["m2", "m1"])
        XCTAssertNil(day.onAir)
        XCTAssertEqual(day.next?.id, "m2", "a timed match comes before an untimed one")
        XCTAssertNil(day.selectedID)
        XCTAssertEqual(day.selected?.id, "m2", "nothing on air: the next match")
        XCTAssertNil(day.board, "an upcoming match has nothing to score yet")

        await server.startMatch("m1")
        await day.refresh()
        XCTAssertEqual(day.onAir?.id, "m1")
        XCTAssertEqual(day.selected?.id, "m1", "the on-air match is preselected")
        let board = try XCTUnwrap(day.board)
        XCTAssertEqual(board.snapshot?.id, "m1")
        XCTAssertTrue(board.scoringElsewhere, "another phone started it; this one takes over only when asked")

        day.select("m2")
        XCTAssertEqual(day.selected?.id, "m2")
        await day.refresh()
        XCTAssertNil(day.board)
        day.select(nil)
        await day.refresh()
        XCTAssertEqual(day.selected?.id, "m1")
        XCTAssertEqual(day.board?.snapshot?.id, "m1")
    }

    // MARK: Polls racing local changes

    func testTheScheduleReadsTheDayWithoutJoining() async throws {
        await server.addMatch(makeSnapshot(id: "m1", status: .upcoming, teams: ("Eagles", "Hawks"), order: 1), team: "t1")
        await server.startMatch("m1")
        let day = makeDay(boards: false)
        await day.refresh()
        await day.refresh()
        XCTAssertEqual(day.onAir?.id, "m1")
        XCTAssertEqual(day.selected?.id, "m1")
        XCTAssertNil(day.board, "the Schedule never keeps a board")
        let joins = await server.requests.filter { $0.path.hasSuffix("/join") }
        XCTAssertTrue(joins.isEmpty, "the Schedule never joins a match to show it")
    }

    func testStartNowFromTheScheduleKeepsWhereAndMakesNoBoard() async throws {
        let day = makeDay(ids: ["n1"], boards: false)
        await day.refresh()
        var draft = NewMatchDraft.next(for: team, last: nil, defaultRules: nil)
        draft.team2.setName("Summit 14 Red")
        let started = await day.newMatchNow(draft, court: " Court 4 ", tournament: "Spring Classic")
        XCTAssertTrue(started, String(describing: day.problem))
        let bodies = await server.creationBodies
        XCTAssertEqual(bodies.count, 1, "asked once, however many calls want the credential")
        let body = try XCTUnwrap(bodies.last)
        XCTAssertEqual(body["start"] as? Bool, true)
        XCTAssertEqual(body["court"] as? String, "Court 4")
        XCTAssertEqual(body["tournament"] as? String, "Spring Classic")
        XCTAssertEqual(day.onAir?.id, "n1")
        XCTAssertNil(day.board, "the scorer scores it, not the Schedule")
    }

    func testAPollFromBeforeTheStartNeverDropsTheNewBoard() async throws {
        await server.addMatch(makeSnapshot(id: "m1", status: .upcoming, teams: ("Eagles", "Hawks")), team: "t1")
        let held = HeldReply()
        let day = makeDay(holding: held)
        await day.refresh()
        var boards: [ScoreboardModel?] = []
        let watching = day.$board.sink { boards.append($0) }
        defer { watching.cancel() }

        // A poll reads the schedule before the start and answers after it.
        await held.arm()
        let poll = Task { await day.refresh() }
        await eventually { await held.holding }
        let start = Task { await day.startMatch() }
        await eventually { await self.server.operations("m1").contains("start_match") }
        try await Task.sleep(for: .milliseconds(50))
        await held.release()
        await start.value
        await poll.value

        let board = try XCTUnwrap(day.board)
        XCTAssertEqual(board.snapshot?.status, .active)
        let installed = try XCTUnwrap(boards.firstIndex { $0 != nil })
        XCTAssertTrue(boards[installed...].allSatisfy { $0 === board }, "the started board is never dropped or replaced")
    }

    func testStartingWhileAPollIsInFlightStillNudgesAndLoadsTheBoard() async throws {
        await server.addMatch(makeSnapshot(id: "m1", status: .upcoming, teams: ("Eagles", "Hawks")), team: "t1")
        let held = HeldReply()
        let day = makeDay(holding: held)
        await day.refresh()
        await server.startMatch("m1") // another phone; this one hasn't seen it yet

        await held.arm()
        let poll = Task { await day.refresh() }
        await eventually { await held.holding }
        var draft = NewMatchDraft.next(for: team, last: nil, defaultRules: nil)
        draft.team2.setName("Owls")
        let start = Task { await day.newMatchNow(draft) }
        await eventually { await self.server.requests.contains { $0.method == "POST" && $0.path == "/v1/teams/t1/matches" } }
        try await Task.sleep(for: .milliseconds(50))
        await held.release()
        let created = await start.value
        await poll.value

        XCTAssertTrue(created)
        XCTAssertEqual(day.problem, "Eagles vs Hawks is still going. End it?", "the nudge reads the schedule after the start")
        XCTAssertEqual(day.board?.snapshot?.id, "n1", "the new board has loaded")
    }

    // MARK: The unsent-commands queue

    func testOneMatchsStuckCommandNeverBlocksAnother() async throws {
        await server.addMatch(makeSnapshot(id: "mA", scorer: "d1", teams: ("Eagles", "Hawks"), order: 1), team: "t1")
        await server.addMatch(makeSnapshot(id: "mB", scorer: "d1", teams: ("Eagles", "Owls"), order: 2), team: "t1")
        await server.setStream("t1") { $0.onAir = "mA" }
        let day = makeDay()
        await day.refresh()

        // A's point never gets through: its command stays queued on disk.
        let boardA = try XCTUnwrap(day.board)
        await settle(boardA)
        XCTAssertEqual(boardA.snapshot?.id, "mA")
        await server.set(commandsUnreachable: "mA")
        boardA.tap(.left)
        await settle(boardA)
        XCTAssertEqual(boardA.connection, .offline)
        XCTAssertEqual(try queuedOnDisk("mA"), 1, "A's command is still queued on disk")

        // B scores normally, as often as it likes.
        day.select("mB")
        await day.refresh()
        let boardB = try XCTUnwrap(day.board)
        XCTAssertEqual(boardB.snapshot?.id, "mB")
        await settle(boardB)
        boardB.tap(.left)
        await settle(boardB)
        boardB.tap(.right)
        await settle(boardB)
        XCTAssertEqual(boardB.queued, 0)
        let snapshotB = await server.snapshot("mB")
        let scoreB = try XCTUnwrap(snapshotB?.score)
        XCTAssertEqual(scoreB.points(.team1) + scoreB.points(.team2), 2)

        // A fresh model (a relaunch) on B still scores, with A's command still stuck.
        let relaunched = relaunch()
        relaunched.select("mB")
        await relaunched.refresh()
        let again = try XCTUnwrap(relaunched.board)
        await settle(again)
        again.tap(.left)
        await settle(again)
        XCTAssertEqual(again.queued, 0)
        let snapshotAfter = await server.snapshot("mB")
        let afterRelaunch = try XCTUnwrap(snapshotAfter?.score)
        XCTAssertEqual(afterRelaunch.points(.team1) + afterRelaunch.points(.team2), 3)
        XCTAssertEqual(try queuedOnDisk("mA"), 1)
        XCTAssertEqual(relaunched.matches.first { $0.id == "mA" }?.score.home, 1, "the schedule shows A's unsent point")

        // Once A gets through, the schedule sends it, though no board shows A.
        await server.set(commandsUnreachable: "mA", false)
        await relaunched.refresh()
        XCTAssertEqual(try queuedOnDisk("mA"), 0)
        let snapshotA = await server.snapshot("mA")
        XCTAssertEqual(snapshotA?.score.home, 1)

        // Once A shows ended with nothing queued, its log goes: the server's score is final.
        await server.end("mA")
        await relaunched.refresh()
        XCTAssertFalse(FileManager.default.fileExists(atPath: outbox.url(for: "mA").path))
        XCTAssertTrue(FileManager.default.fileExists(atPath: outbox.url(for: "mB").path))
    }

    func testAGuestMatchKeepsItsOwnQueue() async throws {
        await server.addMatch(makeSnapshot(id: "mA", scorer: "d1"), team: "t1")
        await server.addMatch(makeSnapshot(id: "mG", scorer: "guest-phone"), team: "t1")
        await server.setStream("t1") { $0.onAir = "mA" }
        // A team match's command is stuck on this phone.
        let teamDay = makeDay()
        await teamDay.refresh()
        let boardA = try XCTUnwrap(teamDay.board)
        await settle(boardA)
        await server.set(commandsUnreachable: "mA")
        boardA.tap(.left)
        await settle(boardA)
        XCTAssertEqual(try queuedOnDisk("mA"), 1)
        let credential = await server.issueCredential(gameId: "mG", deviceId: "guest-phone", role: .score)
        let session = MatchSession(endpoint: "https://scorebug.live", credential: credential, layout: CourtLayout(), startedAt: Date())
        let day = makeDay(.guest(session))
        await day.refresh()
        let board = try XCTUnwrap(day.board)
        await settle(board)
        board.tap(.left)
        await settle(board)
        XCTAssertEqual(board.queued, 0)
        XCTAssertTrue(FileManager.default.fileExists(atPath: outbox.url(for: "mG").path), "the guest match has its own file")

        await server.end("mG")
        await day.refresh()
        XCTAssertFalse(FileManager.default.fileExists(atPath: outbox.url(for: "mG").path))
        XCTAssertEqual(try queuedOnDisk("mA"), 1, "another match's queue is left alone")
    }

    func testOutboxFilesStayInTheirDirectory() {
        let outbox = MatchOutbox(directory: URL(fileURLWithPath: "/tmp/outbox", isDirectory: true))
        XCTAssertEqual(outbox.url(for: "6f1c-ab_2").lastPathComponent, "oplog-6f1c-ab_2.json")
        XCTAssertEqual(outbox.url(for: "../../x").deletingLastPathComponent().path, "/tmp/outbox")
        XCTAssertEqual(outbox.schedules.url(for: "t1").lastPathComponent, "schedule-t1.json")
        XCTAssertEqual(outbox.schedules.url(for: "../x").deletingLastPathComponent().path, "/tmp/outbox")
    }

    func testFilesFromBeforeTheLogAreNeverRead() async throws {
        try FileManager.default.createDirectory(at: outboxDirectory, withIntermediateDirectories: true)
        let old = outboxDirectory.appendingPathComponent("pending-command-mA.json")
        try Data("not a log".utf8).write(to: old)
        await server.addMatch(makeSnapshot(id: "mA", scorer: "d1"), team: "t1")
        await server.setStream("t1") { $0.onAir = "mA" }
        let day = makeDay()
        await day.refresh()
        let board = try XCTUnwrap(day.board)
        board.tap(.left)
        await settle(board)
        XCTAssertEqual(board.queued, 0)
        XCTAssertTrue(FileManager.default.fileExists(atPath: old.path), "left as it was")
    }

    // MARK: Starting

    func testStartingAnUpcomingMatchJoinsAndStartsIt() async throws {
        await server.addMatch(makeSnapshot(id: "m1", status: .upcoming, scorer: "creator", teams: ("Eagles", "Hawks")), team: "t1")
        let day = makeDay()
        await day.refresh()
        await day.startMatch()
        XCTAssertNil(day.problem)
        let board = try XCTUnwrap(day.board)
        XCTAssertEqual(board.snapshot?.status, .active)
        XCTAssertTrue(board.canScore, "starting it takes the seat")
        XCTAssertEqual(day.selected?.id, "m1")
        XCTAssertEqual(day.selected?.status, .active)
        XCTAssertEqual(day.onAir?.id, "m1")
        await eventually { await self.server.operations("m1") == ["start_match"] }
        let requests = await server.requests.map { "\($0.method) \($0.path)" }
        XCTAssertTrue(requests.contains("POST /v1/teams/t1/matches/m1/join"))

        // New match now: created started, it takes the air, and the one still going is a nudge.
        var draft = NewMatchDraft.next(for: team, last: nil, defaultRules: day.defaultRules)
        draft.team2.setName("Owls")
        let started = await day.newMatchNow(draft)
        XCTAssertTrue(started)
        XCTAssertEqual(day.onAir?.id, "n1")
        XCTAssertEqual(day.board?.snapshot?.id, "n1")
        XCTAssertTrue(day.board?.canScore == true)
        XCTAssertEqual(day.problem, "Eagles vs Hawks is still going. End it?")
        let bodies = await server.creationBodies
        XCTAssertEqual(bodies.count, 1)
        XCTAssertEqual(bodies.last?["start"] as? Bool, true)

        await day.endMatch("m1")
        XCTAssertEqual(day.matches.first { $0.id == "m1" }?.status, .ended)
        await eventually { await self.server.snapshot("m1")?.status == .ended }
        XCTAssertNil(day.problem)
        XCTAssertEqual(day.onAir?.id, "n1", "ending the other match leaves this one on air")
    }

    func testStartingWithAnotherMatchGoingKeepsBoth() async throws {
        await server.addMatch(makeSnapshot(id: "m1", teams: ("Eagles", "Hawks")), team: "t1")
        await server.addMatch(makeSnapshot(id: "m2", status: .upcoming, teams: ("Eagles", "Owls"), order: 1), team: "t1")
        let day = makeDay()
        await day.refresh()
        day.select("m2")
        XCTAssertEqual(day.stillGoing?.id, "m1", "the scorer asks about it first")
        await day.startMatch()
        XCTAssertNil(day.problem, "Keep both was the answer, so no nudge after")
        XCTAssertEqual(day.selected?.status, .active, "starting it anyway is allowed")
        XCTAssertEqual(day.onAir?.id, "m2")
        XCTAssertNil(day.stillGoing, "nothing to ask once it has started")
        let other = await server.snapshot("m1")
        XCTAssertEqual(other?.status, .active)
    }

    func testStartingCanEndTheMatchStillGoingFirst() async throws {
        await server.addMatch(makeSnapshot(id: "m1", scorer: "other-phone", teams: ("Eagles", "Hawks")), team: "t1")
        await server.addMatch(makeSnapshot(id: "m2", status: .upcoming, teams: ("Eagles", "Owls"), order: 1), team: "t1")
        await server.setStream("t1") { $0.onAir = "m1" }
        let day = makeDay()
        await day.refresh()
        day.select("m2")
        await day.startMatch(ending: "m1")
        XCTAssertNil(day.problem)
        await eventually { await self.server.snapshot("m1")?.status == .ended }
        XCTAssertEqual(day.selected?.id, "m2")
        XCTAssertEqual(day.selected?.status, .active)
        XCTAssertEqual(day.onAir?.id, "m2")
        XCTAssertTrue(day.board?.canScore == true)
        let operations = await server.operations("m1")
        XCTAssertEqual(operations.suffix(2), ["take_over", "end_match"], "End it ends the other match, taking it over first")
    }

    // MARK: Offline

    func testARelaunchOfflineShowsTheDayAndItsQueue() async throws {
        await server.addMatch(makeSnapshot(id: "m1", scorer: "d1", teams: ("Eagles", "Hawks"), order: 1), team: "t1")
        await server.addMatch(makeSnapshot(id: "m2", status: .upcoming, teams: ("Eagles", "Owls"), order: 2), team: "t1")
        await server.setStream("t1") { $0.state = .live; $0.onAir = "m1" }
        let day = makeDay()
        await day.refresh()
        let board = try XCTUnwrap(day.board)
        await server.set(offline: true)
        board.tap(.left)
        await settle(board)
        XCTAssertEqual(board.snapshot?.score.home, 1)
        XCTAssertEqual(board.queued, 1)

        let cached = try FileManager.default.attributesOfItem(atPath: outbox.schedules.url(for: "t1").path)
        XCTAssertEqual((cached[.posixPermissions] as? NSNumber)?.intValue, 0o600, "private to this app, like the logs")

        let relaunched = relaunch()
        await relaunched.refresh()
        XCTAssertEqual(relaunched.matches.map(\.id), ["m1", "m2"], "the last schedule this phone read")
        XCTAssertEqual(relaunched.onAir?.id, "m1")
        XCTAssertNotNil(relaunched.problem, "and that it's offline")
        let restored = try XCTUnwrap(relaunched.board)
        XCTAssertEqual(restored.snapshot?.score.home, 1)
        XCTAssertEqual(restored.queued, 1)
        XCTAssertTrue(restored.canScore)

        await server.set(offline: false)
        await relaunched.refresh()
        await settle(restored)
        XCTAssertEqual(restored.queued, 0)
        XCTAssertNil(relaunched.problem)
        let operations = await server.operations("m1")
        XCTAssertEqual(operations, ["award_point"], "sent once")
        let snapshot = await server.snapshot("m1")
        XCTAssertEqual(snapshot?.score.home, 1)
    }

    func testStartingAnUpcomingMatchOffline() async throws {
        await server.addMatch(makeSnapshot(id: "m1", status: .upcoming, scorer: "creator", teams: ("Eagles", "Hawks")), team: "t1")
        let day = makeDay()
        await day.refresh()
        await server.set(offline: true)
        await day.startMatch()
        let startedBy = Date()
        let board = try XCTUnwrap(day.board)
        XCTAssertNil(board.problem)
        XCTAssertEqual(board.snapshot?.status, .active)
        XCTAssertTrue(board.canScore, "starting it claims the seat")
        XCTAssertEqual(day.selected?.id, "m1")
        XCTAssertEqual(day.selected?.status, .active)
        board.tap(.right)
        await settle(board)
        XCTAssertEqual(board.queued, 2)
        let waiting = await server.snapshot("m1")
        XCTAssertEqual(waiting?.status, .upcoming)

        await server.set(offline: false)
        await day.refresh()
        await settle(board)
        XCTAssertEqual(board.queued, 0)
        let fetched = await server.snapshot("m1")
        let snapshot = try XCTUnwrap(fetched)
        XCTAssertEqual(snapshot.status, .active)
        XCTAssertEqual(snapshot.scorer.deviceId, "d1")
        XCTAssertEqual(snapshot.score.away, 1)
        XCTAssertLessThanOrEqual(try XCTUnwrap(snapshot.startedAt), startedBy, "started when it really did")
        let operations = await server.operations("m1")
        XCTAssertEqual(operations, ["start_match", "award_point"])
        XCTAssertEqual(day.onAir?.id, "m1")
    }

    func testNewMatchNowOfflineSyncsAsOneCreatedMatchWithItsPoints() async throws {
        await server.set(offline: true)
        let day = makeDay(ids: ["n1"])
        await day.refresh()
        var draft = NewMatchDraft.next(for: team, last: nil, defaultRules: nil)
        draft.team2.setName("Owls")
        let started = await day.newMatchNow(draft, court: "Court 2")
        XCTAssertTrue(started, String(describing: day.problem))
        XCTAssertEqual(day.selected?.id, "n1")
        let board = try XCTUnwrap(day.board)
        XCTAssertEqual(board.gameId, "n1")
        XCTAssertTrue(board.canScore)
        board.tap(.left)
        board.tap(.left)
        await settle(board)
        XCTAssertEqual(board.snapshot?.score.home, 2)
        XCTAssertEqual(board.queued, 2)

        // Still offline after a relaunch: the new match and its points are there.
        let relaunched = relaunch()
        await relaunched.refresh()
        XCTAssertEqual(relaunched.selected?.id, "n1")
        let restored = try XCTUnwrap(relaunched.board)
        XCTAssertEqual(restored.snapshot?.score.home, 2)
        XCTAssertEqual(restored.queued, 2)

        await server.set(offline: false)
        await relaunched.refresh()
        await settle(restored)
        XCTAssertEqual(restored.queued, 0)
        let bodies = await server.creationBodies
        XCTAssertEqual(bodies.count, 1, "created once")
        XCTAssertEqual(bodies.first?["court"] as? String, "Court 2")
        XCTAssertNotNil(bodies.first?["startedAt"], "when it really started")
        let operations = await server.operations("n1")
        XCTAssertEqual(operations, ["award_point", "award_point"])
        let fetched = await server.snapshot("n1")
        let snapshot = try XCTUnwrap(fetched)
        XCTAssertEqual(snapshot.status, .active)
        XCTAssertEqual(snapshot.score.home, 2)
        XCTAssertEqual(snapshot.scorer.deviceId, "d1")
        XCTAssertEqual(relaunched.onAir?.id, "n1")
        XCTAssertEqual(relaunched.matches.filter { $0.id == "n1" }.count, 1)
    }

    func testAMatchInAStatusThisBuildDoesNotKnowGetsNoBoard() async throws {
        await server.addMatch(makeSnapshot(id: "m1", status: .unknown, scorer: "d1"), team: "t1")
        await server.setStream("t1") { $0.onAir = "m1" }
        let day = makeDay()
        await day.refresh()
        XCTAssertEqual(day.selected?.id, "m1")
        XCTAssertEqual(day.selected?.status, .unknown)
        XCTAssertNil(day.board, "never scored, online or not")
        await day.startMatch()
        await day.endMatch("m1")
        XCTAssertNil(day.board)

        await server.set(offline: true)
        let relaunched = relaunch()
        await relaunched.refresh()
        XCTAssertEqual(relaunched.selected?.status, .unknown)
        XCTAssertNil(relaunched.board, "nor from the cached schedule")
        let operations = await server.operations("m1")
        XCTAssertEqual(operations, [])
        XCTAssertFalse(FileManager.default.fileExists(atPath: outbox.url(for: "m1").path))
    }

    func testARelaunchShowsTheLastDayWhileTheServerIsSlow() async throws {
        await server.addMatch(makeSnapshot(id: "m1", scorer: "d1", teams: ("Eagles", "Hawks"), order: 1), team: "t1")
        await server.setStream("t1") { $0.state = .live; $0.onAir = "m1" }
        let day = makeDay()
        await day.refresh()

        // Offline, a phone's schedule read takes about 20 s to fail: the day can't wait for it.
        let held = HeldReply()
        let relaunched = makeDay(holding: held, outbox: MatchOutbox(directory: outboxDirectory))
        await held.arm()
        let loading = Task { await relaunched.refresh() }
        await eventually { await held.holding }
        XCTAssertEqual(relaunched.matches.map(\.id), ["m1"], "the last day shows while the server hasn't answered")
        XCTAssertEqual(relaunched.onAir?.id, "m1")
        await eventually { await MainActor.run { relaunched.board?.canScore == true } }
        await held.release()
        await loading.value
        XCTAssertEqual(relaunched.matches.map(\.id), ["m1"])
        XCTAssertNil(relaunched.problem)
    }

    func testCommandsQueuedOfflineOnAPhoneWithAFastClockAreAccepted() async throws {
        await server.set(clockSkew: -30) // this phone's clock is 30 s ahead of the server's
        await server.addMatch(makeSnapshot(id: "m1", status: .upcoming, scorer: "creator", teams: ("Eagles", "Hawks")), team: "t1")
        let day = makeDay()
        await day.refresh()

        await server.set(offline: true)
        let relaunched = relaunch()
        await relaunched.refresh()
        await relaunched.startMatch()
        let board = try XCTUnwrap(relaunched.board)
        board.tap(.left)
        await settle(board)
        XCTAssertEqual(board.queued, 2)

        await server.set(offline: false)
        await relaunched.refresh()
        await settle(board)
        XCTAssertNil(board.discarded, "stamped in the server's time, so never clock_skew")
        XCTAssertEqual(board.queued, 0)
        let operations = await server.operations("m1")
        XCTAssertEqual(operations, ["start_match", "award_point"])
        let snapshot = await server.snapshot("m1")
        XCTAssertEqual(snapshot?.status, .active)
        XCTAssertEqual(snapshot?.score.home, 1)
    }

    func testALogAlreadyOpenAsksWithTheNewSessionAfterASignIn() async throws {
        await server.addMatch(makeSnapshot(id: "m1", status: .upcoming, scorer: "creator", teams: ("Eagles", "Hawks")), team: "t1")
        let day = makeDay()
        await day.refresh()
        await server.set(offline: true)
        await day.startMatch() // its log is open in this process and hasn't joined yet
        XCTAssertEqual(day.board?.queued, 1)

        // Signing in with Apple replaces the session token mid-session.
        await server.revoke(token: "session")
        await server.signedIn("jd@example.com", token: "session-2", team: "t1", role: .owner)
        await server.set(offline: false)
        let signedIn = TeamAccess(endpoint: owner.endpoint, token: "session-2", teamId: "t1", deviceId: "d1")
        let after = makeDay(.team(signedIn, teamName: "Cascade 14 Black", role: .owner))
        await after.refresh()
        let board = try XCTUnwrap(after.board)
        await settle(board)
        XCTAssertEqual(board.queued, 0)
        let operations = await server.operations("m1")
        XCTAssertEqual(operations, ["start_match"])
        let joins = await server.requests.filter { $0.path.hasSuffix("/m1/join") }.map(\.token)
        XCTAssertEqual(joins, ["session-2"])
    }

    func testARefusedStartShowsWhy() async throws {
        await server.addMatch(makeSnapshot(id: "m1", status: .upcoming, scorer: "creator", teams: ("Eagles", "Hawks")), team: "t1")
        try FileManager.default.createDirectory(at: outboxDirectory, withIntermediateDirectories: true)
        try Data("not a log".utf8).write(to: outbox.url(for: "m1"))
        let day = makeDay()
        await day.refresh()
        await day.startMatch()
        XCTAssertEqual(day.problem, "Couldn't save on this phone. Free up space or unlock the phone, then try again.")
        XCTAssertNil(day.board)
        XCTAssertEqual(day.selected?.status, .upcoming)
        let operations = await server.operations("m1")
        XCTAssertEqual(operations, [])
    }

    func testAnUnreadableLogIsNeverCleared() async throws {
        await server.addMatch(makeSnapshot(id: "m1", status: .ended), team: "t1")
        try FileManager.default.createDirectory(at: outboxDirectory, withIntermediateDirectories: true)
        try Data("not a log".utf8).write(to: outbox.url(for: "m1"))
        let day = makeDay()
        await day.refresh()
        await day.refresh()
        XCTAssertTrue(FileManager.default.fileExists(atPath: outbox.url(for: "m1").path), "it may hold changes the server never had")
    }

    func testAGuestRelaunchedOfflineShowsItsMatchFromItsLog() async throws {
        await server.addMatch(makeSnapshot(id: "mG", scorer: "guest-phone"), team: "t1")
        let credential = await server.issueCredential(gameId: "mG", deviceId: "guest-phone", role: .score)
        let session = MatchSession(endpoint: "https://scorebug.live", credential: credential, layout: CourtLayout(), startedAt: Date())
        let day = makeDay(.guest(session))
        await day.refresh()
        let board = try XCTUnwrap(day.board)
        await settle(board)
        await server.set(offline: true)
        board.tap(.left)
        await settle(board)
        XCTAssertEqual(board.queued, 1)

        let relaunched = makeDay(.guest(session), outbox: MatchOutbox(directory: outboxDirectory))
        await relaunched.refresh()
        XCTAssertEqual(relaunched.matches.map(\.id), ["mG"])
        let restored = try XCTUnwrap(relaunched.board)
        XCTAssertEqual(restored.snapshot?.score.home, 1)
        XCTAssertEqual(restored.queued, 1)
        XCTAssertTrue(restored.canScore)

        await server.set(offline: false)
        await relaunched.refresh()
        await settle(restored)
        XCTAssertEqual(restored.queued, 0)
        let snapshot = await server.snapshot("mG")
        XCTAssertEqual(snapshot?.score.home, 1)
    }

    // MARK: Schedule

    func testScheduledMatchUsesTheDefaultFormat() async throws {
        await server.set(defaultRules: MatchFormat.bestOf5.rules, team: "t1")
        let day = makeDay(ids: ["m9"])
        await day.refresh()
        XCTAssertEqual(day.defaultRules, MatchFormat.bestOf5.rules)
        var draft = NewMatchDraft.next(for: team, last: nil, defaultRules: day.defaultRules)
        XCTAssertEqual(draft.team1.name, "Cascade 14 Black", "Team 1 is this team")
        XCTAssertEqual(draft.team1.color, "#2563eb")
        XCTAssertEqual(draft.format, .bestOf5)
        draft.team2.setName("Summit 14 Red")
        let at = Date(timeIntervalSince1970: 1_800_000_000)
        let saved = await day.save(draft, scheduledAt: at, court: " Court 3 ", tournament: "Spring Classic", editing: nil)
        XCTAssertTrue(saved, String(describing: day.problem))
        let bodies = await server.creationBodies
        let body = try XCTUnwrap(bodies.last)
        XCTAssertEqual((body["rules"] as? [String: Any])?["bestOf"] as? Int, 5)
        XCTAssertEqual(body["start"] as? Bool, false)
        XCTAssertEqual(body["court"] as? String, "Court 3")
        XCTAssertEqual(body["tournament"] as? String, "Spring Classic")
        XCTAssertEqual(day.matches.map(\.id), ["m9"])
        XCTAssertEqual(day.matches.first?.status, .upcoming)
        XCTAssertEqual(day.matches.first?.scheduledAt, at)
        XCTAssertNil(day.board, "scheduling never starts it")

        draft.format = .bestOf3
        let edited = await day.save(draft, scheduledAt: nil, court: nil, tournament: nil, editing: "m9")
        XCTAssertTrue(edited)
        let patch = await server.requests.last { $0.method == "PATCH" }
        XCTAssertEqual(patch?.path, "/v1/teams/t1/matches/m9")
        XCTAssertEqual(day.matches.first?.rules.bestOf, 3)
        XCTAssertNil(day.matches.first?.court)

        // The last draft's opponent is kept, but another team's Team 1 never becomes this team's.
        var other = NewMatchDraft()
        other.team1.setName("Summit 14 Red")
        other.team2.setName("Cascade 14 Black")
        let next = NewMatchDraft.next(for: team, last: other, defaultRules: nil)
        XCTAssertEqual(next.team1.name, "Cascade 14 Black")
        XCTAssertEqual(next.team2.name, "", "the old Team 1 isn't this team's opponent")
        XCTAssertEqual(NewMatchDraft.next(for: team, last: draft, defaultRules: nil).team2.name, "Summit 14 Red")
    }

    func testOnlyUpcomingMatchesCanBeEditedOrDeleted() async throws {
        await server.addMatch(makeSnapshot(id: "m1", teams: ("Eagles", "Hawks")), team: "t1")
        await server.addMatch(makeSnapshot(id: "m2", status: .upcoming, order: 1), team: "t1")
        await server.addMatch(makeSnapshot(id: "m3", status: .upcoming, order: 2), team: "t1")
        let day = makeDay()
        await day.refresh()

        await day.delete("m1")
        XCTAssertEqual(day.problem, "This match has started.")
        XCTAssertTrue(day.matches.contains { $0.id == "m1" })
        var draft = NewMatchDraft.next(for: team, last: nil, defaultRules: nil)
        draft.team2.setName("Hawks")
        let edited = await day.save(draft, scheduledAt: nil, court: nil, tournament: nil, editing: "m1")
        XCTAssertFalse(edited)
        XCTAssertEqual(day.problem, "This match has started.")

        await day.move(["m3", "m2"])
        XCTAssertNil(day.problem)
        XCTAssertEqual(day.matches.map(\.id), ["m1", "m3", "m2"])

        day.select("m2")
        await day.delete("m2")
        XCTAssertNil(day.problem)
        XCTAssertEqual(day.matches.map(\.id), ["m1", "m3"])
        XCTAssertNil(day.selectedID, "a deleted match is no longer selected")
    }

    // MARK: Stream

    func testStreamControlsFollowRole() async throws {
        let mom = makeMemberDay()
        await mom.refresh()
        XCTAssertEqual(mom.stream?.state, .off)
        XCTAssertFalse(mom.canEndStream)
        await mom.startStream()
        XCTAssertNil(mom.problem)
        XCTAssertEqual(mom.stream?.state, .live, "any member can start the stream")
        XCTAssertFalse(mom.canEndStream, "only owners end it")
        await mom.endStream()
        let ends = await server.requests.filter { $0.path.hasSuffix("/stream/end") }
        XCTAssertTrue(ends.isEmpty)

        let day = makeDay()
        await day.refresh()
        XCTAssertTrue(day.canEndStream)
        let cap = try XCTUnwrap(day.stream?.endsAt)
        await day.extendStream()
        XCTAssertGreaterThan(try XCTUnwrap(day.stream?.endsAt), cap)
        await day.setShowCamera(true)
        XCTAssertEqual(day.stream?.showCameraBetweenMatches, true)
        await day.endStream()
        XCTAssertNil(day.problem)
        XCTAssertEqual(day.stream?.state, .off)
        XCTAssertFalse(day.canEndStream)
    }

    func testCameraAsksBeforeTakingOverFromAnotherPhone() async throws {
        let day = makeDay()
        await day.refresh()
        XCTAssertNil(day.cameraToTakeOver, "no camera, stream off")

        let riley = TeamCamera(deviceId: "riley-phone", deviceName: "Riley's iPhone", epoch: 3, lastSeenAt: Date())
        await server.setStream("t1") { $0.camera = riley }
        await day.refresh()
        XCTAssertNil(day.cameraToTakeOver, "the stream is off: nobody's video moves")

        await server.setStream("t1") { $0.state = .starting }
        await day.refresh()
        XCTAssertEqual(day.cameraToTakeOver?.deviceName, "Riley's iPhone", "starting: ask")
        await server.setStream("t1") { $0.state = .live }
        await day.refresh()
        XCTAssertEqual(day.cameraToTakeOver?.deviceName, "Riley's iPhone", "live: ask")

        await server.setStream("t1") { $0.camera?.lastSeenAt = Date().addingTimeInterval(-120) }
        await day.refresh()
        XCTAssertNil(day.cameraToTakeOver, "not heard from lately: nobody is filming")

        await server.setStream("t1") { $0.camera = TeamCamera(deviceId: "d1", deviceName: "JD's iPhone", epoch: 4, lastSeenAt: Date()) }
        await day.refresh()
        XCTAssertNil(day.cameraToTakeOver, "this phone already is the camera")

        await server.setStream("t1") { $0.camera = nil }
        await day.refresh()
        XCTAssertNil(day.cameraToTakeOver)
    }

    func testRefusalCopy() async {
        let day = makeDay(), mom = makeMemberDay()
        let cases: [(String, Bool, String)] = [
            ("busy", true, "Scorebug is busy. Try again in a minute."),
            ("youtube_needs_reconnect", true, "YouTube needs reconnecting."),
            ("youtube_needs_reconnect", false, "Ask your team owner to reconnect YouTube."),
            ("youtube_live_disabled", false, "This YouTube channel can't stream yet."),
            ("youtube_unavailable", true, "Couldn't start the stream. Try again."),
            ("stream_unavailable", false, "Couldn't start the stream. Try again."),
            ("container_unavailable", true, "Couldn't start the stream. Try again."),
        ]
        for (code, isOwner, message) in cases {
            await server.set(refuseStreamStart: code)
            let model = isOwner ? day : mom
            await model.startStream()
            XCTAssertEqual(model.problem, message, code)
            XCTAssertNotEqual(model.stream?.state, .live, code)
        }
        await server.setStream("t1") { $0.state = .live }
        await day.startStream()
        XCTAssertNil(day.problem, "already live is not a problem")
        XCTAssertEqual(day.stream?.state, .live)
    }

    func testSubscriptionAndUpgradeRefusalsPromptOwnersAndNotifyMembers() async throws {
        let plan = TeamPlanView(tier: .free, canStream: false, maxVideoProfile: .hd720, trialAvailable: false)
        await server.set(plan: plan, for: "t1")
        let ownerDay = makeDay()
        let memberDay = makeMemberDay()
        await ownerDay.refresh()
        await memberDay.refresh()
        XCTAssertEqual(ownerDay.plan, plan)
        XCTAssertEqual(memberDay.plan, plan)

        // subscription_required: owner gets paywall prompt, member gets plain message.
        await server.set(refuseStreamStart: "subscription_required")
        await ownerDay.startStream()
        XCTAssertEqual(ownerDay.paywallPrompt, .subscribe)
        XCTAssertNil(ownerDay.problem)

        await server.set(refuseStreamStart: "subscription_required")
        await memberDay.startStream()
        XCTAssertNil(memberDay.paywallPrompt)
        XCTAssertEqual(memberDay.problem, "Ask your team owner to enable streaming.")

        // upgrade_required: owner gets upgrade paywall prompt, member gets plain message.
        await server.set(refuseStreamStart: "upgrade_required")
        await ownerDay.startStream(videoProfile: .fullHD1080)
        XCTAssertEqual(ownerDay.paywallPrompt, .upgradeToPro)
        XCTAssertNil(ownerDay.problem)

        await server.set(refuseStreamStart: "upgrade_required")
        await memberDay.startStream(videoProfile: .fullHD1080)
        XCTAssertNil(memberDay.paywallPrompt)
        XCTAssertEqual(memberDay.problem, "Ask your team owner to upgrade to Team Pro for 1080p streaming.")

        // Requested videoProfile reaches the server.
        let requested = await server.requestedVideoProfiles
        XCTAssertEqual(requested.suffix(2), ["1080p30", "1080p30"])
    }

    func testStreamAndTeamLimitRefusalsShowClearPlainEnglishMessages() async {
        let ownerDay = makeDay()
        let memberDay = makeMemberDay()

        await server.set(refuseStreamStart: "stream_limit_reached")
        await ownerDay.startStream()
        XCTAssertNil(ownerDay.paywallPrompt)
        XCTAssertEqual(ownerDay.problem, "Your plan allows one live stream at a time. End your other team's stream first.")

        await server.set(refuseStreamStart: "team_limit_reached")
        await memberDay.startStream()
        XCTAssertNil(memberDay.paywallPrompt)
        XCTAssertEqual(memberDay.problem, "Your plan covers up to 3 active teams. Manage plans or add another owner to stream more teams.")

        XCTAssertEqual(
            FriendlyError.message(code: "stream_limit_reached", status: 409),
            "Your plan allows one live stream at a time. End your other team's stream first."
        )
        XCTAssertEqual(
            FriendlyError.message(code: "team_limit_reached", status: 409),
            "Your plan covers up to 3 active teams. Manage plans or add another owner to stream more teams."
        )
    }

    // MARK: Guest

    func testGuestSourceShowsOneMatchAndTheStream() async throws {
        await server.addMatch(makeSnapshot(id: "m1", scorer: "filming-phone"), team: "t1")
        await server.addMatch(makeSnapshot(id: "m2", status: .upcoming, order: 1), team: "t1")
        await server.setStream("t1") {
            $0.state = .live; $0.onAir = "m1"
            $0.health = StreamHealth(status: .poor, rung: .p540, backlogMs: 1800, updatedAt: Date())
        }
        let credential = await server.issueCredential(gameId: "m1", deviceId: "guest-phone", role: .score)
        let session = MatchSession(endpoint: "https://scorebug.live", credential: credential, layout: CourtLayout(), startedAt: Date())
        let day = makeDay(.guest(session))
        await day.refresh()
        XCTAssertEqual(day.matches.map(\.id), ["m1"])
        XCTAssertEqual(day.stream?.state, .live)
        XCTAssertEqual(day.selected?.id, "m1")
        XCTAssertEqual(day.onAir?.id, "m1")
        XCTAssertFalse(day.canEndStream)
        let board = try XCTUnwrap(day.board)
        await settle(board)
        XCTAssertTrue(board.ownsScoring, "a phone that just joined with a code takes over once")

        // The Watch mirrors the board, with the stream's live state and health.
        let watch = try XCTUnwrap(board.watchState)
        XCTAssertTrue(watch.isLive)
        XCTAssertEqual(watch.streamHealth, .poor)
        await server.setStream("t1") { $0.health = StreamHealth(status: .good, rung: .p1080, backlogMs: 100, updatedAt: Date()) }
        await day.refresh()
        XCTAssertEqual(board.watchState?.streamHealth, .good)

        let paths = await server.requests.map(\.path)
        XCTAssertFalse(paths.contains { $0.hasPrefix("/v1/teams/") }, "a match code reads only its own match")
    }

    // MARK: Routes

    func testRouteRestoresAfterRelaunch() async throws {
        let store = MemorySecureStore()
        let defaults = UserDefaults(suiteName: "scorebug.tests.\(UUID().uuidString)")!
        let app = makeTestApp(server: server, store: store, defaults: defaults)
        await app.signInWithGoogle()
        let access = try XCTUnwrap(app.access(teamId: "t1"))
        app.begin(.scorer(access))
        XCTAssertEqual(app.route, .scorer(access))
        XCTAssertFalse(app.routeWasRestored)

        let relaunched = makeTestApp(server: server, store: store, defaults: defaults)
        XCTAssertEqual(relaunched.route, .scorer(access))
        XCTAssertTrue(relaunched.routeWasRestored)
        relaunched.begin(.camera(access))
        XCTAssertEqual(makeTestApp(server: server, store: store, defaults: defaults).route, .camera(access))

        relaunched.finish()
        XCTAssertEqual(relaunched.route, .home)
        XCTAssertEqual(makeTestApp(server: server, store: store, defaults: defaults).route, .home)
    }

    func testRemoteMatchEndPinsEndedMatchUntilDismissedOrNextMatchStarts() async throws {
        await server.addMatch(makeSnapshot(id: "m1", status: .active, scorer: "watch-phone", teams: ("Eagles", "Hawks"), order: 1), team: "t1")
        await server.addMatch(makeSnapshot(id: "m2", status: .upcoming, teams: ("Eagles", "Owls"), order: 2), team: "t1")
        await server.setStream("t1") { $0.state = .live; $0.onAir = "m1" }
        let day = makeDay()
        await day.refresh()
        XCTAssertEqual(day.selected?.id, "m1")
        XCTAssertNil(day.selectedID)
        XCTAssertEqual(day.board?.isEnded, false)
        XCTAssertEqual(day.nextUpcoming?.id, "m2")

        // Another device (Watch or scorer phone) ends m1 remotely.
        await server.end("m1")
        await day.refresh()
        XCTAssertEqual(day.selectedID, "m1", "the ended match stays pinned so the post-match recap card appears")
        XCTAssertEqual(day.board?.gameId, "m1")
        XCTAssertEqual(day.board?.isEnded, true)
        XCTAssertEqual(day.nextUpcoming?.id, "m2")

        // If another device starts m2 while the tripod phone wasn't touched, the auto-pin clears.
        await server.startMatch("m2")
        await day.refresh()
        XCTAssertNil(day.selectedID, "starting a new match automatically clears the remote end pin")
        XCTAssertEqual(day.selected?.id, "m2")
        XCTAssertEqual(day.board?.gameId, "m2")
    }
}

/// Holds one schedule reply, read from the server already, until released: a slow poll.
actor HeldReply {
    private var armed = false
    private var waiter: CheckedContinuation<Void, Never>?
    private(set) var holding = false

    func arm() { armed = true }
    func hold() async {
        guard armed else { return }
        armed = false
        holding = true
        await withCheckedContinuation { waiter = $0 }
    }
    func release() {
        waiter?.resume()
        waiter = nil
        holding = false
    }
}
