import Combine
import Foundation
import ScorebugCore
import XCTest

@MainActor final class ScoreboardModelTests: XCTestCase {
    private var server: FakeScorebugServer!
    private var directory: URL!
    private var feedback: [ScoreboardModel.Feedback] = []
    private var savedLayouts: [CourtLayout] = []

    override func setUp() async throws {
        server = FakeScorebugServer()
        directory = FileManager.default.temporaryDirectory.appendingPathComponent("boards-\(UUID().uuidString)", isDirectory: true)
        feedback = []; savedLayouts = []
    }

    override func tearDown() async throws { try? FileManager.default.removeItem(at: directory) }

    private func makeBoard(scorer: String = "phone", takeOver: Bool = false,
                           snapshot: MatchSnapshot? = nil) async -> ScoreboardModel {
        await server.addMatch(snapshot ?? makeSnapshot(scorer: scorer))
        let board = await board(takeOver: takeOver)
        await board.start()
        await settle(board)
        return board
    }

    /// A board scoring m1 as "phone", with its log in a fresh directory unless `outbox` (the same
    /// directory again is a relaunch).
    private func board(takeOver: Bool = false, outbox: MatchOutbox? = nil,
                       transport: MatchHTTPClient.Transport? = nil) async -> ScoreboardModel {
        let credential = await server.issueCredential(gameId: "m1", deviceId: "phone", role: .score)
        let server = server!
        let outbox = outbox ?? MatchOutbox(directory: directory.appendingPathComponent(UUID().uuidString, isDirectory: true))
        let endpoint = "https://score.example.com"
        let client = MatchHTTPClient(endpoint: try! ScoringEndpoint(endpoint), transport: transport ?? { try await server.respond($0) })
        let log = outbox.log(for: "m1", endpoint: endpoint, deviceId: "phone", source: .guest(credential), client: client)
        let board = ScoreboardModel(gameId: "m1", deviceId: "phone", log: log, layout: CourtLayout(), takeOverOnStart: takeOver)
        board.feedback = { [unowned self] in feedback.append($0) }
        board.onLayoutChange = { [unowned self] in savedLayouts.append($0) }
        return board
    }

    /// Waits until every change has reached the log and the server has answered or failed
    /// (CI machines can be slow).
    private func settle(_ board: ScoreboardModel) async {
        await board.saved()
        await board.log.flushed()
        await board.show()
    }

    func testTapHalvesScoreTheTeamOnThatSide() async {
        let board = await makeBoard()
        XCTAssertTrue(board.canScore)
        board.tap(.left)
        await settle(board)
        XCTAssertEqual(board.snapshot?.score.home, 1, "Team 1 starts on the left")
        board.tap(.right)
        board.tap(.right)
        await settle(board)
        XCTAssertEqual(board.snapshot?.score.away, 2)
        XCTAssertEqual(feedback.filter { $0 == .point }.count, 3, "a haptic per point")
        let operations = await server.operations("m1")
        XCTAssertEqual(operations, ["award_point", "award_point", "award_point"])
    }

    func testSwapSidesFlipsWhichTeamEachHalfScores() async {
        let board = await makeBoard()
        board.swapSides()
        XCTAssertEqual(board.team(on: .left), .team2)
        XCTAssertEqual(savedLayouts.last?.leftTeam, .team2, "saved so a relaunch keeps the sides")
        board.tap(.left)
        await settle(board)
        XCTAssertEqual(board.snapshot?.score.away, 1)
        XCTAssertEqual(board.snapshot?.score.home, 0)
    }

    func testUndoRemovesTheLastPoint() async {
        let board = await makeBoard()
        XCTAssertFalse(board.canUndo)
        board.tap(.left); board.tap(.left)
        await settle(board)
        XCTAssertTrue(board.canUndo)
        board.undo()
        await settle(board)
        XCTAssertEqual(board.snapshot?.score.home, 1)
        XCTAssertTrue(feedback.contains(.undo))
    }

