import ScorebugCore
import XCTest

final class WatchStatusTests: XCTestCase {
    private let start = ContinuousClock.now
    private let status = WatchStatus(showsPhoneAway: false, showsLinkIssues: false)
    private var score = WatchRemote.State(
        matchId: "today", left: .init(slot: .team1, shortName: "A", color: "#111111", points: 9, sets: 1),
        right: .init(slot: .team2, shortName: "B", color: "#ffffff", points: 7, sets: 0),
        set: 2, isLive: true, streamHealth: .good, canScore: true, canUndo: true,
        ended: false, prompt: nil, asksToSwap: false, busy: false, note: nil)

    func testHeldPointIsConsumedOnlyOnceAfterReconnect() {
        var buffer = WatchPointBuffer()
        let first = WatchRemote.HeldPoint(team: .team1, score: score)
        buffer.hold(first, at: start)
        buffer.hold(.init(team: .team2, score: score), at: start + .seconds(1))
        XCTAssertEqual(buffer.take(reachable: false, at: start + .seconds(2)), .waiting)
        XCTAssertEqual(buffer.take(reachable: true, at: start + .seconds(3)), .send(first))
        XCTAssertNil(buffer.deadline)
        XCTAssertEqual(buffer.take(reachable: true, at: start + .seconds(4)), .waiting)
    }

    func testExpiredPointCannotLandOnTheNextWake() {
        for reachable in [true, false] {
            var buffer = WatchPointBuffer()
            buffer.hold(.init(team: .team2, score: score), at: start)
            XCTAssertEqual(buffer.take(reachable: reachable, at: start + .seconds(4)), .expired)
            XCTAssertEqual(buffer.take(reachable: true, at: start + .seconds(60)), .waiting)
        }
    }

    func testBriefSyncIsQuietAndPersistentTroubleDoesNotHideSignalLoss() {
        score.connection = .offline
        score.queuedCount = 2
        XCTAssertEqual(status.footer(for: score, stream: nil), .stream("Live"))
        let delayed = WatchStatus(showsPhoneAway: false, showsLinkIssues: true)
        XCTAssertEqual(delayed.footer(for: score, stream: nil), .warning("2 to sync"))
        let stream = WatchRemote.StreamInfo(state: .live, health: .offline, rung: nil, backlogMs: nil,
                                            cameraName: nil, canWatchCamera: true)
        XCTAssertEqual(delayed.footer(for: score, stream: stream), .noSignal)
        let away = WatchStatus(showsPhoneAway: true, showsLinkIssues: true)
        XCTAssertEqual(away.footer(for: score, stream: stream), .phoneAway)
        score.discarded = .init(title: "Check score", detail: "Point", count: 1, scoredElsewhere: true)
        XCTAssertEqual(status.footer(for: score, stream: nil), .discarded("Scored elsewhere"))
    }

    func testStreamFailureIsImmediateAndDistinctFromOffAndFair() {
        score.streamHealth = .fair
        XCTAssertEqual(status.footer(for: score, stream: nil), .stream("Live"))
        score.streamHealth = .poor
        XCTAssertEqual(status.footer(for: score, stream: nil), .warning("Poor stream"))
        score.streamHealth = .offline
        XCTAssertEqual(status.footer(for: score, stream: nil), .noSignal)
        score.isLive = false
        XCTAssertEqual(status.footer(for: score, stream: nil), .stream("Stream off"))
    }

    func testUnsentTapCanOnlyLandOnTheSameScorableBoard() {
        let point = WatchRemote.HeldPoint(team: .team2, score: score)
        var updated = score
        updated.queuedCount = 1
        XCTAssertTrue(point.matches(updated))
        XCTAssertFalse(point.matches(nil))
        for change: (inout WatchRemote.State) -> Void in [
            { $0.left.points += 1 }, { $0.right.points += 1 }, { $0.matchId = "next" },
            { $0.set += 1 }, { $0.canScore = false }, { $0.ended = true },
            { $0.asksToSwap = true }, { $0.left.slot = .team2 },
            { $0.prompt = .init(title: "Set?", scoreLine: "", confirmLabel: "End") }
        ] {
            var other = score
            change(&other)
            XCTAssertFalse(point.matches(other))
        }
    }
}
