import Foundation
import ScorebugCore

/// One opponent row in the compact match entry sheet: name, short name, color, and optional time.
/// Every row keeps a stable match `id` so retrying a partially failed batch never creates duplicates.
struct BatchMatchEntry: Identifiable, Equatable {
    let id: String
    var opponent: TeamDraft
    /// Only hour and minute are used; combined with the batch's shared `day` when saving.
    var time: Date?
}

/// Shared tournament-day settings plus one or more opponent entries.
/// Supports both pool-play batch entry (several matches ahead of time) and bracket/rankings play
/// (one match at a time) in the same compact flow.
struct MatchBatch: Equatable {
    var team1: TeamDraft
    /// Start of the calendar day shared by every timed match in this batch.
    var day: Date
    var court: String
    var tournament: String
    var format: MatchFormat
    var style: ScorebugStyle
    var entries: [BatchMatchEntry]

    static func initial(for team: Team, last: NewMatchDraft?, matches: [MatchSnapshot],
                        defaultRules: MatchRules?, now: Date = Date(), calendar: Calendar = .current,
                        newID: () -> String = { UUID().uuidString.lowercased() }) -> MatchBatch {
        let team1: TeamDraft
        if let last, last.team1.trimmedName == team.name {
            team1 = last.team1
        } else {
            team1 = TeamDraft(name: team.name, shortName: team.shortName, color: team.color.lowercased())
        }
        let latestTournament = matches.filter { $0.tournament != nil }.max { $0.createdAt < $1.createdAt }?.tournament ?? ""
        let latestCourt = matches.filter { $0.court != nil }.max { $0.createdAt < $1.createdAt }?.court ?? ""
        let format = defaultRules.map(MatchFormat.init(rules:)) ?? last?.format ?? .bestOf3
        let style = last?.style ?? .bar
        let color = nextOpponentColor(team1Color: team1.color, usedColors: [])
        return MatchBatch(
            team1: team1,
            day: calendar.startOfDay(for: now),
            court: latestCourt,
            tournament: latestTournament,
            format: format,
            style: style,
            entries: [BatchMatchEntry(id: newID(), opponent: TeamDraft(color: color), time: nil)]
        )
    }

    static func editing(_ match: MatchSnapshot, now: Date = Date(), calendar: Calendar = .current) -> MatchBatch {
        func draft(_ info: MatchTeam) -> TeamDraft {
            TeamDraft(name: info.name, shortName: info.shortName, color: info.color.lowercased())
        }
        return MatchBatch(
            team1: draft(match.teams.home),
            day: calendar.startOfDay(for: match.scheduledAt ?? now),
            court: match.court ?? "",
            tournament: match.tournament ?? "",
            format: MatchFormat(rules: match.rules),
            style: match.scorebugStyle,
            entries: [BatchMatchEntry(id: match.id, opponent: draft(match.teams.away), time: match.scheduledAt)]
        )
    }

    /// Appends another opponent row with a distinct color and a sensible next time (if the previous
    /// row was timed), returning its ID for focus/scrolling.
    @discardableResult
    mutating func addEntry(calendar: Calendar = .current,
                           newID: () -> String = { UUID().uuidString.lowercased() }) -> String {
        let color = Self.nextOpponentColor(team1Color: team1.color, usedColors: entries.map(\.opponent.color))
        let nextTime = Self.suggestedNextTime(entries: entries, on: day, calendar: calendar)
        let entry = BatchMatchEntry(id: newID(), opponent: TeamDraft(color: color), time: nextTime)
        entries.append(entry)
        return entry.id
    }

    /// Removes the entry with `id`, always keeping at least one row.
    mutating func removeEntry(id: String) {
        guard entries.count > 1 else { return }
        entries.removeAll { $0.id == id }
    }

    /// Drops entries that have already been saved on the server (leaving unsaved ones ready to retry).
    mutating func removeSaved(_ ids: Set<String>) {
        entries.removeAll { ids.contains($0.id) }
    }

    func draft(for entry: BatchMatchEntry) -> NewMatchDraft {
        NewMatchDraft(team1: team1, team2: entry.opponent, format: format, style: style)
    }

    func scheduledDrafts(calendar: Calendar = .current) -> [MatchDayModel.ScheduledDraft] {
        entries.map { entry in
            MatchDayModel.ScheduledDraft(
                id: entry.id,
                draft: draft(for: entry),
                scheduledAt: Self.combine(day: day, time: entry.time, calendar: calendar),
                court: court,
                tournament: tournament
            )
        }
    }

    var isValid: Bool { !entries.isEmpty && firstIssue == nil }

