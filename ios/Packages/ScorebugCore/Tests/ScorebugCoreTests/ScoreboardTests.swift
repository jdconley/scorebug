import XCTest
@testable import ScorebugCore

func makeSnapshot(home: Int = 0, away: Int = 0, set: Int = 1, homeSets: Int = 0, awaySets: Int = 0,
                  completed: [MatchSetResult] = [], pending: MatchSide? = nil, status: MatchStatus = .active,
                  bestOf: Int = 3, revision: Int = 0, scorer: String = "phone", canUndo: Bool = false) -> MatchSnapshot {
    MatchSnapshot(id: "m1", createdAt: "2026-11-15T10:00:00.000Z", revision: revision,
                  teams: MatchTeams(home: MatchTeam(name: "Cascade", shortName: "CASCADE", color: "#2563eb"),
                                    away: MatchTeam(name: "Summit", shortName: "SUMMIT", color: "#f97316")),
                  rules: MatchRules(bestOf: bestOf, pointsToWin: 25, decidingPointsToWin: 15, winBy: 2, pointCap: nil),
                  score: MatchScore(home: home, away: away, set: set, homeSets: homeSets, awaySets: awaySets),
                  completedSets: completed, status: status, endReason: nil, canUndo: canUndo,
                  scorer: MatchScorer(deviceId: scorer, epoch: 1),
                  pendingSetEnd: pending.map(PendingSetEnd.init(winner:)))
}

final class ScoreboardTests: XCTestCase {
    func testCourtLayoutMapsSidesAndSwaps() {
        var layout = CourtLayout()
        XCTAssertEqual(layout.team(on: .left), .team1)
        XCTAssertEqual(layout.team(on: .right), .team2)
        XCTAssertEqual(layout.side(of: .team2), .right)
        layout.swap()
        XCTAssertEqual(layout.team(on: .left), .team2)
        XCTAssertEqual(layout.team(on: .right), .team1)
        XCTAssertEqual(layout.side(of: .team1), .right)
        XCTAssertEqual(layout.team(on: .left).side, .away)
        layout.swap()
        XCTAssertEqual(layout, CourtLayout())
    }

    func testSetPointPromptWording() throws {
        let prompt = try XCTUnwrap(SetPointPrompt(snapshot: makeSnapshot(home: 25, away: 22, pending: .home)))
        XCTAssertEqual(prompt.title, "Cascade wins set 1?")
        XCTAssertEqual(prompt.scoreLine, "25 – 22")
        XCTAssertEqual(prompt.detail, "That makes it 1–0 in sets.")
        XCTAssertEqual(prompt.confirmLabel, "End set")
        XCTAssertFalse(prompt.decidesMatch)

        let decider = try XCTUnwrap(SetPointPrompt(snapshot: makeSnapshot(home: 12, away: 15, set: 3, homeSets: 1, awaySets: 1, pending: .away)))
        XCTAssertEqual(decider.title, "Summit wins set 3?")
        XCTAssertEqual(decider.scoreLine, "15 – 12")
        XCTAssertEqual(decider.detail, "That makes it 2–1 in sets and ends the match.")
        XCTAssertEqual(decider.confirmLabel, "End match")
        XCTAssertTrue(decider.decidesMatch)

        XCTAssertNil(SetPointPrompt(snapshot: makeSnapshot(home: 24, away: 22)))
        XCTAssertNil(SetPointPrompt(snapshot: makeSnapshot(home: 25, away: 22, pending: .home, status: .ended)))
    }

    func testDecliningHidesThatSetPointUntilScoreMoves() {
        var flow = SetPointFlow()
        flow.observe(makeSnapshot(home: 24, away: 20))
        XCTAssertNil(flow.prompt)
        flow.observe(makeSnapshot(home: 25, away: 20, pending: .home))
        XCTAssertNotNil(flow.prompt)
        flow.decline()
        XCTAssertNil(flow.prompt)
        flow.observe(makeSnapshot(home: 25, away: 20, pending: .home)) // same score, e.g. a poll
        XCTAssertNil(flow.prompt)
        flow.observe(makeSnapshot(home: 26, away: 20, pending: .home)) // they kept playing
        XCTAssertEqual(flow.prompt?.scoreLine, "26 – 20")
        flow.decline()
        flow.observe(makeSnapshot(home: 25, away: 20, pending: .home)) // undo back to a declined score
        XCTAssertNotNil(flow.prompt, "a different set point than the one declined")
    }