    func testSetPointConfirmEndsSetWithoutPromptingToSwitchSides() async {
        let board = await makeBoard()
        await server.force("m1", home: 24, away: 20)
        await board.poll()
        XCTAssertNil(board.flow.prompt)
        board.tap(.left)
        await settle(board)
        XCTAssertEqual(board.flow.prompt?.title, "Cascade wins set 1?")
        XCTAssertEqual(board.flow.prompt?.confirmLabel, "End set")
        board.confirmSetEnd()
        XCTAssertNil(board.flow.prompt, "hidden right away")
        await settle(board)
        XCTAssertEqual(board.snapshot?.score.set, 2)
        XCTAssertEqual(board.snapshot?.score.homeSets, 1)
        XCTAssertFalse(board.flow.asksToSwap, "no automatic switch-sides prompt between sets")
        XCTAssertEqual(board.team(on: .left), .team1)
        XCTAssertTrue(feedback.contains(.setEnded))
        // Manual swap from More still switches court sides on demand.
        board.handle(.swapSides)
        XCTAssertEqual(board.team(on: .left), .team2)
    }

    func testManualSwapSidesCanBeToggledBack() async {
        let board = await makeBoard()
        XCTAssertEqual(board.team(on: .left), .team1)
        board.swapSides()
        XCTAssertEqual(board.team(on: .left), .team2)
        board.swapSides()
        XCTAssertEqual(board.team(on: .left), .team1)
        XCTAssertFalse(board.flow.asksToSwap)
    }

    func testDecliningKeepsPlayingAndUndoFromPromptRemovesThePoint() async {
        let board = await makeBoard()
        await server.force("m1", home: 24, away: 22)
        await board.poll()
        board.tap(.left)
        await settle(board)
        XCTAssertNotNil(board.flow.prompt)
        board.declineSetEnd()
        await board.poll()
        XCTAssertNil(board.flow.prompt, "a poll doesn't bring a declined set point back")
        board.tap(.left)
        await settle(board)
        XCTAssertEqual(board.flow.prompt?.scoreLine, "26 – 22")
        board.undoFromPrompt()
        await settle(board)
        XCTAssertEqual(board.snapshot?.score.home, 25)
        XCTAssertEqual(board.snapshot?.score.set, 1, "no set was ended")
    }

    func testDecidingSetEndsTheMatch() async {
        let board = await makeBoard()
        await server.force("m1", home: 14, away: 12, set: 3, homeSets: 1, awaySets: 1)
        await board.poll()
        board.tap(.left)
        await settle(board)
        XCTAssertEqual(board.flow.prompt?.confirmLabel, "End match")
        XCTAssertEqual(board.flow.prompt?.detail, "That makes it 2–1 in sets and ends the match.")
        board.confirmSetEnd()
        await settle(board)
        XCTAssertTrue(board.isEnded)
        XCTAssertFalse(board.flow.asksToSwap)
        let operations = await server.operations("m1")
        XCTAssertEqual(Array(operations.suffix(2)), ["end_set", "end_match"])
    }

    func testInvitedScorerTakesOverOnceAndTheFilmingPhoneCanTakeBack() async {
        let board = await makeBoard(scorer: "filming-phone", takeOver: true)
        await settle(board)
        XCTAssertTrue(board.ownsScoring)
        XCTAssertEqual(board.snapshot?.scorer.epoch, 2)

        let other = await makeBoard(scorer: "filming-phone", takeOver: false)
        XCTAssertTrue(other.scoringElsewhere)
        other.tap(.left)
        XCTAssertEqual(other.problem, "Another device is scoring. Tap Take over to score here.")
        other.takeOver()
        await settle(other)
        XCTAssertTrue(other.ownsScoring)
    }

    /// The screens poll right after start(); that must not starve the queued take-over.
    func testTakeOverSurvivesAnImmediatePoll() async {
        await server.addMatch(makeSnapshot(scorer: "filming-phone"))
        let board = await board(takeOver: true)
        await board.start()
        async let polled: Void = board.poll()
        async let again: Void = board.poll()
        _ = await (polled, again)
        await settle(board)
        XCTAssertTrue(board.ownsScoring, String(describing: board.problem))
        XCTAssertNil(board.problem)
    }

