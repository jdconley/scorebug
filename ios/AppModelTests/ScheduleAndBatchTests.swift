import Foundation
import ScorebugCore
import XCTest

final class ScheduleGroupingTests: XCTestCase {
    private var calendar: Calendar {
        var cal = Calendar(identifier: .gregorian)
        cal.timeZone = TimeZone(secondsFromGMT: 0)!
        return cal
    }

    private func date(_ year: Int, _ month: Int, _ day: Int, _ hour: Int, _ minute: Int = 0) -> Date {
        calendar.date(from: DateComponents(timeZone: calendar.timeZone, year: year, month: month, day: day, hour: hour, minute: minute))!
    }

    func testEmptyScheduleStartsWithEmptyTodaySection() {
        let now = date(2026, 12, 13, 8, 30)
        let sections = ScheduleGrouping.sections(for: [], onAirId: nil, now: now, calendar: calendar)
        XCTAssertEqual(sections.count, 1)
        XCTAssertEqual(sections[0].title, "Today")
        XCTAssertTrue(sections[0].isToday)
        XCTAssertTrue(sections[0].isEmpty)
    }

    func testOnlyYesterdayEndedMatchesAreNotShownUnderToday() {
        let now = date(2026, 12, 13, 8, 30)
        var y1 = makeSnapshot(id: "y1", status: .ended, teams: ("Cascade", "Summit"))
        y1.endedAt = date(2026, 12, 12, 17, 0)
        var y2 = makeSnapshot(id: "y2", status: .ended, teams: ("Cascade", "Hawks"))
        y2.endedAt = date(2026, 12, 12, 15, 0)

        let sections = ScheduleGrouping.sections(for: [y1, y2], onAirId: nil, now: now, calendar: calendar)
        XCTAssertEqual(sections.map(\.title), ["Today", "Yesterday"])
        XCTAssertTrue(sections[0].isEmpty, "Today shows empty prompt rather than claiming yesterday's matches")
        XCTAssertEqual(sections[1].ended.map(\.id), ["y1", "y2"])
    }

    func testTodayAndYesterdayMatchesSeparateCleanly() {
        let now = date(2026, 12, 13, 11, 0)
        let activeA = makeSnapshot(id: "a1", status: .active)
        let activeOnAir = makeSnapshot(id: "a2", status: .active)
        let todayTimed = makeSnapshot(id: "t1", status: .upcoming, scheduledAt: date(2026, 12, 13, 13, 0))
        let untimed = makeSnapshot(id: "u1", status: .upcoming, scheduledAt: nil)
        var todayEnded = makeSnapshot(id: "e1", status: .ended)
        todayEnded.endedAt = date(2026, 12, 13, 9, 45)
        var yesterdayEnded = makeSnapshot(id: "y1", status: .ended)
        yesterdayEnded.endedAt = date(2026, 12, 12, 16, 30)

        let sections = ScheduleGrouping.sections(
            for: [activeA, activeOnAir, todayTimed, untimed, todayEnded, yesterdayEnded],
            onAirId: "a2",
            now: now,
            calendar: calendar
        )
        XCTAssertEqual(sections.map(\.title), ["Today", "Yesterday"])
        XCTAssertEqual(sections[0].playing.map(\.id), ["a2", "a1"], "on-air match leads playing")
        XCTAssertEqual(sections[0].timed.map(\.id), ["t1"])
        XCTAssertEqual(sections[0].untimed.map(\.id), ["u1"])
        XCTAssertEqual(sections[0].ended.map(\.id), ["e1"])
        XCTAssertEqual(sections[1].ended.map(\.id), ["y1"])
    }

    func testOnlyTomorrowMatchesOmitEmptyTodaySection() {
        let now = date(2026, 12, 12, 20, 0)
        let tom1 = makeSnapshot(id: "m1", status: .upcoming, scheduledAt: date(2026, 12, 13, 8, 0))
        let tom2 = makeSnapshot(id: "m2", status: .upcoming, scheduledAt: date(2026, 12, 13, 10, 0))

        let sections = ScheduleGrouping.sections(for: [tom1, tom2], onAirId: nil, now: now, calendar: calendar)
        XCTAssertEqual(sections.map(\.title), ["Tomorrow"])
        XCTAssertFalse(sections[0].isToday)
        XCTAssertEqual(sections[0].timed.map(\.id), ["m1", "m2"])
    }

