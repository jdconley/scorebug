import Foundation
import ScorebugCore

/// Each team's day as this phone last showed it, so a relaunch without a connection still shows
/// the schedule and can score it: `<directory>/schedule-<teamId>.json`.
struct ScheduleCache {
    static let prefix = "schedule-"

    struct Day: Codable, Equatable {
        var matches: [MatchSnapshot]
        var stream: TeamStreamView?
        var defaultRules: MatchRules?
        /// The server's clock minus this phone's when the schedule was read, so commands made
        /// offline after a relaunch are stamped in server time.
        var serverOffset: TimeInterval?
    }

    let directory: URL

    func load(teamId: String) -> Day? {
        guard let data = try? Data(contentsOf: url(for: teamId)) else { return nil }
        return try? JSONDecoder().decode(Day.self, from: data)
    }

    func save(_ day: Day, teamId: String) {
        guard let data = try? JSONEncoder().encode(day) else { return }
        try? FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
        try? data.write(to: url(for: teamId), options: .atomic)
    }

    func url(for teamId: String) -> URL { MatchOutbox.file(Self.prefix, teamId, in: directory) }
}