    func testTheEnginesRefusalShowsAPlainMessageAndSendsNothing() async {
        let board = await makeBoard()
        board.undo()
        XCTAssertEqual(board.problem, "Nothing to undo.", "found at once, without the log")
        await settle(board)
        XCTAssertEqual(board.problem, "Nothing to undo.")
        XCTAssertTrue(feedback.contains(.problem))
        XCTAssertEqual(board.queued, 0)
        await board.poll()
        XCTAssertEqual(board.problem, "Nothing to undo.", "a refusal stays until the next change")
        board.tap(.left)
        await settle(board)
        XCTAssertNil(board.problem)
        let operations = await server.operations("m1")
        XCTAssertEqual(operations, ["award_point"])
    }

    func testAChangeTheServerRefusesIsDiscardedWithANotice() async throws {
        let board = await makeBoard()
        // The score moved on the server since this phone's last look.
        await server.force("m1", home: 3, away: 3)
        board.tap(.left)
        await settle(board)
        let notice = try XCTUnwrap(board.discarded)
        XCTAssertEqual(notice.reason, .rejected(code: "revision_conflict"))
        XCTAssertEqual(notice.operations, [.awardPoint(side: .home)])
        XCTAssertEqual(board.snapshot?.score.home, 3, "the server's score, not the refused one")
        XCTAssertEqual(board.queued, 0)
        XCTAssertTrue(feedback.contains(.problem))
        board.acknowledgeDiscarded()
        await eventually { await MainActor.run { board.discarded == nil } }
    }

    func testPointTappedAsTheStreamStartsStillCounts() async {
        let board = await makeBoard()
        await server.bumpRevision("m1")
        board.tap(.left)
        await settle(board)
        XCTAssertNil(board.problem)
        XCTAssertEqual(board.snapshot?.score.home, 1)
        let snapshot = await server.snapshot("m1")
        XCTAssertEqual(snapshot?.score.home, 1, "counted once")
    }

    func testALostReplyIsSentAgainAndCountsOnce() async {
        let board = await makeBoard()
        await server.set(dropNextReply: true) // the point arrives, the reply is lost
        board.tap(.left)
        await settle(board)
        XCTAssertEqual(board.connection, .offline)
        XCTAssertEqual(board.queued, 1)
        XCTAssertEqual(board.snapshot?.score.home, 1)
        await board.poll()
        XCTAssertEqual(board.connection, .online)
        XCTAssertEqual(board.queued, 0)
        let snapshot = await server.snapshot("m1")
        XCTAssertEqual(snapshot?.score.home, 1, "counted exactly once")
    }

    // MARK: Offline

    func testATapOfflineShowsAtOnceAndIsSentOnceWhenBack() async {
        let board = await makeBoard()
        await server.set(offline: true)
        board.tap(.left)
        board.tap(.left)
        await settle(board)
        XCTAssertEqual(board.snapshot?.score.home, 2, "the board shows it without the server")
        XCTAssertEqual(board.queued, 2)
        XCTAssertEqual(board.connection, .offline)
        XCTAssertTrue(board.canUndo)
        var operations = await server.operations("m1")
        XCTAssertEqual(operations, [])

        await server.set(offline: false)
        await board.poll()
        XCTAssertEqual(board.queued, 0)
        XCTAssertEqual(board.connection, .online)
        operations = await server.operations("m1")
        XCTAssertEqual(operations, ["award_point", "award_point"], "each sent once, in order")
        let snapshot = await server.snapshot("m1")
        XCTAssertEqual(snapshot?.score.home, 2)
    }

