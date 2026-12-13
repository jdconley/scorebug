import ScorebugCore
import SwiftUI

/// Compact match entry sheet for both tournament pool play (batching several matches ahead of time)
/// and bracket/rankings play (adding or starting one match at a time), plus editing an upcoming match.
struct MatchEditorSheet: View {
    @ObservedObject var app: AppModel
    @ObservedObject var day: MatchDayModel
    let team: TeamMembership
    let access: TeamAccess
    /// Nil adds one or more new matches.
    let editing: MatchSnapshot?

    @State private var batch: MatchBatch
    @State private var showDetails = false
    @State private var confirmDelete = false
    @FocusState private var focused: Field?
    @Environment(\.dismiss) private var dismiss

    fileprivate enum Field: Hashable {
        case name(String)
        case short(String)
        case court
        case tournament
        case team1Name
        case team1Short
    }

    init(app: AppModel, day: MatchDayModel, team: TeamMembership, access: TeamAccess, editing: MatchSnapshot?) {
        self.app = app
        self.day = day
        self.team = team
        self.access = access
        self.editing = editing
        if let editing {
            _batch = State(initialValue: .editing(editing))
        } else {
            _batch = State(initialValue: .initial(
                for: team.team,
                last: app.preferences.lastDraft,
                matches: day.matches,
                defaultRules: day.defaultRules
            ))
        }
    }

    private var isBatch: Bool { editing == nil && batch.entries.count > 1 }

    private var title: String {
        if editing != nil { return "Edit match" }
        return isBatch ? "Add matches" : "New match"
    }

    private var primaryLabel: String {
        if editing != nil { return "Save changes" }
        return isBatch ? "Add \(batch.entries.count) matches" : "Add to schedule"
    }

    private var toolbarLabel: String {
        if editing != nil { return "Save" }
        return isBatch ? "Add \(batch.entries.count)" : "Add"
    }

    var body: some View {
        NavigationStack {
            ScrollViewReader { proxy in
                ScrollView {
                    VStack(alignment: .leading, spacing: 12) {
                        dayCard
                        ForEach(Array(batch.entries.enumerated()), id: \.element.id) { index, entry in
                            OpponentEntryCard(
                                index: index,
                                entry: binding(for: entry.id),
                                canRemove: editing == nil && batch.entries.count > 1,
                                defaultTime: { MatchBatch.defaultTime(on: batch.day) },
                                onRemove: {
                                    withAnimation(.snappy(duration: 0.2)) {
                                        batch.removeEntry(id: entry.id)
                                    }
                                },
                                focused: $focused
                            )
                            .id(entry.id)
                        }
                        if editing == nil {
                            Button {
                                let newID = batch.addEntry()
                                withAnimation(.snappy(duration: 0.2)) {
                                    proxy.scrollTo(newID, anchor: .center)
                                }
                                focused = .name(newID)
                            } label: {
                                Label("Add another match", systemImage: "plus.circle.fill")
                                    .font(.subheadline.weight(.semibold))
                                    .foregroundStyle(Theme.text)
                                    .frame(maxWidth: .infinity, minHeight: 44)
                                    .background(Theme.surface, in: RoundedRectangle(cornerRadius: 12, style: .continuous))
                                    .overlay(RoundedRectangle(cornerRadius: 12, style: .continuous)
                                        .stroke(Theme.line, lineWidth: 1))
                            }
                            .buttonStyle(.plain)
                            .disabled(day.busy)
                            .accessibilityIdentifier("newMatch.addAnother")
                        }
                        if let error = day.problem {
                            Label(error, systemImage: "exclamationmark.triangle.fill")
                                .font(.callout.weight(.medium))
                                .foregroundStyle(Theme.warn)
                                .fixedSize(horizontal: false, vertical: true)
                                .accessibilityIdentifier("newMatch.error")
                        }
                        actions
                    }
                    .padding(.horizontal, 16)
                    .padding(.top, 8)
                    .padding(.bottom, 24)
                    .frame(maxWidth: 560)
                    .frame(maxWidth: .infinity)
                }
                .scrollDismissesKeyboard(.interactively)
            }
            .background(Color(hex: "#111418").ignoresSafeArea())
            .navigationTitle(title)
            .navigationBarTitleDisplayMode(.inline)
            .toolbar {
                ToolbarItem(placement: .cancellationAction) {
                    Button("Cancel") { day.problem = nil; dismiss() }
                        .foregroundStyle(Theme.secondary)
                }
                ToolbarItem(placement: .confirmationAction) {
                    Button(toolbarLabel) { save() }
                        .fontWeight(.semibold)
                        .disabled(!batch.isValid || day.busy)
                        .accessibilityIdentifier("newMatch.toolbarSave")
                }
            }
            .confirmationDialog("Delete this match?", isPresented: $confirmDelete, titleVisibility: .visible) {
                Button("Delete match", role: .destructive) { delete() }
            } message: {
                Text("It comes off the schedule.")
            }
        }
        .interactiveDismissDisabled(day.busy)
        .onAppear {
            if editing == nil, let first = batch.entries.first {
                focused = .name(first.id)
            }
        }
    }

