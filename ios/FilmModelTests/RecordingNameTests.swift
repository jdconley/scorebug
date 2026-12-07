import XCTest

final class RecordingNameTests: XCTestCase {
    private let start = ISO8601DateFormatter().date(from: "2026-12-06T16:55:02Z")!
    private let la = TimeZone(identifier: "America/Los_Angeles")!

    func testNameUsesLocalStartTimeAndTitle() {
        XCTAssertEqual(RecordingName.fileName(startedAt: start, title: "Eagles vs Hawks", timeZone: la),
                       "2026-12-06 0855 Eagles vs Hawks.mp4")
        XCTAssertEqual(RecordingName.fileName(startedAt: start, title: nil, timeZone: la),
                       "2026-12-06 0855 Scorebug.mp4")
    }

    func testUnsafeTitlesBecomeSafeFileNames() {
        XCTAssertEqual(RecordingName.fileName(startedAt: start, title: "A/B: 14s  vs\nC", timeZone: la),
                       "2026-12-06 0855 A-B- 14s vs C.mp4")
        XCTAssertEqual(RecordingName.fileName(startedAt: start, title: "   ", timeZone: la), "2026-12-06 0855 Scorebug.mp4")
        XCTAssertEqual(RecordingName.fileName(startedAt: start, title: "🏐 Eagles vs Hawks", timeZone: la),
                       "2026-12-06 0855 🏐 Eagles vs Hawks.mp4")
        let long = RecordingName.fileName(startedAt: start, title: String(repeating: "x", count: 200), timeZone: la)
        XCTAssertEqual(long.count, 120 + ".mp4".count)
    }

    func testRecapTitleNamesBothTeams() throws {
        let json = #"""
        {"team1":{"name":"Eagles","shortName":"EGL","color":"#000","sets":2,"score":2},
         "team2":{"name":"Hawks","shortName":"HWK","color":"#fff","sets":1,"score":1},
         "setScores":"","final":true,"date":0}
        """#
        let recap = try JSONDecoder().decode(MatchRecap.self, from: Data(json.utf8))
        XCTAssertEqual(recap.recordingTitle, "Eagles vs Hawks")
    }
}