    /// The screen never waits on the log or the network: a tap shows in the same main-actor turn,
    /// with the log stuck saving an earlier tap and the server holding every command.
    func testATapShowsAtOnceWhileTheLogIsBusyAndTheServerHeld() async throws {
        await server.addMatch(makeSnapshot())
        let server = server!
        let gate = Gate()
        let credential = await server.issueCredential(gameId: "m1", deviceId: "phone", role: .score)
        let store = HeldStore(url: directory.appendingPathComponent("oplog-m1.json"))
        let client = MatchHTTPClient(endpoint: try ScoringEndpoint("https://score.example.com"), transport: { request in
            if request.httpMethod == "POST" { await gate.wait() }
            return try await server.respond(request)
        })
        let log = OperationLog(client: client, credentials: ScoringCredentials(.guest(credential), client: client),
                               gameId: "m1", deviceId: "phone", endpointScope: "test", store: store)
        let board = ScoreboardModel(gameId: "m1", deviceId: "phone", log: log, layout: CourtLayout())
        board.feedback = { [unowned self] in feedback.append($0) }
        await board.start()
        XCTAssertTrue(board.canScore)

        store.hold()
        board.tap(.left)
        XCTAssertEqual(board.snapshot?.score.home, 1, "shown before the log has it")
        XCTAssertEqual(board.queued, 1)
        XCTAssertTrue(board.canUndo)
        await eventually { store.isHolding } // the log is stuck saving that tap
        board.tap(.right)
        board.tap(.left)
        board.undo()
        board.tap(.right)
        XCTAssertEqual(board.snapshot?.score.home, 1, "each in tap order, the undo too")
        XCTAssertEqual(board.snapshot?.score.away, 2)
        XCTAssertEqual(board.queued, 5)
        XCTAssertNil(board.problem)

        store.release()
        await board.saved()
        XCTAssertEqual(board.snapshot?.score.home, 1, "the log agrees")
        XCTAssertEqual(board.snapshot?.score.away, 2)
        XCTAssertEqual(board.queued, 5, "all saved, none confirmed: the server is held")
        await gate.open()
        await settle(board)
        XCTAssertEqual(board.queued, 0)
        let operations = await server.operations("m1")
        XCTAssertEqual(operations, ["award_point", "award_point", "award_point", "undo", "award_point"], "sent in tap order")
        let snapshot = await server.snapshot("m1")
        XCTAssertEqual(snapshot?.score.home, 1)
        XCTAssertEqual(snapshot?.score.away, 2)
    }

    /// A poll that started before the set point answers after it: the screen never steps back, and
    /// the set ending buzzes once.
    func testAPollAcrossTapsNeverStepsBackOrBuzzesTwice() async throws {
        await server.addMatch(makeSnapshot())
        let server = server!
        let gate = Gate()
        await gate.open()
        let board = await board(transport: { request in
            let reply = try await server.respond(request)
            if request.httpMethod == "GET", request.url?.path == "/v1/matches/m1" { await gate.wait() }
            return reply
        })
        await board.start()
        await server.force("m1", home: 24, away: 20)
        await board.poll()
        var shown: [MatchSnapshot] = []
        let watching = board.$snapshot.compactMap { $0 }.sink { shown.append($0) }
        defer { watching.cancel() }

        await gate.close()
        let polling = Task { await board.poll() } // reads 24–20, then waits
        await eventually { await gate.waiting > 0 }
        board.tap(.left)
        board.confirmSetEnd()
        await settle(board)
        await gate.open()
        await polling.value
        await settle(board)

        XCTAssertEqual(board.snapshot?.score.set, 2)
        XCTAssertEqual(board.snapshot?.score.homeSets, 1)
        XCTAssertEqual(feedback.filter { $0 == .setEnded }.count, 1, "one buzz for one set")
        let sets = shown.map(\.completedSets.count)
        XCTAssertEqual(sets, sets.sorted(), "never back to before the set ended")
        let revisions = shown.map(\.revision)
        XCTAssertEqual(revisions, revisions.sorted(), "never an older state")
    }

    func testARelaunchOfflineKeepsTheQueue() async {
        let outbox = MatchOutbox(directory: directory)
        await server.addMatch(makeSnapshot())
        let first = await board(outbox: outbox)
        await first.start()
        await server.set(offline: true)
        first.tap(.right)
        await settle(first)

        let relaunched = await board(outbox: MatchOutbox(directory: directory))
        await relaunched.start()
        XCTAssertEqual(relaunched.snapshot?.score.away, 1)
        XCTAssertEqual(relaunched.queued, 1)
        await server.set(offline: false)
        await relaunched.poll()
        XCTAssertEqual(relaunched.queued, 0)
        let snapshot = await server.snapshot("m1")
        XCTAssertEqual(snapshot?.score.away, 1)
    }