    func testSetEndAsksToSwapUnlessMatchIsDecided() {
        var flow = SetPointFlow()
        flow.observe(makeSnapshot(home: 25, away: 20, pending: .home))
        XCTAssertFalse(flow.asksToSwap)
        let first = MatchSetResult(set: 1, home: 25, away: 20, winner: .home, overrideReason: nil)
        flow.observe(makeSnapshot(set: 2, homeSets: 1, completed: [first]))
        XCTAssertNil(flow.prompt)
        XCTAssertTrue(flow.asksToSwap)
        flow.answerSwap()
        XCTAssertFalse(flow.asksToSwap)

        let second = MatchSetResult(set: 2, home: 25, away: 23, winner: .home, overrideReason: nil)
        flow.observe(makeSnapshot(home: 25, away: 23, set: 2, homeSets: 2, completed: [first, second]))
        XCTAssertFalse(flow.asksToSwap, "no side switch once the match is decided")
    }

    func testUndoingASetEndClearsTheSwapQuestion() {
        var flow = SetPointFlow()
        let first = MatchSetResult(set: 1, home: 25, away: 20, winner: .home, overrideReason: nil)
        flow.observe(makeSnapshot(home: 25, away: 20, pending: .home))
        flow.observe(makeSnapshot(set: 2, homeSets: 1, completed: [first]))
        XCTAssertTrue(flow.asksToSwap)
        flow.observe(makeSnapshot(home: 25, away: 20, pending: .home))
        XCTAssertFalse(flow.asksToSwap)
        XCTAssertNotNil(flow.prompt)
    }

    func testFirstObservationNeverAsksToSwap() {
        var flow = SetPointFlow()
        let first = MatchSetResult(set: 1, home: 25, away: 20, winner: .home, overrideReason: nil)
        flow.observe(makeSnapshot(set: 2, homeSets: 1, completed: [first]))
        XCTAssertFalse(flow.asksToSwap)
    }

    func testMatchSummaryListsTeam1First() {
        let sets = [MatchSetResult(set: 1, home: 25, away: 21, winner: .home, overrideReason: nil),
                    MatchSetResult(set: 2, home: 19, away: 25, winner: .away, overrideReason: nil)]
        XCTAssertEqual(MatchSummary.setScores(makeSnapshot(completed: sets)), "25–21, 19–25")
    }

    func testMatchOverHeadlineShowsTheSetAMatchEndedEarlyIn() {
        let early = makeSnapshot(home: 3, away: 3, set: 1)
        let headline = MatchSummary.headline(early)
        XCTAssertEqual(headline.team1, 3)
        XCTAssertEqual(headline.team2, 3)
        XCTAssertEqual(headline.caption, "Set 1")
        let later = MatchSummary.headline(makeSnapshot(home: 10, away: 12, set: 2, homeSets: 1))
        XCTAssertEqual(later.team1, 10)
        XCTAssertEqual(later.caption, "Set 2 · sets 1–0")
    }

