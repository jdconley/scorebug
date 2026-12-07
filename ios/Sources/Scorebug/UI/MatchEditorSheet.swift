import ScorebugCore
import SwiftUI

/// Adds a match to the team's day, starts one now, or changes an upcoming one. Uses the
/// Schedule's own day model, so the schedule updates as soon as the sheet closes.
struct MatchEditorSheet: View {
    @ObservedObject var app: AppModel
    @ObservedObject var day: MatchDayModel
    let team: TeamMembership
    let access: TeamAccess
    /// Nil adds a new match.
    let editing: MatchSnapshot?
    @State private var draft: NewMatchDraft
    @State private var time: Date?
    @State private var court: String
    @State private var tournament: String
    @State private var confirmDelete = false
    @Environment(\.dismiss) private var dismiss

    init(app: AppModel, day: MatchDayModel, team: TeamMembership, access: TeamAccess, editing: MatchSnapshot?) {
        self.app = app
        self.day = day
        self.team = team
        self.access = access
        self.editing = editing
        if let editing {
            _draft = State(initialValue: NewMatchDraft(editing))
            _time = State(initialValue: editing.scheduledAt)
            _court = State(initialValue: editing.court ?? "")
            _tournament = State(initialValue: editing.tournament ?? "")
        } else {
            _draft = State(initialValue: .next(for: team.team, last: app.preferences.lastDraft, defaultRules: day.defaultRules))
            _time = State(initialValue: nil)
            _court = State(initialValue: "")
            // A tournament usually runs all day: start from the latest match's.
            let latest = day.matches.filter { $0.tournament != nil }.max { $0.createdAt < $1.createdAt }
            _tournament = State(initialValue: latest?.tournament ?? "")
        }
    }

    var body: some View {
        NavigationStack {
            ScrollView {
                VStack(alignment: .leading, spacing: 22) {
                    TeamEditor(slot: .team1, team: $draft.team1)
                    TeamEditor(slot: .team2, team: $draft.team2)
                    whenAndWhere
                    VStack(alignment: .leading, spacing: 10) {
                        SectionLabel("Format")
                        SegmentedChoice(options: MatchFormat.allCases, selection: $draft.format) { $0.label }
                    }
                    if editing == nil { stylePicker }
                    if let error = day.problem {
                        Label(error, systemImage: "exclamationmark.triangle.fill")
                            .font(.callout.weight(.medium)).foregroundStyle(Theme.warn)
                            .fixedSize(horizontal: false, vertical: true)
                            .accessibilityIdentifier("newMatch.error")
                    }
                    actions
                }
                .padding(.horizontal, 20).padding(.top, 8).padding(.bottom, 28)
                .frame(maxWidth: 560).frame(maxWidth: .infinity)
            }
            .scrollDismissesKeyboard(.interactively)
            .background(Color(hex: "#111418").ignoresSafeArea())
            .navigationTitle(editing == nil ? "New match" : "Edit match")
            .navigationBarTitleDisplayMode(.inline)
            .toolbar {
                ToolbarItem(placement: .cancellationAction) {
                    Button("Cancel") { day.problem = nil; dismiss() }.foregroundStyle(Theme.secondary)
                }
            }
            .confirmationDialog("Delete this match?", isPresented: $confirmDelete, titleVisibility: .visible) {
                Button("Delete match", role: .destructive) { delete() }
            } message: {
                Text("It comes off the schedule.")
            }
        }
        .interactiveDismissDisabled(day.busy)
    }

    // MARK: When and where