    func testOrdersTodayThenFutureAscendingThenPastDescending() {
        let now = date(2026, 12, 13, 10, 0)
        let today = makeSnapshot(id: "t1", status: .upcoming, scheduledAt: date(2026, 12, 13, 12, 0))
        let tomorrow = makeSnapshot(id: "f1", status: .upcoming, scheduledAt: date(2026, 12, 14, 9, 0))
        let later = makeSnapshot(id: "f2", status: .upcoming, scheduledAt: date(2026, 12, 15, 9, 0))
        let unplayedYesterday = makeSnapshot(id: "p1", status: .upcoming, scheduledAt: date(2026, 12, 12, 14, 0))
        var twoDaysAgo = makeSnapshot(id: "p2", status: .ended)
        twoDaysAgo.endedAt = date(2026, 12, 11, 18, 0)

        let sections = ScheduleGrouping.sections(
            for: [later, unplayedYesterday, today, twoDaysAgo, tomorrow],
            onAirId: nil,
            now: now,
            calendar: calendar
        )
        XCTAssertEqual(sections.count, 5)
        XCTAssertEqual(sections[0].title, "Today")
        XCTAssertEqual(sections[1].title, "Tomorrow")
        XCTAssertEqual(sections[2].timed.map(\.id), ["f2"])
        XCTAssertEqual(sections[3].title, "Yesterday")
        XCTAssertEqual(sections[3].timed.map(\.id), ["p1"])
        XCTAssertEqual(sections[4].ended.map(\.id), ["p2"])
    }
}

final class MatchBatchDraftTests: XCTestCase {
    private let team = Team(id: "t1", name: "Cascade 14 Black", shortName: "CASCADE", color: "#2563EB", slug: "cascade")
    private var calendar: Calendar {
        var cal = Calendar(identifier: .gregorian)
        cal.timeZone = TimeZone(secondsFromGMT: 0)!
        return cal
    }

    private func date(_ year: Int, _ month: Int, _ day: Int, _ hour: Int, _ minute: Int = 0) -> Date {
        calendar.date(from: DateComponents(timeZone: calendar.timeZone, year: year, month: month, day: day, hour: hour, minute: minute))!
    }

    func testInitialBatchPrefillsSharedDayContextAndBlankOpponent() {
        var older = makeSnapshot(id: "m1", status: .ended)
        older.createdAt = "2026-12-12T08:00:00.000Z"
        older.tournament = "Old Cup"
        older.court = "Court 1"
        var latest = makeSnapshot(id: "m2", status: .upcoming)
        latest.createdAt = "2026-12-12T09:00:00.000Z"
        latest.tournament = "Spring Classic"
        latest.court = "Court 4"

        let batch = MatchBatch.initial(
            for: team,
            last: NewMatchDraft(format: .bestOf3, style: .lowerThird),
            matches: [older, latest],
            defaultRules: MatchFormat.bestOf5.rules,
            now: date(2026, 12, 12, 10, 15),
            calendar: calendar,
            newID: { "id-1" }
        )
        XCTAssertEqual(batch.team1.name, "Cascade 14 Black")
        XCTAssertEqual(batch.team1.shortName, "CASCADE")
        XCTAssertEqual(batch.team1.color, "#2563eb")
        XCTAssertEqual(batch.court, "Court 4")
        XCTAssertEqual(batch.tournament, "Spring Classic")
        XCTAssertEqual(batch.format, .bestOf5)
        XCTAssertEqual(batch.style, .lowerThird)
        XCTAssertEqual(batch.entries.count, 1)
        XCTAssertEqual(batch.entries[0].opponent.name, "")
        XCTAssertNotEqual(batch.entries[0].opponent.color, "#2563eb")
        XCTAssertNil(batch.entries[0].time)
        XCTAssertFalse(batch.isValid)
    }

