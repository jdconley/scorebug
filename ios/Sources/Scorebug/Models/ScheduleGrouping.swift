import Foundation
import ScorebugCore

/// A single calendar day's matches on the Home schedule: Today first, then upcoming future days
/// chronologically, then past days (like Yesterday) most recent first.
struct ScheduleSection: Identifiable, Equatable {
    let id: String
    let day: Date
    let title: String
    let isToday: Bool
    var playing: [MatchSnapshot]
    var timed: [MatchSnapshot]
    var untimed: [MatchSnapshot]
    var ended: [MatchSnapshot]

    var isEmpty: Bool { playing.isEmpty && timed.isEmpty && untimed.isEmpty && ended.isEmpty }
}

enum ScheduleGrouping {
    /// Groups `matches` honestly by calendar day so matches from yesterday or tomorrow are never
    /// shown under "Today".
    ///
    /// - Active (`playing`) and untimed upcoming matches belong to Today.
    /// - Timed upcoming matches belong to their `scheduledAt` day.
    /// - Ended matches belong to their `endedAt` day (falling back to `startedAt`, `scheduledAt`,
    ///   or `createdAt`).
    /// - When there are no active or upcoming matches at all (e.g. an empty schedule, or the morning
    ///   after a tournament day when only yesterday's ended matches remain), an empty Today section
    ///   leads the list so adding today's matches stays front and center.
    static func sections(for matches: [MatchSnapshot], onAirId: String?,
                         now: Date = Date(), calendar: Calendar = .current) -> [ScheduleSection] {
        let todayStart = calendar.startOfDay(for: now)

        let active = matches.filter { $0.status == .active }
        let playing = active.filter { $0.id == onAirId } + active.filter { $0.id != onAirId }
        let upcoming = matches.filter { $0.status == .upcoming }
        let untimed = upcoming.filter { $0.scheduledAt == nil }

        var timedByDay: [Date: [MatchSnapshot]] = [:]
        for match in upcoming {
            guard let scheduledAt = match.scheduledAt else { continue }
            let day = calendar.startOfDay(for: scheduledAt)
            timedByDay[day, default: []].append(match)
        }

        var endedByDay: [Date: [MatchSnapshot]] = [:]
        for match in matches where match.status == .ended {
            let reference = match.endedAt ?? match.startedAt ?? match.scheduledAt
                ?? parseISO8601(match.createdAt) ?? now
            let day = calendar.startOfDay(for: reference)
            endedByDay[day, default: []].append(match)
        }

        let todayTimed = timedByDay.removeValue(forKey: todayStart) ?? []
        let todayEnded = endedByDay.removeValue(forKey: todayStart) ?? []
        let todaySection = ScheduleSection(
            id: "today",
            day: todayStart,
            title: "Today",
            isToday: true,
            playing: playing,
            timed: todayTimed,
            untimed: untimed,
            ended: todayEnded
        )

        let otherDays = Set(timedByDay.keys).union(endedByDay.keys)
        let futureDays = otherDays.filter { $0 > todayStart }.sorted(by: <)
        let pastDays = otherDays.filter { $0 < todayStart }.sorted(by: >)

        var result: [ScheduleSection] = []
        let hasAnyNonEnded = !playing.isEmpty || !upcoming.isEmpty
        if !todaySection.isEmpty || !hasAnyNonEnded {
            result.append(todaySection)
        }

        for day in futureDays {
            result.append(ScheduleSection(
                id: sectionID(for: day, calendar: calendar),
                day: day,
                title: title(for: day, now: now, calendar: calendar),
                isToday: false,
                playing: [],
                timed: timedByDay[day] ?? [],
                untimed: [],
                ended: endedByDay[day] ?? []
            ))
        }

        for day in pastDays {
            result.append(ScheduleSection(
                id: sectionID(for: day, calendar: calendar),
                day: day,
                title: title(for: day, now: now, calendar: calendar),
                isToday: false,
                playing: [],
                timed: timedByDay[day] ?? [],
                untimed: [],
                ended: endedByDay[day] ?? []
            ))
        }

        return result
    }

    /// "Today", "Tomorrow", "Yesterday", or "Saturday, Dec 14".
    static func title(for day: Date, now: Date = Date(), calendar: Calendar = .current) -> String {
        let todayStart = calendar.startOfDay(for: now)
        let target = calendar.startOfDay(for: day)
        let offset = calendar.dateComponents([.day], from: todayStart, to: target).day
        switch offset {
        case 0: return "Today"
        case 1: return "Tomorrow"
        case -1: return "Yesterday"
        default: return target.formatted(.dateTime.weekday(.wide).month(.abbreviated).day())
        }
    }

    private static func sectionID(for day: Date, calendar: Calendar) -> String {
        let comps = calendar.dateComponents([.year, .month, .day], from: day)
        return String(format: "day-%04d-%02d-%02d", comps.year ?? 0, comps.month ?? 0, comps.day ?? 0)
    }

    private static func parseISO8601(_ value: String) -> Date? {
        let formatter = ISO8601DateFormatter()
        formatter.formatOptions = [.withInternetDateTime, .withFractionalSeconds]
        if let date = formatter.date(from: value) { return date }
        formatter.formatOptions = [.withInternetDateTime]
        return formatter.date(from: value)
    }
}