    func testWatchStateFollowsCourtSides() throws {
        var layout = CourtLayout()
        layout.swap()
        var flow = SetPointFlow()
        let snapshot = makeSnapshot(home: 25, away: 20, set: 2, homeSets: 1, pending: .home, bestOf: 5, canUndo: true)
        flow.observe(snapshot)
        let discarded = WatchRemote.DiscardedSummary(title: "Scored elsewhere", detail: "2 points", count: 2, scoredElsewhere: true)
        let state = WatchRemote.State(snapshot: snapshot, layout: layout, flow: flow, stream: nil, canScore: true,
                                      busy: true, note: "Offline · 3 to sync", connection: .offline, queuedCount: 3,
                                      discarded: discarded)
        XCTAssertEqual(state.left.slot, .team2)
        XCTAssertEqual(state.left.shortName, "SUMMIT")
        XCTAssertEqual(state.right.points, 25)
        XCTAssertEqual(state.setsToWin, 3)
        XCTAssertEqual(state.team(for: .team1).shortName, "CASCADE")
        XCTAssertEqual(state.team(for: .team2).shortName, "SUMMIT")
        XCTAssertEqual(state.header, "SET 2 · 0–1")
        XCTAssertEqual(state.prompt?.title, "Cascade wins set 2?")
        XCTAssertEqual(state.prompt?.winner, .team1)
        XCTAssertEqual(state.prompt?.set, 2)
        XCTAssertEqual(state.prompt?.winnerPoints, 25)
        XCTAssertEqual(state.prompt?.loserPoints, 20)
        XCTAssertEqual(state.prompt?.decidesMatch, false)
        XCTAssertTrue(state.canUndo)
        XCTAssertFalse(state.isLive)
        XCTAssertNil(state.streamHealth)
        XCTAssertEqual(state.connection, .offline)
        XCTAssertEqual(state.queuedCount, 3)
        XCTAssertEqual(state.discarded, discarded)

        let message = try WatchRemote.message(WatchRemote.Envelope(state: state, sentAt: 1))
        let decoded = try XCTUnwrap(WatchRemote.decode(WatchRemote.Envelope.self, from: message))
        XCTAssertEqual(decoded.state, state)
        XCTAssertTrue(decoded.hasDay)
    }

    func testWatchEnvelopeCarriesStreamInfoAndScheduleBetweenMatches() throws {
        let health = StreamHealth(status: .good, rung: .p1080, backlogMs: 120, updatedAt: nil)
        let camera = TeamCamera(deviceId: "cam1", deviceName: "Bench iPhone", epoch: 1, lastSeenAt: nil)
        let stream = TeamStreamView(id: "s1", state: .live, startedAt: nil, endsAt: nil, endingSoon: false,
                                    onAirMatchId: nil, nextMatchId: "m1", showCameraBetweenMatches: false,
                                    camera: camera, health: health, youtube: nil, posterURL: nil)
        let scheduled = Date(timeIntervalSince1970: 1_765_040_100)
        let upcoming = MatchSnapshot(
            id: "m1", createdAt: "2026-12-07T08:00:00.000Z", revision: 0,
            teams: MatchTeams(home: MatchTeam(name: "Wildcats", shortName: "WILDCATS", color: "#2563eb"),
                              away: MatchTeam(name: "Mustangs", shortName: "MUSTANGS", color: "#dc2626")),
            rules: MatchRules(bestOf: 3, pointsToWin: 25, decidingPointsToWin: 15, winBy: 2, pointCap: nil),
            score: MatchScore(home: 0, away: 0, set: 1, homeSets: 0, awaySets: 0),
            completedSets: [], status: .upcoming, endReason: nil, canUndo: false,
            scorer: MatchScorer(deviceId: "phone", epoch: 1),
            scheduledAt: scheduled, order: 1, tournament: "Classic", court: "Ct 3")
        let active = makeSnapshot(home: 18, away: 15, set: 2, homeSets: 1, awaySets: 0)

        let streamInfo = WatchRemote.StreamInfo(stream: stream, canWatchCamera: true)
        XCTAssertTrue(streamInfo.isLive)
        XCTAssertEqual(streamInfo.health, .good)
        XCTAssertEqual(streamInfo.rung, .p1080)
        XCTAssertEqual(streamInfo.backlogMs, 120)
        XCTAssertEqual(streamInfo.cameraName, "Bench iPhone")
        XCTAssertTrue(streamInfo.canWatchCamera)

        let items = [WatchRemote.MatchItem(snapshot: upcoming, stream: stream),
                     WatchRemote.MatchItem(snapshot: active, stream: stream)]
        XCTAssertTrue(items[0].isNext)
        XCTAssertFalse(items[0].isOnAir)
        XCTAssertEqual(items[0].court, "Ct 3")
        XCTAssertEqual(items[0].scheduledAt, scheduled.timeIntervalSince1970)
        XCTAssertNil(items[0].set)
        XCTAssertEqual(items[1].set, 2)
        XCTAssertEqual(items[1].homeSets, 1)
        XCTAssertEqual(items[1].awaySets, 0)

        let envelope = WatchRemote.Envelope(state: nil, stream: streamInfo, matches: items, hasDay: true, sentAt: 42)
        let decoded = try XCTUnwrap(WatchRemote.decode(WatchRemote.Envelope.self, from: try WatchRemote.message(envelope)))
        XCTAssertEqual(decoded, envelope)
        XCTAssertEqual(decoded.payload, WatchRemote.Envelope(state: nil, stream: streamInfo, matches: items, hasDay: true, sentAt: 99).payload)

        let guestStream = WatchRemote.StreamInfo(stream: nil, canWatchCamera: false)
        XCTAssertEqual(guestStream.state, .off)
        XCTAssertFalse(guestStream.canWatchCamera)
        let idle = WatchRemote.Envelope(state: nil, stream: nil, matches: [], hasDay: false, sentAt: 100)
        XCTAssertFalse(try XCTUnwrap(WatchRemote.decode(WatchRemote.Envelope.self, from: try WatchRemote.message(idle))).hasDay)
    }

