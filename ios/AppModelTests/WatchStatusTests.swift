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

    func testUpdatingStatusShowsUntilLiveReplyOrPhoneAway() {
        let updating = WatchStatus(showsPhoneAway: false, showsLinkIssues: false, isUpdating: true)
        XCTAssertEqual(updating.footer(for: score, stream: nil), .updating)

        var degraded = score
        degraded.canScore = false
        degraded.streamHealth = .poor
        XCTAssertEqual(updating.footer(for: degraded, stream: nil), .updating)

        let away = WatchStatus(showsPhoneAway: true, showsLinkIssues: true, isUpdating: false)
        XCTAssertEqual(away.footer(for: score, stream: nil), .phoneAway)

        let live = WatchStatus(showsPhoneAway: false, showsLinkIssues: false, isUpdating: false)
        XCTAssertEqual(live.footer(for: score, stream: nil), .stream("Live"))
    }

    func testEnvelopeCacheRestoresLastKnownStateAndStripsHeldPointAck() throws {
        let suite = "live.scorebug.tests.watch-cache.\(UUID().uuidString)"
        let defaults = try XCTUnwrap(UserDefaults(suiteName: suite))
        defer { defaults.removePersistentDomain(forName: suite) }

        let cache = WatchEnvelopeCache(defaults: defaults, maxAge: 600)
        let savedAt = Date(timeIntervalSince1970: 1_765_000_000)
        XCTAssertNil(cache.load(now: savedAt))

        var envelope = WatchRemote.Envelope(
            state: score,
            stream: WatchRemote.StreamInfo(state: .live, health: .good, rung: .p1080, backlogMs: 120,
                                           cameraName: "Bench iPhone", canWatchCamera: true),
            matches: [],
            hasDay: true,
            sentAt: 1_765_000_000)
        envelope.heldPointAccepted = true

        cache.save(envelope, now: savedAt)
        let restored = try XCTUnwrap(cache.load(now: savedAt.addingTimeInterval(300)))
        XCTAssertEqual(restored.state, score)
        XCTAssertEqual(restored.stream, envelope.stream)
        XCTAssertTrue(restored.hasDay)
        XCTAssertNil(restored.heldPointAccepted, "Cached state must never carry a held-point acknowledgement")

        // Replacing with an idle/closed day clears the old score rather than resurrecting it.
        let closed = WatchRemote.Envelope(state: nil, stream: nil, matches: [], hasDay: false, sentAt: 1_765_000_400)
        cache.save(closed, now: savedAt.addingTimeInterval(400))
        let afterClose = try XCTUnwrap(cache.load(now: savedAt.addingTimeInterval(500)))
        XCTAssertNil(afterClose.state)
        XCTAssertFalse(afterClose.hasDay)

        // Expired cache falls back to the loading state instead of flashing old numbers.
        XCTAssertNil(cache.load(now: savedAt.addingTimeInterval(1_100)))
    }

    func testEnvelopeCacheIgnoresFutureVersion() throws {
        let suite = "live.scorebug.tests.watch-cache-version.\(UUID().uuidString)"
        let defaults = try XCTUnwrap(UserDefaults(suiteName: suite))
        defer { defaults.removePersistentDomain(forName: suite) }

        let cache = WatchEnvelopeCache(defaults: defaults)
        var future = score
        future.version = WatchRemote.version + 1
        let now = Date(timeIntervalSince1970: 1_765_000_000)
        cache.save(WatchRemote.Envelope(state: future, hasDay: true, sentAt: 1), now: now)
        XCTAssertNil(cache.load(now: now))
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
