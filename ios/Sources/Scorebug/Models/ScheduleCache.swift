import Foundation
import os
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
    private static let log = Logger(subsystem: "live.scorebug", category: "schedule-cache")

    /// The cached day, or nil when there is none or it can't be read (logged; the next save replaces it).
    func load(teamId: String) -> Day? {
        do {
            guard let data = try AtomicFile.read(url(for: teamId)) else { return nil }
            return try JSONDecoder().decode(Day.self, from: data)
        } catch {
            Self.log.error("Couldn't read the cached schedule: \(String(describing: error), privacy: .public)")
            return nil
        }
    }

    /// Replaces the cached day atomically in a private (0600) file. A failure is logged: the app
    /// keeps working, it just can't show this day after an offline relaunch.
    func save(_ day: Day, teamId: String) {
        do {
            try AtomicFile.write(try JSONEncoder().encode(day), to: url(for: teamId))
        } catch {
            Self.log.error("Couldn't cache the schedule: \(String(describing: error), privacy: .public)")
        }
    }

    func url(for teamId: String) -> URL { MatchOutbox.file(Self.prefix, teamId, in: directory) }
}
