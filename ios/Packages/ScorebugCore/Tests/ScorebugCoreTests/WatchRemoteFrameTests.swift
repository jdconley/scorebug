import Foundation
import XCTest
import ScorebugCore

final class WatchRemoteFrameTests: XCTestCase {
    func testAFrameRoundTrips() throws {
        let jpeg = Data((0..<2_000).map { UInt8($0 % 251) })
        let at = Date(timeIntervalSince1970: 1_765_000_000.25)
        let message = try XCTUnwrap(WatchRemote.frameMessage(jpeg: jpeg, capturedAt: at))
        XCTAssertEqual(message["frame"] as? Data, jpeg)
        XCTAssertEqual(message["frameAt"] as? Double, 1_765_000_000.25)
        let decoded = try XCTUnwrap(WatchRemote.decodeFrame(message))
        XCTAssertEqual(decoded.jpeg, jpeg)
        XCTAssertEqual(decoded.capturedAt, at)
    }

    func testAFrameOverTheLimitIsNotSent() {
        XCTAssertNotNil(WatchRemote.frameMessage(jpeg: Data(count: 60_000), capturedAt: Date()))
        XCTAssertNil(WatchRemote.frameMessage(jpeg: Data(count: 70_000), capturedAt: Date()))
    }

    func testDecodeRejectsMalformedFrames() {
        XCTAssertNil(WatchRemote.decodeFrame([:]))
        XCTAssertNil(WatchRemote.decodeFrame(["frame": Data([1]), "frameAt": "now"]))
        XCTAssertNil(WatchRemote.decodeFrame(["frame": Data(count: 70_000), "frameAt": 1.0]))
    }

    func testWatchCameraIntentRoundTrips() throws {
        let data = try JSONEncoder().encode(WatchRemote.Intent.watchCamera)
        XCTAssertEqual(try JSONSerialization.jsonObject(with: data) as? NSDictionary, ["type": "watchCamera"])
        XCTAssertEqual(try JSONDecoder().decode(WatchRemote.Intent.self, from: data), .watchCamera)
    }

    func testAcknowledgeDiscardedIntentRoundTrips() throws {
        let data = try JSONEncoder().encode(WatchRemote.Intent.acknowledgeDiscarded)
        XCTAssertEqual(try JSONSerialization.jsonObject(with: data) as? NSDictionary, ["type": "acknowledgeDiscarded"])
        XCTAssertEqual(try JSONDecoder().decode(WatchRemote.Intent.self, from: data), .acknowledgeDiscarded)
    }

    func testWatchStateCarriesOfflineFieldsAndDecodesLegacyPayloads() throws {
        let team1 = WatchRemote.Team(slot: .team1, shortName: "CASCADE", color: "#2563eb", points: 14, sets: 1)
        let team2 = WatchRemote.Team(slot: .team2, shortName: "RAINIER", color: "#0ea5e9", points: 11, sets: 0)
        let summary = WatchRemote.DiscardedSummary(title: "Scored on another device while you were offline",
                                                   detail: "CASCADE point ×2, Undo", count: 3, scoredElsewhere: true)
        let state = WatchRemote.State(matchId: "m1", left: team1, right: team2, set: 2, isLive: true,
                                      streamHealth: .good, canScore: true, canUndo: true, ended: false,
                                      prompt: nil, asksToSwap: false, busy: true, note: "Offline · 3 to sync",
                                      connection: .offline, queuedCount: 3, discarded: summary)
        let data = try JSONEncoder().encode(state)
        let decoded = try JSONDecoder().decode(WatchRemote.State.self, from: data)
        XCTAssertEqual(decoded, state)

        // Older Watch JSON without connection/queuedCount/discarded still decodes with defaults.
        var raw = try XCTUnwrap(JSONSerialization.jsonObject(with: data) as? [String: Any])
        raw.removeValue(forKey: "connection")
        raw.removeValue(forKey: "queuedCount")
        raw.removeValue(forKey: "discarded")
        let legacy = try JSONDecoder().decode(WatchRemote.State.self, from: JSONSerialization.data(withJSONObject: raw))
        XCTAssertEqual(legacy.connection, .online)
        XCTAssertEqual(legacy.queuedCount, 0)
        XCTAssertNil(legacy.discarded)
    }

    func testDiscardedOperationsSummaryCollapsesConsecutiveRuns() {
        let discarded = DiscardedOperations(
            reason: .scoredElsewhere,
            operations: [
                .awardPoint(side: .home),
                .awardPoint(side: .home),
                .undo,
                .endSet(winner: nil, overrideReason: nil),
                .awardPoint(side: .away),
            ]
        )
        XCTAssertEqual(discarded.headline, "Scored on another device while you were offline")
        XCTAssertEqual(discarded.summary(home: "CASCADE", away: "RAINIER"),
                       "CASCADE point ×2, Undo, End set, RAINIER point")
        XCTAssertEqual(discarded.summary(), "Home point ×2, Undo, End set, Away point")

        let rejected = DiscardedOperations(reason: .rejected(code: "match_ended"),
                                           operations: [.startMatch, .takeOver, .endMatch(reason: "Done")])
        XCTAssertEqual(rejected.headline, "Couldn't sync your offline changes")
        XCTAssertEqual(rejected.summary(), "Start match, Take over, End match")
    }
}
