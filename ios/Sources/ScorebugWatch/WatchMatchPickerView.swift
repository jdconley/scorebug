import ScorebugCore
import SwiftUI
import WatchKit

/// Match picker shown between matches (root) or via Change match in the Match menu sheet.
/// Top section: "Next" hero card (time · court, both teams with color bars, green Start match).
/// Below: "Later" rows; tapping a row promotes it to the hero card.
struct WatchMatchPickerView: View {
    @ObservedObject var link: WatchLink
    let isSheet: Bool
    var onStarted: (() -> Void)? = nil

    @State private var promotedID: String?

    private var hero: WatchRemote.MatchItem? {
        if let promotedID, let chosen = link.matches.first(where: { $0.id == promotedID }) {
            return chosen
        }
        return link.matches.first(where: { $0.isNext }) ?? link.matches.first
    }

    private var later: [WatchRemote.MatchItem] {
        guard let hero else { return [] }
        return link.matches.filter { $0.id != hero.id }
    }

    var body: some View {
        if isSheet {
            pickerList
        } else {
            NavigationStack { pickerList }
        }
    }

    private var pickerList: some View {
        ScrollViewReader { proxy in
            List {
                if let hero {
                    Section {
                        VStack(alignment: .leading, spacing: 4) {
                            Text(eyebrow(for: hero))
                                .font(.system(size: 12, weight: .semibold))
                                .foregroundStyle(hero.isNext || hero.isOnAir ? WatchTheme.good : WatchTheme.muted)
                                .lineLimit(1)
                                .minimumScaleFactor(0.75)

                            teamLine(name: hero.homeShortName, color: hero.homeColor)
                            teamLine(name: hero.awayShortName, color: hero.awayColor)

                            Button {
                                link.send(.startMatch(hero.id), haptic: .start)
                                onStarted?()
                            } label: {
                                Label(hero.status == .active ? "Score match" : "Start match", systemImage: "play.fill")
                                    .font(.system(size: 15, weight: .semibold))
                                    .lineLimit(1)
                                    .minimumScaleFactor(0.8)
                                    .frame(maxWidth: .infinity)
                            }
                            .buttonStyle(.borderedProminent)
                            .tint(WatchTheme.good)
                            .foregroundStyle(.black)
                            .disabled(link.sending || link.isUpdating || link.connection == .phoneAway)
                            .padding(.top, 4)
                        }
                        .padding(.vertical, 4)
                        .id("hero")
                    }
                }

                if !later.isEmpty {
                    Section("Later") {
                        ForEach(later) { match in
                            Button {
                                WKInterfaceDevice.current().play(.click)
                                withAnimation {
                                    promotedID = match.id
                                    proxy.scrollTo("hero", anchor: .top)
                                }
                            } label: {
                                VStack(alignment: .leading, spacing: 2) {
                                    Text("\(match.homeShortName) vs \(match.awayShortName)")
                                        .font(.system(size: 15, weight: .semibold))
                                        .lineLimit(1)
                                        .minimumScaleFactor(0.8)
                                    Text(subtitle(for: match))
                                        .font(.system(size: 13))
                                        .foregroundStyle(WatchTheme.muted)
                                        .lineLimit(1)
                                }
                            }
                        }
                    }
                }
            }
            .navigationTitle(link.isUpdating ? "Updating…" : "Matches")
        }
    }

    private func teamLine(name: String, color: String) -> some View {
        HStack(spacing: 6) {
            RoundedRectangle(cornerRadius: 2)
                .fill(Color(hex: color))
                .frame(width: 4, height: 18)
            Text(name)
                .font(.custom("BarlowCondensed-Bold", size: 20))
                .lineLimit(1)
                .minimumScaleFactor(0.65)
        }
    }

    private func eyebrow(for match: WatchRemote.MatchItem) -> String {
        var parts: [String] = []
        if match.isOnAir {
            parts.append("ON AIR")
        } else if match.status == .active {
            parts.append("PLAYING")
        } else if match.isNext {
            parts.append("NEXT")
        } else {
            parts.append("LATER")
        }
        if let set = match.set {
            parts.append("SET \(set)")
        } else if let ts = match.scheduledAt {
            parts.append(Self.shortTime(ts).uppercased())
        }
        if let court = match.court, !court.isEmpty {
            parts.append(court.uppercased())
        }
        return parts.joined(separator: " · ")
    }

    private func subtitle(for match: WatchRemote.MatchItem) -> String {
        var parts: [String] = []
        if let set = match.set {
            parts.append("Set \(set)")
        } else if let ts = match.scheduledAt {
            parts.append(Self.shortTime(ts))
        } else {
            parts.append("Any time")
        }
        if let court = match.court, !court.isEmpty {
            parts.append(court)
        }
        return parts.joined(separator: " · ")
    }

    private static func shortTime(_ epochSeconds: Double) -> String {
        let date = Date(timeIntervalSince1970: epochSeconds)
        let time = date.formatted(date: .omitted, time: .shortened)
        if Calendar.current.isDateInToday(date) { return time }
        let day = Calendar.current.isDateInTomorrow(date) ? "Tom"
            : Calendar.current.isDateInYesterday(date) ? "Yest"
            : date.formatted(.dateTime.weekday(.abbreviated))
        return "\(day) \(time)"
    }
}