    func testAddingEntriesCyclesColorsAndStepsTimesIntelligently() {
        let day = date(2026, 12, 13, 0, 0)
        var ids = ["e1", "e2", "e3", "e4"]
        var batch = MatchBatch.initial(
            for: team, last: nil, matches: [], defaultRules: nil,
            now: day, calendar: calendar, newID: { ids.removeFirst() }
        )
        batch.entries[0].opponent.setName("Summit 14 Red")
        batch.entries[0].time = date(2026, 12, 13, 8, 0)

        // Second match defaults to +1 hour and a distinct color.
        batch.addEntry(calendar: calendar, newID: { ids.removeFirst() })
        XCTAssertEqual(batch.entries[1].time, date(2026, 12, 13, 9, 0))
        XCTAssertNotEqual(batch.entries[1].opponent.color, batch.team1.color)
        XCTAssertNotEqual(batch.entries[1].opponent.color, batch.entries[0].opponent.color)

        // Adjust second match to 10:00 AM (+2h gap); third match infers 12:00 PM (+2h).
        batch.entries[1].opponent.setName("Rainier 14 Blue")
        batch.entries[1].time = date(2026, 12, 13, 10, 0)
        batch.addEntry(calendar: calendar, newID: { ids.removeFirst() })
        XCTAssertEqual(batch.entries[2].time, date(2026, 12, 13, 12, 0))
        XCTAssertFalse([batch.team1.color, batch.entries[0].opponent.color, batch.entries[1].opponent.color]
            .contains(batch.entries[2].opponent.color))

        // Untimed last entry produces an untimed next entry.
        batch.entries[2].time = nil
        batch.addEntry(calendar: calendar, newID: { ids.removeFirst() })
        XCTAssertNil(batch.entries[3].time)
    }

    func testSharedDayCombinesWithEachMatchClockTime() {
        let today = date(2026, 12, 12, 21, 15)
        let tomorrow = date(2026, 12, 13, 0, 0)
        var batch = MatchBatch.initial(
            for: team, last: nil, matches: [], defaultRules: nil,
            now: today, calendar: calendar, newID: { "m1" }
        )
        batch.day = tomorrow
        batch.entries[0].opponent.setName("Olympic 14 Gold")
        batch.entries[0].time = date(2026, 12, 12, 9, 30)

        let scheduled = batch.scheduledDrafts(calendar: calendar)
        XCTAssertEqual(scheduled.count, 1)
        XCTAssertEqual(scheduled[0].scheduledAt, date(2026, 12, 13, 9, 30))
        XCTAssertEqual(MatchBatch.defaultTime(on: tomorrow, now: today, calendar: calendar), date(2026, 12, 13, 9, 0))
        XCTAssertEqual(MatchBatch.defaultTime(on: today, now: today, calendar: calendar), date(2026, 12, 12, 21, 30))
    }

    func testValidationLabelsWhichBatchEntryHasAnIssue() {
        var ids = ["m1", "m2"]
        var batch = MatchBatch.initial(
            for: team, last: nil, matches: [], defaultRules: nil,
            now: date(2026, 12, 12, 9, 0), calendar: calendar, newID: { ids.removeFirst() }
        )
        XCTAssertEqual(batch.firstIssue, "Enter an opponent name.")

        batch.entries[0].opponent.setName("Summit 14 Red")
        XCTAssertTrue(batch.isValid)

        batch.addEntry(calendar: calendar, newID: { ids.removeFirst() })
        XCTAssertEqual(batch.firstIssue, "Match 2: Enter an opponent name.")

        batch.entries[1].opponent.setName("Cascade 14 White") // derives CASCADE, collides with team1
        XCTAssertEqual(batch.firstIssue, "Match 2: Opponent short name must differ from your team's.")

        batch.entries[1].opponent.setShortName("CASCW")
        XCTAssertTrue(batch.isValid)
    }
}

@MainActor final class MatchDayBatchSaveTests: XCTestCase {
    private var server: FakeScorebugServer!
    private var outboxDirectory: URL!
    private var outbox: MatchOutbox!
    private let owner = TeamAccess(endpoint: "https://scorebug.live", token: "session", teamId: "t1", deviceId: "d1")
    private let team = Team(id: "t1", name: "Cascade 14 Black", shortName: "CASCADE", color: "#2563EB", slug: "cascade")