    // MARK: Shared tournament day bar

    private var dayCard: some View {
        VStack(alignment: .leading, spacing: 0) {
            HStack(spacing: 8) {
                RoundedRectangle(cornerRadius: 2.5)
                    .fill(Theme.teamColor(batch.team1.color))
                    .frame(width: 4, height: 22)
                    .accessibilityHidden(true)
                Text(batch.team1.shortName.isEmpty ? "TEAM 1" : batch.team1.shortName)
                    .font(Theme.score(20))
                    .foregroundStyle(Theme.text)
                    .lineLimit(1)
                dayMenu
                Spacer(minLength: 4)
                Button {
                    withAnimation(.snappy(duration: 0.2)) { showDetails.toggle() }
                } label: {
                    HStack(spacing: 4) {
                        Text("Details")
                        Image(systemName: "chevron.down")
                            .font(.caption2.weight(.bold))
                            .rotationEffect(.degrees(showDetails ? 180 : 0))
                    }
                    .font(.footnote.weight(.semibold))
                    .foregroundStyle(Theme.muted)
                    .padding(.horizontal, 10)
                    .frame(minHeight: 32)
                    .background(Theme.surface, in: Capsule())
                }
                .buttonStyle(.plain)
                .accessibilityLabel(showDetails ? "Hide day details" : "Edit day details")
                .accessibilityIdentifier("newMatch.details")
            }
            Text(daySummary)
                .font(.caption)
                .foregroundStyle(Theme.secondary)
                .lineLimit(1)
                .padding(.top, 4)

            if showDetails {
                Theme.line.frame(height: 1).padding(.vertical, 10)
                expandedDetails
            }
        }
        .padding(.horizontal, 12)
        .padding(.vertical, 10)
        .background(Theme.raised, in: RoundedRectangle(cornerRadius: 14, style: .continuous))
    }

    private var dayMenu: some View {
        Menu {
            ForEach(MatchBatch.quickDays(), id: \.self) { option in
                Button {
                    batch.day = option
                } label: {
                    if Calendar.current.isDate(option, inSameDayAs: batch.day) {
                        Label(MatchBatch.dayLabel(option), systemImage: "checkmark")
                    } else {
                        Text(MatchBatch.dayLabel(option))
                    }
                }
            }
        } label: {
            HStack(spacing: 4) {
                Text(MatchBatch.dayLabel(batch.day))
                Image(systemName: "chevron.up.chevron.down").font(.caption2.weight(.bold))
            }
            .font(.footnote.weight(.semibold))
            .foregroundStyle(Theme.text)
            .padding(.horizontal, 10)
            .frame(minHeight: 30)
            .background(Color(uiColor: .tertiarySystemFill), in: Capsule())
        }
        .accessibilityLabel("Day, \(MatchBatch.dayLabel(batch.day))")
        .accessibilityIdentifier("newMatch.day")
    }

    private var daySummary: String {
        var parts: [String] = []
        let court = batch.court.trimmingCharacters(in: .whitespacesAndNewlines)
        let tournament = batch.tournament.trimmingCharacters(in: .whitespacesAndNewlines)
        if !court.isEmpty { parts.append(court) }
        if !tournament.isEmpty { parts.append(tournament) }
        parts.append(batch.format == .bestOf3 ? "Best of 3" : "Best of 5")
        if editing == nil { parts.append(batch.style.label) }
        if court.isEmpty && tournament.isEmpty { parts.append("Tap Details for court & tournament") }
        return parts.joined(separator: " · ")
    }

