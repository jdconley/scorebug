import ScorebugCore
import SwiftUI

/// Dims a match card while pressed.
struct MatchRowButtonStyle: ButtonStyle {
    func makeBody(configuration: Configuration) -> some View {
        configuration.label.opacity(configuration.isPressed ? 0.75 : 1)
    }
}

/// One match: when (or whether it's on air), the two teams with their score, and where.
struct MatchRow: View {
    enum Place { case onAir, next, playing, upcoming, ended }
    let match: MatchSnapshot
    let place: Place

    var body: some View {
        HStack(alignment: .center, spacing: 12) {
            lead.frame(width: 66, alignment: .leading)
            VStack(alignment: .leading, spacing: 4) {
                line(.team1)
                line(.team2)
                if let detail = Self.detail(match) {
                    Text(detail).font(.footnote).foregroundStyle(Theme.secondary).lineLimit(1)
                        .padding(.top, 2)
                }
            }
            if place != .ended {
                Image(systemName: "chevron.right").font(.footnote.weight(.semibold)).foregroundStyle(Theme.secondary)
                    .accessibilityHidden(true)
            }
        }
        .padding(.horizontal, 14).padding(.vertical, 12)
        .background(place == .ended ? Theme.ground : Theme.surface, in: RoundedRectangle(cornerRadius: 16, style: .continuous))
        .overlay {
            let stroke: Color? = switch place {
            case .onAir: Theme.live.opacity(0.7)
            case .ended: Theme.line
            default: nil
            }
            if let stroke { RoundedRectangle(cornerRadius: 16, style: .continuous).stroke(stroke, lineWidth: 1.5) }
        }
        .contentShape(RoundedRectangle(cornerRadius: 16, style: .continuous))
    }

    // MARK: Lead column

    @ViewBuilder private var lead: some View {
        VStack(alignment: .leading, spacing: 4) {
            switch place {
            case .onAir:
                Tag(text: "ON AIR", foreground: .white, background: Theme.live)
                Text("Set \(match.score.set)").font(.footnote.weight(.medium)).foregroundStyle(Theme.muted)
            case .playing:
                Tag(text: "PLAYING", foreground: Theme.text, background: Theme.raised)
                Text("Set \(match.score.set)").font(.footnote.weight(.medium)).foregroundStyle(Theme.muted)
            case .next:
                Tag(text: "NEXT", foreground: Theme.ground, background: Theme.text)
                if match.status == .active {
                    Text("Set \(match.score.set)").font(.footnote.weight(.medium)).foregroundStyle(Theme.muted)
                } else {
                    when
                }
            case .upcoming:
                when
            case .ended:
                Tag(text: SetPointFlow.isDecided(match) ? "FINAL" : "ENDED", foreground: Theme.secondary, background: Theme.surface)
            }
        }
    }

    /// The match's time in the scorebug face (a weekday when it isn't today), or "Any time".
    @ViewBuilder private var when: some View {
        if let time = match.scheduledAt {
            Text(Self.time(time)).font(Theme.score(19)).foregroundStyle(Theme.text).monospacedDigit()
                .lineLimit(1).minimumScaleFactor(0.8)
            if let day = Self.day(time) { Text(day).font(.caption).foregroundStyle(Theme.secondary) }
        } else {
            Text("Any time").font(.footnote.weight(.medium)).foregroundStyle(Theme.secondary)
        }
    }

    // MARK: Team lines

    private func line(_ slot: TeamSlot) -> some View {
        let info = match.teams[slot]
        let other: TeamSlot = slot == .team1 ? .team2 : .team1
        let sets = match.score.sets(slot)
        let won = match.status == .ended && sets > match.score.sets(other)
        let dim = match.status == .ended && !won
        return HStack(spacing: 8) {
            RoundedRectangle(cornerRadius: 2).fill(Theme.teamColor(info.color))
                .frame(width: 5, height: 20).opacity(match.status == .ended ? 0.6 : 1)
            Text(info.shortName).font(Theme.score(22))
                .foregroundStyle(dim ? Theme.secondary : Theme.text)
                .lineLimit(1).minimumScaleFactor(0.7)
            Spacer(minLength: 6)
            switch match.status {
            case .active:
                Text("\(sets)").font(.footnote.weight(.semibold)).foregroundStyle(Theme.secondary).monospacedDigit()
                    .frame(minWidth: 12)
                Text("\(slot == .team1 ? match.score.home : match.score.away)")
                    .font(Theme.score(24)).foregroundStyle(Theme.text).monospacedDigit()
                    .frame(minWidth: 30, alignment: .trailing)
            case .ended:
                Text("\(sets)").font(Theme.score(22)).foregroundStyle(dim ? Theme.secondary : Theme.text).monospacedDigit()
            default:
                EmptyView()
            }
        }
    }

    // MARK: Text

    static func detail(_ match: MatchSnapshot) -> String? {
        if match.status == .ended {
            let sets = MatchSummary.setScores(match)
            return sets.isEmpty ? nil : sets
        }
        let detail = [match.court, match.tournament].compactMap { $0 }.joined(separator: " · ")
        return detail.isEmpty ? nil : detail
    }

    static func time(_ date: Date) -> String { date.formatted(date: .omitted, time: .shortened) }

    /// "Tomorrow", "Yesterday", or "Tue" for a match not today.
    static func day(_ date: Date) -> String? {
        if Calendar.current.isDateInToday(date) { return nil }
        if Calendar.current.isDateInTomorrow(date) { return "Tomorrow" }
        if Calendar.current.isDateInYesterday(date) { return "Yesterday" }
        return date.formatted(.dateTime.weekday(.abbreviated))
    }

    static func spoken(_ match: MatchSnapshot, place: Place) -> String {
        let home = match.teams.home.name, away = match.teams.away.name
        var parts: [String] = []
        switch place {
        case .onAir: parts.append("On air")
        case .next: parts.append("Next")
        case .playing: parts.append("Playing")
        case .ended: parts.append(SetPointFlow.isDecided(match) ? "Final" : "Ended")
        case .upcoming: break
        }
        parts.append("\(home) vs \(away)")
        switch match.status {
        case .active:
            parts.append("Set \(match.score.set), \(match.score.home) to \(match.score.away). Sets \(match.score.homeSets) to \(match.score.awaySets)")
        case .ended:
            parts.append("Sets \(match.score.homeSets) to \(match.score.awaySets)")
        default:
            if let time = match.scheduledAt { parts.append(time.formatted(date: Self.day(time) == nil ? .omitted : .abbreviated, time: .shortened)) }
        }
        if match.status != .ended, let detail = detail(match) { parts.append(detail) }
        return parts.joined(separator: ". ")
    }
}

/// A small all-caps label: ON AIR, NEXT, FINAL.
struct Tag: View {
    let text: String
    let foreground: Color
    let background: Color
    var body: some View {
        Text(text).font(.caption2.weight(.heavy)).kerning(0.8)
            .foregroundStyle(foreground)
            .padding(.horizontal, 7).frame(height: 20)
            .background(background, in: RoundedRectangle(cornerRadius: 5, style: .continuous))
            .fixedSize()
    }
}