    private var whenAndWhere: some View {
        VStack(alignment: .leading, spacing: 10) {
            SectionLabel("When and where")
            VStack(spacing: 0) {
                HStack(spacing: 8) {
                    Text("Time").foregroundStyle(Theme.muted).fixedSize()
                    Spacer(minLength: 4)
                    if let time {
                        Menu {
                            Button("Today") { self.time = Self.moving(time, toDaysFromToday: 0) }
                            Button("Tomorrow") { self.time = Self.moving(time, toDaysFromToday: 1) }
                        } label: {
                            HStack(spacing: 4) {
                                Text(MatchRow.day(time) ?? "Today")
                                Image(systemName: "chevron.up.chevron.down").font(.caption2.weight(.bold))
                            }
                            .font(.subheadline.weight(.semibold)).foregroundStyle(Theme.text)
                            .padding(.horizontal, 12).frame(minHeight: 34)
                            // The same fill as the system time chip beside it.
                            .background(Color(uiColor: .tertiarySystemFill), in: Capsule())
                            .frame(minHeight: 44)
                        }
                        .accessibilityLabel("Day, \(MatchRow.day(time) ?? "Today")")
                        .accessibilityIdentifier("newMatch.day")
                        DatePicker("Time", selection: Binding(get: { time }, set: { self.time = $0 }),
                                   displayedComponents: [.hourAndMinute])
                            .labelsHidden()
                            .accessibilityIdentifier("newMatch.time")
                        Button { self.time = nil } label: {
                            Image(systemName: "xmark.circle.fill").font(.system(size: 20)).foregroundStyle(Theme.secondary)
                                .frame(width: 32, height: 44)
                        }
                        .buttonStyle(.plain)
                        .accessibilityLabel("No set time")
                        .accessibilityIdentifier("newMatch.clearTime")
                    } else {
                        Button { self.time = Self.nextHalfHour() } label: { Label("Add time", systemImage: "clock") }
                            .font(.subheadline.weight(.semibold)).foregroundStyle(Theme.text)
                            .frame(minHeight: 44)
                            .accessibilityIdentifier("newMatch.addTime")
                    }
                }
                .frame(minHeight: 52)
                Theme.line.frame(height: 1)
                field("Court", placeholder: "Court 3", text: $court, id: "newMatch.court")
                Theme.line.frame(height: 1)
                field("Tournament", placeholder: "Optional", text: $tournament, id: "newMatch.tournament")
            }
            .padding(.horizontal, 14)
            .background(Theme.raised, in: RoundedRectangle(cornerRadius: 12, style: .continuous))
        }
    }

    private func field(_ title: String, placeholder: String, text: Binding<String>, id: String) -> some View {
        HStack(spacing: 10) {
            Text(title).foregroundStyle(Theme.muted).frame(width: 96, alignment: .leading)
            TextField(placeholder, text: text)
                .textInputAutocapitalization(.words)
                .submitLabel(.done)
                .accessibilityLabel(title)
                .accessibilityIdentifier(id)
        }
        .frame(minHeight: 52)
    }

    /// The same time of day, today or a later day.
    static func moving(_ time: Date, toDaysFromToday days: Int) -> Date {
        let calendar = Calendar.current
        let clock = calendar.dateComponents([.hour, .minute], from: time)
        let day = calendar.date(byAdding: .day, value: days, to: calendar.startOfDay(for: .now)) ?? .now
        return calendar.date(bySettingHour: clock.hour ?? 0, minute: clock.minute ?? 0, second: 0, of: day) ?? time
    }

    /// The next :00 or :30, a sensible first guess for a match time.
    static func nextHalfHour(after now: Date = .now) -> Date {
        let calendar = Calendar.current
        let minute = calendar.component(.minute, from: now)
        let start = calendar.date(bySetting: .second, value: 0, of: now) ?? now
        return calendar.date(byAdding: .minute, value: minute < 30 ? 30 - minute : 60 - minute, to: start) ?? now
    }

    // MARK: Style

    private var stylePicker: some View {
        VStack(alignment: .leading, spacing: 10) {
            SectionLabel("Scorebug on the stream")
            HStack(spacing: 10) {
                ForEach(ScorebugStyle.allCases, id: \.self) { style in
                    Button { draft.style = style } label: {
                        VStack(spacing: 8) {
                            ScorebugPreview(style: style, team1: draft.team1.color, team2: draft.team2.color)
                                .frame(height: 54)
                            Text(style.label).font(.footnote.weight(.semibold))
                                .foregroundStyle(draft.style == style ? Theme.text : Theme.secondary)
                                .lineLimit(1).minimumScaleFactor(0.8)
                        }
                        .padding(8)
                        .frame(maxWidth: .infinity)
                        .background(Theme.raised, in: RoundedRectangle(cornerRadius: 12, style: .continuous))
                        .overlay(RoundedRectangle(cornerRadius: 12, style: .continuous)
                            .stroke(draft.style == style ? Theme.text : .clear, lineWidth: 2))
                    }
                    .buttonStyle(.plain)
                    .accessibilityLabel(style.label)
                    .accessibilityAddTraits(draft.style == style ? .isSelected : [])
                }
            }
        }
    }