    func testWatchStateCarriesTheTeamStream() throws {
        let snapshot = makeSnapshot(home: 3, away: 1)
        let health = StreamHealth(status: .fair, rung: .p540, backlogMs: 600, updatedAt: nil)
        var stream = TeamStreamView(id: "s1", state: .live, startedAt: nil, endsAt: nil, endingSoon: false,
                                    onAirMatchId: "m1", nextMatchId: nil, showCameraBetweenMatches: false,
                                    camera: nil, health: health, youtube: nil, posterURL: nil)
        let live = WatchRemote.State(snapshot: snapshot, layout: CourtLayout(), flow: SetPointFlow(), stream: stream,
                                     canScore: true, busy: false, note: nil)
        XCTAssertTrue(live.isLive)
        XCTAssertEqual(live.streamHealth, .fair)
        XCTAssertEqual(live.setsToWin, 2)
        stream.state = .starting
        stream.health = nil
        let starting = WatchRemote.State(snapshot: snapshot, layout: CourtLayout(), flow: SetPointFlow(), stream: stream,
                                         canScore: true, busy: false, note: nil)
        XCTAssertFalse(starting.isLive)
        XCTAssertNil(starting.streamHealth)

        // A phone that predates stream health and setsToWin still reaches the Watch.
        var older = try XCTUnwrap(JSONSerialization.jsonObject(with: JSONEncoder().encode(live)) as? [String: Any])
        XCTAssertEqual(older["streamHealth"] as? String, "fair")
        older.removeValue(forKey: "streamHealth")
        older.removeValue(forKey: "setsToWin")
        let decoded = try JSONDecoder().decode(WatchRemote.State.self, from: JSONSerialization.data(withJSONObject: older))
        XCTAssertNil(decoded.streamHealth)
        XCTAssertEqual(decoded.setsToWin, 2)
        XCTAssertTrue(decoded.isLive)
    }

    func testWatchIntentsRoundTrip() throws {
        let intents: [WatchRemote.Intent] = [.hello, .point(.team1), .point(.team2), .undo, .swapSides,
                                             .confirmSetEnd, .declineSetEnd, .answerSwap(true), .answerSwap(false),
                                             .endSet, .endMatch, .watchCamera, .acknowledgeDiscarded,
                                             .startMatch("match-42"), .takeOver]
        for intent in intents {
            XCTAssertEqual(WatchRemote.decode(WatchRemote.Intent.self, from: try WatchRemote.message(intent)), intent)
        }
        XCTAssertNil(WatchRemote.decode(WatchRemote.Intent.self, from: [WatchRemote.messageKey: Data(#"{"type":"nuke"}"#.utf8)]))
        XCTAssertNil(WatchRemote.decode(WatchRemote.Intent.self, from: ["other": 1]))
    }
}