    private var expandedDetails: some View {
        VStack(alignment: .leading, spacing: 12) {
            VStack(spacing: 0) {
                HStack(spacing: 10) {
                    Text("Date").font(.subheadline).foregroundStyle(Theme.muted).frame(width: 86, alignment: .leading)
                    Spacer(minLength: 4)
                    DatePicker("Date", selection: $batch.day, displayedComponents: [.date])
                        .labelsHidden()
                        .accessibilityIdentifier("newMatch.date")
                }
                .frame(minHeight: 42)
                Theme.line.frame(height: 1)
                detailField("Court", placeholder: "Court 3", text: $batch.court, focus: .court, id: "newMatch.court")
                Theme.line.frame(height: 1)
                detailField("Tournament", placeholder: "Optional", text: $batch.tournament, focus: .tournament, id: "newMatch.tournament")
            }
            .padding(.horizontal, 10)
            .background(Theme.surface, in: RoundedRectangle(cornerRadius: 10, style: .continuous))

            VStack(alignment: .leading, spacing: 6) {
                SectionLabel("Format")
                SegmentedChoice(options: MatchFormat.allCases, selection: $batch.format) { $0.label }
            }

            if editing == nil {
                stylePicker
            }

            VStack(alignment: .leading, spacing: 6) {
                SectionLabel("Your team")
                VStack(spacing: 0) {
                    HStack(spacing: 8) {
                        RoundedRectangle(cornerRadius: 2.5)
                            .fill(Theme.teamColor(batch.team1.color))
                            .frame(width: 4, height: 22)
                            .accessibilityHidden(true)
                        TextField("Team name", text: Binding(
                            get: { batch.team1.name },
                            set: { batch.team1.setName($0) }
                        ))
                        .font(.system(size: 16))
                        .textInputAutocapitalization(.words)
                        .submitLabel(.done)
                        .focused($focused, equals: .team1Name)
                        .accessibilityLabel("Team 1 name")
                        .accessibilityIdentifier("newMatch.team1.name")
                        Theme.line.frame(width: 1, height: 20)
                        TextField("SHORT", text: Binding(
                            get: { batch.team1.shortName },
                            set: { batch.team1.setShortName($0) }
                        ))
                        .font(Theme.score(19))
                        .textInputAutocapitalization(.characters)
                        .autocorrectionDisabled()
                        .multilineTextAlignment(.center)
                        .frame(width: 76)
                        .focused($focused, equals: .team1Short)
                        .accessibilityLabel("Team 1 short name, up to 8 characters")
                        .accessibilityIdentifier("newMatch.team1.short")
                    }
                    .frame(minHeight: 40)
                    Theme.line.frame(height: 1)
                    CompactSwatchStrip(selectedHex: $batch.team1.color)
                }
                .padding(.horizontal, 10)
                .padding(.vertical, 4)
                .background(Theme.surface, in: RoundedRectangle(cornerRadius: 10, style: .continuous))
            }
        }
    }

    private func detailField(_ title: String, placeholder: String, text: Binding<String>, focus: Field, id: String) -> some View {
        HStack(spacing: 10) {
            Text(title).font(.subheadline).foregroundStyle(Theme.muted).frame(width: 86, alignment: .leading)
            TextField(placeholder, text: text)
                .font(.subheadline)
                .textInputAutocapitalization(.words)
                .submitLabel(.done)
                .focused($focused, equals: focus)
                .accessibilityLabel(title)
                .accessibilityIdentifier(id)
        }
        .frame(minHeight: 42)
    }

    // MARK: Style

    private var stylePicker: some View {
        VStack(alignment: .leading, spacing: 6) {
            SectionLabel("Scoreboard style")
            HStack(spacing: 8) {
                let opponentColor = batch.entries.first?.opponent.color ?? TeamPalette.team2Default
                ForEach(ScorebugStyle.allCases, id: \.self) { style in
                    Button { batch.style = style } label: {
                        VStack(spacing: 6) {
                            ScorebugPreview(style: style, team1: batch.team1.color, team2: opponentColor)
                                .frame(height: 44)
                            Text(style.label)
                                .font(.caption.weight(.semibold))
                                .foregroundStyle(batch.style == style ? Theme.text : Theme.secondary)
                                .lineLimit(1)
                                .minimumScaleFactor(0.8)
                        }
                        .padding(6)
                        .frame(maxWidth: .infinity)
                        .background(Theme.surface, in: RoundedRectangle(cornerRadius: 10, style: .continuous))
                        .overlay(RoundedRectangle(cornerRadius: 10, style: .continuous)
                            .stroke(batch.style == style ? Theme.text : .clear, lineWidth: 2))
                    }
                    .buttonStyle(.plain)
                    .accessibilityLabel(style.label)
                    .accessibilityAddTraits(batch.style == style ? .isSelected : [])
                }
            }
        }
    }