    func testAnotherDeviceTakingOverWhileOfflineDiscardsTheQueueWithANotice() async throws {
        let board = await makeBoard()
        board.tap(.left)
        await settle(board)
        await server.set(offline: true)
        board.tap(.left)
        board.tap(.left)
        board.undo()
        await settle(board)
        XCTAssertEqual(board.queued, 3)
        // Meanwhile another phone takes over and scores.
        await server.run(.takeOver, on: "m1", by: "bench-phone")
        await server.run(.awardPoint(side: .away), on: "m1", by: "bench-phone")

        await server.set(offline: false)
        await board.poll()
        let notice = try XCTUnwrap(board.discarded)
        XCTAssertEqual(notice.reason, .scoredElsewhere)
        XCTAssertEqual(notice.operations, [.awardPoint(side: .home), .awardPoint(side: .home), .undo])
        XCTAssertEqual(board.queued, 0)
        XCTAssertEqual(board.snapshot?.score.home, 1, "the server's score: nothing merged")
        XCTAssertEqual(board.snapshot?.score.away, 1)
        XCTAssertTrue(board.scoringElsewhere)
        let snapshot = await server.snapshot("m1")
        XCTAssertEqual(snapshot?.score.home, 1, "the discarded changes never counted")
        board.acknowledgeDiscarded()
        await eventually { await MainActor.run { board.discarded == nil } }
    }

    func testWatchIntentsDriveTheBoardAndMirrorCourtSides() async throws {
        let board = await makeBoard()
        var pushes = 0
        board.onChange = { pushes += 1 }
        board.handle(.point(.team2))
        await settle(board)
        board.handle(.swapSides)
        let state = try XCTUnwrap(board.watchState)
        XCTAssertEqual(state.left.slot, .team2)
        XCTAssertEqual(state.left.points, 1)
        XCTAssertTrue(state.canScore)
        XCTAssertGreaterThan(pushes, 0)
        board.handle(.undo)
        await settle(board)
        XCTAssertEqual(board.snapshot?.score.away, 0)
    }

    func testEndMatchFromTheEndButton() async {
        let board = await makeBoard()
        await board.endMatch()
        XCTAssertTrue(board.isEnded)
        XCTAssertEqual(board.snapshot?.endReason, "Ended by scorer")
    }

    func testWatchEndsASetShortOfTheTargetForTheTeamAhead() async {
        let board = await makeBoard()
        await server.force("m1", home: 18, away: 21)
        await board.poll()
        XCTAssertNil(board.flow.prompt, "21 doesn't win a set to 25")
        board.handle(.endSet)
        await settle(board)
        XCTAssertEqual(board.snapshot?.score.set, 2)
        XCTAssertEqual(board.snapshot?.score.awaySets, 1)
        XCTAssertEqual(board.snapshot?.completedSets.last?.overrideReason, "Ended by scorer")
        XCTAssertFalse(board.flow.asksToSwap, "no automatic switch-sides prompt after ending set")
    }

    func testWatchEndingASetTheRulesDecideIsAPlainSetEnd() async {
        let board = await makeBoard()
        await server.force("m1", home: 24, away: 20)
        await board.poll()
        board.tap(.left)
        await settle(board)
        board.declineSetEnd()
        board.handle(.endSet)
        await settle(board)
        XCTAssertEqual(board.snapshot?.score.homeSets, 1)
        XCTAssertNil(board.snapshot?.completedSets.last?.overrideReason)
    }

    func testWatchEndingTheDecidingSetEndsTheMatch() async {
        let board = await makeBoard()
        await server.force("m1", home: 10, away: 8, set: 3, homeSets: 1, awaySets: 1)
        await board.poll()
        board.handle(.endSet)
        await settle(board)
        XCTAssertTrue(board.isEnded)
        let operations = await server.operations("m1")
        XCTAssertEqual(Array(operations.suffix(2)), ["end_set", "end_match"])
    }