    override func setUp() async throws {
        server = FakeScorebugServer()
        outboxDirectory = FileManager.default.temporaryDirectory.appendingPathComponent("batch-\(UUID().uuidString)", isDirectory: true)
        outbox = MatchOutbox(directory: outboxDirectory)
        await server.signedIn("jd@example.com", token: "session", team: "t1", role: .owner)
    }

    override func tearDown() async throws {
        try? FileManager.default.removeItem(at: outboxDirectory)
    }

    func testSaveBatchCreatesAllMatchesInOrderWithSharedTournamentSettings() async throws {
        let server = server!
        let day = MatchDayModel(
            source: .team(owner, teamName: team.name, role: .owner),
            clientFactory: { MatchHTTPClient(endpoint: $0, transport: { try await server.respond($0) }) },
            outbox: outbox,
            boards: false
        )
        await day.refresh()

        var ids = ["b1", "b2", "b3"]
        var batch = MatchBatch.initial(for: team, last: nil, matches: [], defaultRules: nil, newID: { ids.removeFirst() })
        batch.court = "Court 4"
        batch.tournament = "Spring Classic"
        batch.entries[0].opponent.setName("Summit 14 Red")
        batch.addEntry(newID: { ids.removeFirst() })
        batch.entries[1].opponent.setName("Rainier 14 Blue")
        batch.addEntry(newID: { ids.removeFirst() })
        batch.entries[2].opponent.setName("Olympic 14 Gold")

        let saved = await day.saveBatch(batch.scheduledDrafts())
        XCTAssertEqual(saved, ["b1", "b2", "b3"])
        XCTAssertNil(day.problem)
        XCTAssertEqual(day.matches.map(\.id), ["b1", "b2", "b3"])
        XCTAssertTrue(day.matches.allSatisfy { $0.court == "Court 4" && $0.tournament == "Spring Classic" })
    }

    func testSaveBatchPartialFailureReturnsSavedIDsSoRetryIsIdempotent() async throws {
        let server = server!
        let failSecond = FlagBox(true)
        let day = MatchDayModel(
            source: .team(owner, teamName: team.name, role: .owner),
            clientFactory: {
                MatchHTTPClient(endpoint: $0, transport: { request in
                    if request.httpMethod == "POST",
                       request.url?.path == "/v1/teams/t1/matches",
                       let body = request.httpBody,
                       let json = try? JSONSerialization.jsonObject(with: body) as? [String: Any],
                       json["id"] as? String == "b2",
                       failSecond.take() {
                        throw URLError(.networkConnectionLost)
                    }
                    return try await server.respond(request)
                })
            },
            outbox: outbox,
            boards: false
        )
        await day.refresh()

        var ids = ["b1", "b2", "b3"]
        var batch = MatchBatch.initial(for: team, last: nil, matches: [], defaultRules: nil, newID: { ids.removeFirst() })
        batch.entries[0].opponent.setName("Summit")
        batch.addEntry(newID: { ids.removeFirst() })
        batch.entries[1].opponent.setName("Rainier")
        batch.addEntry(newID: { ids.removeFirst() })
        batch.entries[2].opponent.setName("Olympic")

        let firstSaved = await day.saveBatch(batch.scheduledDrafts())
        XCTAssertEqual(firstSaved, ["b1"])
        XCTAssertNotNil(day.problem)
        XCTAssertEqual(day.matches.map(\.id), ["b1"])

        batch.removeSaved(firstSaved)
        XCTAssertEqual(batch.entries.map(\.id), ["b2", "b3"])

        let retrySaved = await day.saveBatch(batch.scheduledDrafts())
        XCTAssertEqual(retrySaved, ["b2", "b3"])
        XCTAssertNil(day.problem)
        XCTAssertEqual(day.matches.map(\.id), ["b1", "b2", "b3"])
    }
}

private final class FlagBox: @unchecked Sendable {
    private let lock = NSLock()
    private var value: Bool
    init(_ value: Bool) { self.value = value }
    func take() -> Bool {
        lock.lock()
        defer { lock.unlock() }
        let current = value
        value = false
        return current
    }
}