    // MARK: Actions

    private var actions: some View {
        VStack(spacing: 12) {
            if editing == nil {
                Button { addToSchedule() } label: {
                    if day.busy { ProgressView().tint(Theme.ground) } else { Label("Add to schedule", systemImage: "calendar.badge.plus") }
                }
                .buttonStyle(BigButtonStyle())
                .disabled(!draft.isValid || day.busy)
                .accessibilityIdentifier("newMatch.schedule")
                Button { startNow() } label: { Label("Start now", systemImage: "play.fill") }
                    .buttonStyle(BigButtonStyle(kind: .surface, height: 52))
                    .disabled(!draft.isValid || day.busy)
                    .accessibilityHint("Scores it on this phone and puts it on air")
                    .accessibilityIdentifier("newMatch.start")
            } else {
                Button { addToSchedule() } label: {
                    if day.busy { ProgressView().tint(Theme.ground) } else { Text("Save changes") }
                }
                .buttonStyle(BigButtonStyle())
                .disabled(!draft.isValid || day.busy)
                .accessibilityIdentifier("newMatch.save")
                Button(role: .destructive) { confirmDelete = true } label: { Text("Delete match") }
                    .buttonStyle(BigButtonStyle(kind: .destructive, height: 52))
                    .disabled(day.busy)
                    .accessibilityIdentifier("newMatch.delete")
            }
            if !draft.isValid, let issue = draft.issues.first {
                Text(issue.message).font(.footnote).foregroundStyle(Theme.secondary)
            }
        }
        .padding(.top, 6)
    }

    private func addToSchedule() {
        Task {
            guard await day.save(draft, scheduledAt: time, court: court, tournament: tournament, editing: editing?.id) else { return }
            if editing == nil { app.preferences.lastDraft = draft }
            dismiss()
        }
    }

    private func startNow() {
        Task {
            guard await day.newMatchNow(draft, court: court, tournament: tournament) else { return }
            app.preferences.lastDraft = draft
            dismiss()
            app.begin(.scorer(access))
        }
    }

    private func delete() {
        guard let editing else { return }
        Task {
            await day.delete(editing.id)
            if day.problem == nil { dismiss() }
        }
    }
}

extension NewMatchDraft {
    /// An upcoming match as the editor shows it.
    init(_ match: MatchSnapshot) {
        func team(_ info: MatchTeam) -> TeamDraft { TeamDraft(name: info.name, shortName: info.shortName, color: info.color.lowercased()) }
        self.init(team1: team(match.teams.home), team2: team(match.teams.away),
                  format: MatchFormat(rules: match.rules), style: match.scorebugStyle)
    }
}

private struct TeamEditor: View {
    let slot: TeamSlot
    @Binding var team: TeamDraft

    var body: some View {
        VStack(alignment: .leading, spacing: 10) {
            SectionLabel(slot.label)
            HStack(spacing: 10) {
                Circle().fill(Theme.teamColor(team.color)).frame(width: 22, height: 22).accessibilityHidden(true)
                TextField("Team name", text: Binding(get: { team.name }, set: { team.setName($0) }))
                    .font(.system(size: 17))
                    .textInputAutocapitalization(.words)
                    .submitLabel(.next)
                    .accessibilityLabel("\(slot.label) name")
                    .accessibilityIdentifier("newMatch.\(slot.rawValue).name")
            }
            .fieldStyle()
            HStack(spacing: 10) {
                Text("Short name").font(.subheadline).foregroundStyle(Theme.secondary)
                TextField("SHORT", text: Binding(get: { team.shortName }, set: { team.setShortName($0) }))
                    .font(Theme.score(22))
                    .textInputAutocapitalization(.characters).autocorrectionDisabled()
                    .accessibilityLabel("\(slot.label) short name, up to 8 characters")
                    .accessibilityIdentifier("newMatch.\(slot.rawValue).short")
                Text("\(team.shortName.count)/8").font(.caption).monospacedDigit().foregroundStyle(Theme.secondary)
            }
            .padding(.horizontal, 14).frame(minHeight: 44)
            .background(Theme.raised, in: RoundedRectangle(cornerRadius: 12, style: .continuous))
            ScrollView(.horizontal, showsIndicators: false) {
                HStack(spacing: 10) {
                    ForEach(TeamPalette.swatches) { swatch in
                        Button { team.color = swatch.hex } label: {
                            Circle().fill(Color(hex: swatch.hex)).frame(width: 32, height: 32)
                                .overlay(Circle().stroke(Theme.line, lineWidth: 1))
                                .overlay(Circle().stroke(Theme.text, lineWidth: team.color.lowercased() == swatch.hex ? 3 : 0).padding(-4))
                                .frame(width: 44, height: 44)
                        }
                        .buttonStyle(.plain)
                        .accessibilityLabel(swatch.name)
                        .accessibilityAddTraits(team.color.lowercased() == swatch.hex ? .isSelected : [])
                    }
                }
                .padding(.horizontal, 2)
            }
        }
    }
}