    func testWatchCantEndATiedSet() async {
        let board = await makeBoard()
        await server.force("m1", home: 12, away: 12)
        await board.poll()
        board.handle(.endSet)
        await settle(board)
        XCTAssertEqual(board.snapshot?.score.set, 1)
        let operations = await server.operations("m1")
        XCTAssertFalse(operations.contains("end_set"))
    }

    func testWatchEndsTheMatchAtOneSetAll() async throws {
        let board = await makeBoard()
        await server.force("m1", home: 0, away: 0, set: 3, homeSets: 1, awaySets: 1)
        await board.poll()
        board.handle(.endMatch)
        for _ in 0..<200 where !board.isEnded { try await Task.sleep(for: .milliseconds(10)) }
        await settle(board)
        XCTAssertTrue(board.isEnded)
        XCTAssertEqual(board.snapshot?.endReason, "Ended by scorer")
        XCTAssertEqual(board.watchState?.ended, true)
    }

    func testWatchStateCarriesOfflineQueueConnectionAndDiscardedSummary() async throws {
        let board = await makeBoard()
        XCTAssertEqual(board.watchState?.connection, .online)
        XCTAssertEqual(board.watchState?.queuedCount, 0)
        XCTAssertNil(board.watchState?.discarded)
        XCTAssertNil(board.watchState?.note)

        await server.set(offline: true)
        board.tap(.left)
        board.tap(.left)
        board.undo()
        await settle(board)

        let offlineState = try XCTUnwrap(board.watchState)
        XCTAssertEqual(offlineState.connection, .offline)
        XCTAssertEqual(offlineState.queuedCount, 3)
        XCTAssertEqual(offlineState.note, "Offline · 3 to sync")
        XCTAssertNil(offlineState.discarded)

        // Another phone takes over and scores while this phone is offline.
        _ = await server.run(.takeOver, on: "m1", by: "other-phone")
        _ = await server.run(.awardPoint(side: .away), on: "m1", by: "other-phone")
        await server.set(offline: false)
        await board.poll()
        await settle(board)

        let discardedState = try XCTUnwrap(board.watchState)
        XCTAssertEqual(discardedState.connection, .online)
        XCTAssertEqual(discardedState.queuedCount, 0)
        XCTAssertEqual(discardedState.discarded?.title, "Scored on another device while you were offline")
        XCTAssertEqual(discardedState.discarded?.detail, "CASCADE point ×2, Undo")
        XCTAssertEqual(discardedState.discarded?.count, 3)
        XCTAssertEqual(discardedState.discarded?.scoredElsewhere, true)
        XCTAssertEqual(discardedState.note, "Scored elsewhere · check iPhone")

        // Watch can acknowledge the discard notice too.
        board.handle(.acknowledgeDiscarded)
        await eventually { await MainActor.run { board.discarded == nil } }
        XCTAssertNil(board.watchState?.discarded)
    }
}

/// Holds requests until opened: a slow server.
actor Gate {
    private var opened = false
    private var waiters: [CheckedContinuation<Void, Never>] = []

    var waiting: Int { waiters.count }

    func wait() async {
        guard !opened else { return }
        await withCheckedContinuation { waiters.append($0) }
    }

    func close() { opened = false }

    func open() {
        opened = true
        waiters.forEach { $0.resume() }
        waiters = []
    }
}

/// A log store whose saves can be held: the log actor stays stuck in a save until released.
final class HeldStore: OperationLogStore, @unchecked Sendable {
    private let inner: JSONFileOperationLogStore
    private let condition = NSCondition()
    private var held = false
    private var holding = false

    init(url: URL) { inner = JSONFileOperationLogStore(url: url) }

    var isHolding: Bool { condition.withLock { holding } }

    func hold() { condition.withLock { held = true } }

    func release() {
        condition.withLock {
            held = false
            condition.broadcast()
        }
    }

    func load() throws -> OperationLogRecord? { try inner.load() }

    func save(_ record: OperationLogRecord) throws {
        condition.withLock {
            holding = held
            while held { condition.wait() }
            holding = false
        }
        try inner.save(record)
    }
}
