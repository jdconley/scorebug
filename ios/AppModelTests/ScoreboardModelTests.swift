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
        let log = outbox.log(for: "m1", endpoint: endpoint, deviceId: "phone", client: client,
                             credentials: ScoringCredentials(.guest(credential)))
        let board = ScoreboardModel(gameId: "m1", deviceId: "phone", log: log, layout: CourtLayout(), takeOverOnStart: takeOver)
        board.feedback = { [unowned self] in feedback.append($0) }
        board.onLayoutChange = { [unowned self] in savedLayouts.append($0) }
        return board
    }

    /// Waits until every change has reached the log and the server has answered or failed
    /// (CI machines can be slow).
    private func settle(_ board: ScoreboardModel) async {
        for _ in 0..<50 { await Task.yield() }
        let deadline = Date().addingTimeInterval(10)
        while !board.isIdle, Date() < deadline { try? await Task.sleep(for: .milliseconds(10)) }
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

    func testSetPointConfirmEndsSetAndAsksAboutSwitchingSides() async {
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
        XCTAssertTrue(board.flow.asksToSwap)
        XCTAssertTrue(feedback.contains(.setEnded))
        board.answerSwap(true)
        XCTAssertFalse(board.flow.asksToSwap)
        XCTAssertEqual(board.team(on: .left), .team2)
    }

    func testAnsweringNoKeepsSides() async {
        let board = await makeBoard()
        await server.force("m1", home: 25, away: 20)
        await board.poll()
        board.confirmSetEnd()
        await settle(board)
        board.answerSwap(false)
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

    func testATapShowsBeforeASlowServerAnswers() async {
        await server.addMatch(makeSnapshot())
        let server = server!
        let gate = Gate()
        let board = await board(transport: { request in
            if request.httpMethod == "POST" { await gate.wait() }
            return try await server.respond(request)
        })
        await board.start()
        board.tap(.left)
        await eventually { await MainActor.run { board.snapshot?.score.home == 1 } }
        XCTAssertEqual(board.queued, 1, "shown while the server hasn't answered")
        board.undo()
        board.tap(.right)
        await eventually { await MainActor.run { board.snapshot?.score.away == 1 } }
        XCTAssertEqual(board.snapshot?.score.home, 0, "the undo applied in tap order")
        XCTAssertEqual(board.queued, 3)
        await gate.open()
        await settle(board)
        XCTAssertEqual(board.queued, 0)
        let operations = await server.operations("m1")
        XCTAssertEqual(operations, ["award_point", "undo", "award_point"])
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
        XCTAssertTrue(board.flow.asksToSwap, "then the usual switching-sides question")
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
}

/// Holds requests until opened: a slow server.
actor Gate {
    private var opened = false
    private var waiters: [CheckedContinuation<Void, Never>] = []

    func wait() async {
        guard !opened else { return }
        await withCheckedContinuation { waiters.append($0) }
    }

    func open() {
        opened = true
        waiters.forEach { $0.resume() }
        waiters = []
    }
}