    // MARK: Actions

    private var actions: some View {
        VStack(spacing: 10) {
            if editing == nil {
                Button { save() } label: {
                    if day.busy {
                        ProgressView().tint(Theme.ground)
                    } else {
                        Label(primaryLabel, systemImage: "calendar.badge.plus")
                    }
                }
                .buttonStyle(BigButtonStyle(height: 54))
                .disabled(!batch.isValid || day.busy)
                .accessibilityIdentifier("newMatch.schedule")

                if batch.entries.count == 1 {
                    Button { startNow() } label: { Label("Start now", systemImage: "play.fill") }
                        .buttonStyle(BigButtonStyle(kind: .surface, height: 50))
                        .disabled(!batch.isValid || day.busy)
                        .accessibilityHint("Scores it on this phone and puts it on air")
                        .accessibilityIdentifier("newMatch.start")
                }
            } else {
                Button { save() } label: {
                    if day.busy { ProgressView().tint(Theme.ground) } else { Text("Save changes") }
                }
                .buttonStyle(BigButtonStyle(height: 54))
                .disabled(!batch.isValid || day.busy)
                .accessibilityIdentifier("newMatch.save")

                Button(role: .destructive) { confirmDelete = true } label: { Text("Delete match") }
                    .buttonStyle(BigButtonStyle(kind: .destructive, height: 50))
                    .disabled(day.busy)
                    .accessibilityIdentifier("newMatch.delete")
            }
            if !batch.isValid, let issue = batch.firstIssue {
                Text(issue).font(.footnote).foregroundStyle(Theme.secondary)
            }
        }
        .padding(.top, 4)
    }

    private func binding(for id: String) -> Binding<BatchMatchEntry> {
        Binding(
            get: { batch.entries.first { $0.id == id } ?? BatchMatchEntry(id: id, opponent: TeamDraft(color: TeamPalette.team2Default), time: nil) },
            set: { updated in
                if let index = batch.entries.firstIndex(where: { $0.id == id }) {
                    batch.entries[index] = updated
                }
            }
        )
    }

    private func save() {
        focused = nil
        Task {
            if let editing {
                guard let item = batch.scheduledDrafts().first else { return }
                guard await day.save(item.draft, scheduledAt: item.scheduledAt, court: item.court,
                                     tournament: item.tournament, editing: editing.id) else { return }
                dismiss()
            } else {
                let items = batch.scheduledDrafts()
                let saved = await day.saveBatch(items)
                if let lastSaved = items.last(where: { saved.contains($0.id) }) {
                    app.preferences.lastDraft = lastSaved.draft
                }
                if saved.count == items.count {
                    dismiss()
                } else if !saved.isEmpty {
                    batch.removeSaved(saved)
                }
            }
        }
    }