struct SegmentedChoice<Option: Hashable>: View {
    let options: [Option]
    @Binding var selection: Option
    let label: (Option) -> String

    var body: some View {
        HStack(spacing: 4) {
            ForEach(options, id: \.self) { option in
                Button { selection = option } label: {
                    Text(label(option))
                        .font(.system(size: 15, weight: selection == option ? .semibold : .medium))
                        .foregroundStyle(selection == option ? Theme.ground : Theme.muted)
                        .frame(maxWidth: .infinity, minHeight: 40)
                        .background(selection == option ? Theme.text : .clear, in: RoundedRectangle(cornerRadius: 9, style: .continuous))
                        .contentShape(Rectangle())
                }
                .buttonStyle(.plain)
                .accessibilityAddTraits(selection == option ? .isSelected : [])
            }
        }
        .padding(4)
        .background(Theme.raised, in: RoundedRectangle(cornerRadius: 12, style: .continuous))
    }
}

extension ScorebugStyle {
    var label: String {
        switch self {
        case .bar: "Bar"
        case .lowerThird: "Lower third"
        case .setCard: "Set card"
        }
    }
}

/// A tiny 16:9 sketch of where each scorebug style sits on the stream.
struct ScorebugPreview: View {
    let style: ScorebugStyle
    let team1: String
    let team2: String

    var body: some View {
        GeometryReader { geo in
            let w = geo.size.width, h = geo.size.height
            ZStack(alignment: .topLeading) {
                RoundedRectangle(cornerRadius: 6).fill(Color(hex: "#3A3F47"))
                RoundedRectangle(cornerRadius: 2).fill(Color(hex: "#8A6A4A")).frame(width: w * 0.8, height: h * 0.42)
                    .offset(x: w * 0.1, y: h * 0.52)
                switch style {
                case .bar:
                    bug(rows: 2).frame(width: w * 0.42, height: h * 0.3).offset(x: w * 0.05, y: h * 0.07)
                case .lowerThird:
                    HStack(spacing: 2) {
                        chip(team1); Rectangle().fill(.white.opacity(0.85)).frame(width: w * 0.12)
                        chip(team2)
                    }
                    .padding(3)
                    .frame(width: w * 0.7, height: h * 0.18)
                    .background(Theme.ground.opacity(0.9), in: RoundedRectangle(cornerRadius: 3))
                    .offset(x: w * 0.15, y: h * 0.72)
                case .setCard:
                    bug(rows: 2, columns: 3).frame(width: w * 0.5, height: h * 0.36).offset(x: w * 0.05, y: h * 0.07)
                }
            }
        }
        .aspectRatio(16 / 9, contentMode: .fit)
        .accessibilityHidden(true)
    }

    private func chip(_ hex: String) -> some View { Rectangle().fill(Color(hex: hex)) }

    private func bug(rows: Int, columns: Int = 1) -> some View {
        VStack(spacing: 2) {
            ForEach(0..<rows, id: \.self) { row in
                HStack(spacing: 2) {
                    Rectangle().fill(Color(hex: row == 0 ? team1 : team2)).frame(width: 3)
                    Rectangle().fill(.white.opacity(0.75))
                    ForEach(0..<columns, id: \.self) { _ in Rectangle().fill(.white.opacity(0.4)).frame(width: 5) }
                }
            }
        }
        .padding(3)
        .background(Theme.ground.opacity(0.9), in: RoundedRectangle(cornerRadius: 3))
    }
}