    var firstIssue: String? {
        for (index, entry) in entries.enumerated() {
            guard let issue = draft(for: entry).issues.first else { continue }
            let message = Self.friendlyMessage(for: issue)
            return entries.count > 1 ? "Match \(index + 1): \(message)" : message
        }
        return nil
    }

    private static func friendlyMessage(for issue: NewMatchIssue) -> String {
        switch issue {
        case .missingName(.team1): "Enter your team name in Details."
        case .missingName(.team2): "Enter an opponent name."
        case .invalidShortName(.team1): "Your team's short name must be 1–8 characters."
        case .invalidShortName(.team2): "Short name must be 1–8 characters."
        case .sameShortName: "Opponent short name must differ from your team's."
        case .invalidColor(.team1): "Pick a color for your team."
        case .invalidColor(.team2): "Pick a color for the opponent."
        }
    }

    /// Picks a contrasting palette swatch not matching `team1Color` and avoiding already-used colors.
    static func nextOpponentColor(team1Color: String, usedColors: [String]) -> String {
        let mine = team1Color.lowercased()
        let available = TeamPalette.swatches.map(\.hex).filter { $0 != mine }
        guard !available.isEmpty else { return TeamPalette.team2Default }
        let used = Set(usedColors.map { $0.lowercased() })
        if let unused = available.first(where: { !used.contains($0) }) {
            return unused
        }
        return available[usedColors.count % available.count]
    }

    /// Combines the shared `day` with `time`'s hour and minute.
    static func combine(day: Date, time: Date?, calendar: Calendar = .current) -> Date? {
        guard let time else { return nil }
        let clock = calendar.dateComponents([.hour, .minute], from: time)
        let start = calendar.startOfDay(for: day)
        return calendar.date(bySettingHour: clock.hour ?? 0, minute: clock.minute ?? 0, second: 0, of: start)
    }

    /// Default time when tapping "Add time": next `:00`/`:30` if `day` is today, else 9:00 AM.
    static func defaultTime(on day: Date, now: Date = Date(), calendar: Calendar = .current) -> Date {
        let start = calendar.startOfDay(for: day)
        if calendar.isDate(start, inSameDayAs: now) {
            let minute = calendar.component(.minute, from: now)
            let base = calendar.date(bySetting: .second, value: 0, of: now) ?? now
            let next = calendar.date(byAdding: .minute, value: minute < 30 ? 30 - minute : 60 - minute, to: base) ?? now
            if calendar.isDate(next, inSameDayAs: start) { return next }
            return calendar.date(bySettingHour: 23, minute: 30, second: 0, of: start) ?? start
        }
        return calendar.date(bySettingHour: 9, minute: 0, second: 0, of: start) ?? start
    }

    /// Suggests the next match's time in a batch: if the last entry has a time, advances by the gap
    /// between the last two timed entries (15 min…4 h) or defaults to +1 hour, staying on `day`.
    static func suggestedNextTime(entries: [BatchMatchEntry], on day: Date, calendar: Calendar = .current) -> Date? {
        guard let lastRaw = entries.last?.time,
              let last = combine(day: day, time: lastRaw, calendar: calendar) else { return nil }
        var step: TimeInterval = 3600
        if entries.count >= 2,
           let prevRaw = entries[entries.count - 2].time,
           let prev = combine(day: day, time: prevRaw, calendar: calendar) {
            let delta = last.timeIntervalSince(prev)
            if delta >= 15 * 60, delta <= 4 * 3600 { step = delta }
        }
        let candidate = last.addingTimeInterval(step)
        let start = calendar.startOfDay(for: day)
        if calendar.isDate(candidate, inSameDayAs: start) { return candidate }
        return calendar.date(bySettingHour: 23, minute: 30, second: 0, of: start) ?? last
    }

    /// Day menu label: "Today", "Tomorrow", "Yesterday", or "Sat, Dec 14".
    static func dayLabel(_ day: Date, now: Date = Date(), calendar: Calendar = .current) -> String {
        let todayStart = calendar.startOfDay(for: now)
        let target = calendar.startOfDay(for: day)
        switch calendar.dateComponents([.day], from: todayStart, to: target).day {
        case 0: return "Today"
        case 1: return "Tomorrow"
        case -1: return "Yesterday"
        default: return target.formatted(.dateTime.weekday(.abbreviated).month(.abbreviated).day())
        }
    }

    /// Seven quick-pick days starting today (Today, Tomorrow, and the next 5 days).
    static func quickDays(from now: Date = Date(), calendar: Calendar = .current) -> [Date] {
        let start = calendar.startOfDay(for: now)
        return (0..<7).compactMap { calendar.date(byAdding: .day, value: $0, to: start) }
    }
}