    private func startNow() {
        focused = nil
        guard let item = batch.scheduledDrafts().first else { return }
        Task {
            guard await day.newMatchNow(item.draft, court: item.court, tournament: item.tournament) else { return }
            app.preferences.lastDraft = item.draft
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

// MARK: Compact Opponent Card

private struct OpponentEntryCard: View {
    let index: Int
    @Binding var entry: BatchMatchEntry
    let canRemove: Bool
    let defaultTime: () -> Date
    let onRemove: () -> Void
    @FocusState.Binding var focused: MatchEditorSheet.Field?

    var body: some View {
        VStack(spacing: 0) {
            HStack(spacing: 8) {
                RoundedRectangle(cornerRadius: 2.5)
                    .fill(Theme.teamColor(entry.opponent.color))
                    .frame(width: 5, height: 26)
                    .accessibilityHidden(true)
                TextField("Opponent name", text: Binding(
                    get: { entry.opponent.name },
                    set: { entry.opponent.setName($0) }
                ))
                .font(.system(size: 16, weight: .medium))
                .textInputAutocapitalization(.words)
                .submitLabel(.done)
                .focused($focused, equals: .name(entry.id))
                .accessibilityLabel(index == 0 ? "Team 2 name" : "Match \(index + 1) opponent name")
                .accessibilityIdentifier(index == 0 ? "newMatch.team2.name" : "newMatch.entry.\(index).name")

                Theme.line.frame(width: 1, height: 22)

                TextField("SHORT", text: Binding(
                    get: { entry.opponent.shortName },
                    set: { entry.opponent.setShortName($0) }
                ))
                .font(Theme.score(20))
                .textInputAutocapitalization(.characters)
                .autocorrectionDisabled()
                .multilineTextAlignment(.center)
                .frame(width: 78)
                .focused($focused, equals: .short(entry.id))
                .accessibilityLabel(index == 0 ? "Team 2 short name, up to 8 characters" : "Match \(index + 1) short name, up to 8 characters")
                .accessibilityIdentifier(index == 0 ? "newMatch.team2.short" : "newMatch.entry.\(index).short")

                if canRemove {
                    Button(action: onRemove) {
                        Image(systemName: "xmark.circle.fill")
                            .font(.system(size: 18))
                            .foregroundStyle(Theme.secondary)
                            .frame(width: 28, height: 32)
                    }
                    .buttonStyle(.plain)
                    .accessibilityLabel("Remove match \(index + 1)")
                    .accessibilityIdentifier("newMatch.entry.\(index).remove")
                }
            }
            .frame(minHeight: 40)

            Theme.line.frame(height: 1)

            CompactSwatchStrip(selectedHex: $entry.opponent.color)

            Theme.line.frame(height: 1)

            HStack(spacing: 8) {
                Image(systemName: "clock")
                    .font(.footnote.weight(.semibold))
                    .foregroundStyle(Theme.secondary)
                Text("Time")
                    .font(.subheadline)
                    .foregroundStyle(Theme.muted)
                Spacer(minLength: 4)
                if let time = entry.time {
                    DatePicker("Time", selection: Binding(
                        get: { time },
                        set: { entry.time = $0 }
                    ), displayedComponents: [.hourAndMinute])
                    .labelsHidden()
                    .accessibilityIdentifier(index == 0 ? "newMatch.time" : "newMatch.entry.\(index).time")

                    Button { entry.time = nil } label: {
                        Image(systemName: "xmark.circle.fill")
                            .font(.system(size: 18))
                            .foregroundStyle(Theme.secondary)
                            .frame(width: 28, height: 34)
                    }
                    .buttonStyle(.plain)
                    .accessibilityLabel("No set time")
                    .accessibilityIdentifier(index == 0 ? "newMatch.clearTime" : "newMatch.entry.\(index).clearTime")
                } else {
                    Button { entry.time = defaultTime() } label: {
                        Text("Any time · Add")
                            .font(.footnote.weight(.semibold))
                            .foregroundStyle(Theme.text)
                            .padding(.horizontal, 10)
                            .frame(height: 30)
                            .background(Color(uiColor: .tertiarySystemFill), in: Capsule())
                    }
                    .buttonStyle(.plain)
                    .accessibilityLabel("Add time")
                    .accessibilityIdentifier(index == 0 ? "newMatch.addTime" : "newMatch.entry.\(index).addTime")
                }
            }
            .frame(minHeight: 38)
        }
        .padding(.horizontal, 12)
        .padding(.vertical, 6)
        .background(Theme.raised, in: RoundedRectangle(cornerRadius: 14, style: .continuous))
    }
}

private struct CompactSwatchStrip: View {
    @Binding var selectedHex: String

    var body: some View {
        HStack(spacing: 0) {
            ForEach(TeamPalette.swatches) { swatch in
                let selected = selectedHex.lowercased() == swatch.hex
                Button { selectedHex = swatch.hex } label: {
                    Circle()
                        .fill(Color(hex: swatch.hex))
                        .frame(width: 22, height: 22)
                        .overlay(Circle().stroke(Theme.line, lineWidth: 1))
                        .overlay(Circle().stroke(Theme.text, lineWidth: selected ? 2.5 : 0).padding(-3))
                        .frame(maxWidth: .infinity, minHeight: 36)
                        .contentShape(Rectangle())
                }
                .buttonStyle(.plain)
                .accessibilityLabel(swatch.name)
                .accessibilityAddTraits(selected ? .isSelected : [])
            }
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
