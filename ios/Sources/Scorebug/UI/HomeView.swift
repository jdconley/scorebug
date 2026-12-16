import ScorebugCore
import StoreKit
import SwiftUI

/// Home is the team's day: its one stream, today's matches, and the two jobs a phone takes on
/// match day (scoring and the camera). One team at a time; the team name switches teams.
struct HomeView: View {
    @ObservedObject var app: AppModel
    @ObservedObject var store: StoreModel
    @ObservedObject var film: FilmModel
    let camera: CameraModel
    @Environment(\.requestReview) private var requestReview
    @StateObject private var home = HomeModel()
    @State private var teamID: String?
    @State private var joining = false
    @State private var settings = false
    @State private var creatingTeam = false
    @State private var path = NavigationPath()
    @State private var reviewTask: Task<Void, Never>?

    enum Destination: Hashable { case team(String), recordings }

    init(app: AppModel, store: StoreModel, film: FilmModel, camera: CameraModel) {
        self.app = app
        self.store = store
        self.film = film
        self.camera = camera
        _teamID = State(initialValue: app.preferences.scheduleTeamId)
    }

    var body: some View {
        NavigationStack(path: $path) {
            Group {
                if let team = currentTeam, let access = app.access(teamId: team.id) {
                    ScheduleView(app: app, store: store, film: film, home: home, team: team, access: access, actions: actions)
                        .id(team.id)
                } else {
                    VStack(spacing: 16) {
                        ProgressView()
                        if let error = home.error ?? app.error {
                            Text(error).font(.callout).foregroundStyle(Theme.warn).multilineTextAlignment(.center)
                                .accessibilityIdentifier("home.error")
                        }
                    }
                    .padding(32).frame(maxWidth: .infinity, maxHeight: .infinity)
                }
            }
            .screenBackground()
            .toolbar(.hidden, for: .navigationBar)
            .navigationDestination(for: Destination.self) { destination in
                switch destination {
                case .team(let id): TeamView(app: app, store: store, teamId: id) { path = NavigationPath() }
                case .recordings: RecordingsView(film: film, preferences: app.preferences)
                }
            }
        }
        .sheet(isPresented: $joining) { JoinSheet(app: app) }
        .sheet(isPresented: $settings, onDismiss: { Task { await home.refresh(app) } }) {
            SettingsView(app: app, store: store, camera: camera)
        }
        .sheet(isPresented: $creatingTeam) {
            CreateTeamSheet(home: home, app: app) { id in show(id); path.append(Destination.team(id)) }
                .presentationDetents([.medium])
        }
        .task { await home.refresh(app) }
        .onAppear {
            // A first team just made on Welcome: show its page, where the invites are.
            if let id = app.teamToOpen { app.teamToOpen = nil; show(id); path.append(Destination.team(id)) }
            OrientationLock.set(.portrait, rotateTo: .portrait)
            scheduleReviewPromptIfReady()
        }
        .onDisappear {
            reviewTask?.cancel()
            reviewTask = nil
        }
        .onReceive(app.reviewPrompt.$hasPendingOpportunity) { _ in
            scheduleReviewPromptIfReady()
        }
        .onChange(of: path.isEmpty) { _, home in
            // Back from Team, where the YouTube channel may have changed.
            if home {
                Task { await self.home.loadChannels(app) }
                scheduleReviewPromptIfReady()
            } else {
                reviewTask?.cancel()
            }
        }
        .onChange(of: joining || settings || creatingTeam) { _, sheetOpen in
            if sheetOpen { reviewTask?.cancel() } else { scheduleReviewPromptIfReady() }
        }
        .onChange(of: app.teams) { old, new in
            // A team just joined or made: its day is the one to see.
            if !old.isEmpty, let added = new.first(where: { team in !old.contains { $0.id == team.id } }) { show(added.id) }
            Task { await home.loadChannels(app) }
        }
    }

    private var canPresentReviewPrompt: Bool {
        app.route == .home &&
            path.isEmpty &&
            !joining &&
            !settings &&
            !creatingTeam &&
            app.pendingLink == nil &&
            app.error == nil &&
            home.error == nil &&
            !film.canStop
    }

    private func scheduleReviewPromptIfReady() {
        guard app.reviewPrompt.isReadyToPrompt, canPresentReviewPrompt else { return }
        reviewTask?.cancel()
        reviewTask = Task { @MainActor in
            try? await Task.sleep(for: .milliseconds(1200))
            guard !Task.isCancelled, canPresentReviewPrompt, app.reviewPrompt.consumeIfReady() else { return }
            requestReview()
        }
    }

    /// The team picked last, else the first.
    private var currentTeam: TeamMembership? {
        app.teams.first { $0.id == teamID } ?? app.teams.first
    }

    private func show(_ id: String) {
        teamID = id
        app.preferences.scheduleTeamId = id
    }

    private var actions: ScheduleActions {
        ScheduleActions(
            teams: app.teams,
            switchTeam: { show($0) },
            join: { app.error = nil; joining = true },
            newTeam: app.isAdult ? { creatingTeam = true } : nil,
            settings: { settings = true },
            openTeam: { path.append(Destination.team($0)) },
            recordings: { path.append(Destination.recordings) })
    }
}

/// What the Schedule hands back to Home: switching teams and the screens Home presents.
struct ScheduleActions {
    let teams: [TeamMembership]
    let switchTeam: (String) -> Void
    let join: () -> Void
    let newTeam: (() -> Void)?
    let settings: () -> Void
    let openTeam: (String) -> Void
    let recordings: () -> Void
}

/// One team's day, top to bottom: the stream, today's matches, Recordings; Score and Camera
/// stay at the bottom edge.
private struct ScheduleView: View {
    @ObservedObject var app: AppModel
    @ObservedObject var store: StoreModel
    @ObservedObject var film: FilmModel
    @ObservedObject var home: HomeModel
    let team: TeamMembership
    let access: TeamAccess
    let actions: ScheduleActions
    @StateObject private var day: MatchDayModel
    @State private var editor: EditorRequest?
    @State private var deleting: MatchSnapshot?
    /// The phone that is the camera now, while Camera asks before taking over from it.
    @State private var takingOver: String?
    @State private var editMode: EditMode = .inactive

    init(app: AppModel, store: StoreModel, film: FilmModel, home: HomeModel, team: TeamMembership, access: TeamAccess, actions: ScheduleActions) {
        self.app = app
        self.store = store
        self.film = film
        self.home = home
        self.team = team
        self.access = access
        self.actions = actions
        _day = StateObject(wrappedValue: MatchDayModel(source: .team(access, teamName: team.name, role: team.role), boards: false))
    }

    var body: some View {
        List {
            Group {
                ScheduleHeader(team: team, actions: actions)
                    .padding(.bottom, 6)
                StreamCard(app: app, store: store, day: day, team: team, channel: home.channels[team.id],
                           openCamera: openCamera, beginCamera: { app.begin(.camera(access)) })
                if let problem = day.problem ?? home.error ?? app.error {
                    ProblemLine(text: problem)
                }
                ForEach(Array(sections.enumerated()), id: \.element.id) { index, section in
                    sectionHeader(section, isFirst: index == 0)
                        .padding(.top, index == 0 ? 14 : 18)
                    if section.isEmpty {
                        if app.isAdult {
                            EmptyDay(loaded: day.stream != nil, hasOtherDays: !day.matches.isEmpty) { add() }
                        } else if day.stream != nil {
                            Text("An adult on your team can add a match. Once it’s scheduled, tap Score to get started.")
                                .foregroundStyle(Theme.muted)
                        }
                    }
                    ForEach(section.playing, id: \.id) { row($0) }
                    ForEach(section.timed, id: \.id) { row($0) }
                    ForEach(section.untimed, id: \.id) { row($0) }
                        .onMove(perform: move)
                    ForEach(section.ended, id: \.id) { row($0) }
                }
                if app.isAdult {
                    Button(action: actions.recordings) { RowLabel(title: "Recordings", detail: recordingCount) }
                        .buttonStyle(.plain)
                        .accessibilityIdentifier("home.recordings")
                        .padding(.top, 14)
                }
            }
            .listRowBackground(Color.clear)
            .listRowSeparator(.hidden)
            .listRowInsets(EdgeInsets(top: 5, leading: 20, bottom: 5, trailing: 20))
        }
        .listStyle(.plain)
        .scrollContentBackground(.hidden)
        .environment(\.editMode, $editMode)
        .safeAreaInset(edge: .bottom, spacing: 0) { roleBar }
        .refreshable {
            await home.refresh(app)
            await day.refresh()
        }
        .task {
            await ControlPollSchedule.run(interval: { .seconds(2) }, poll: { await day.refresh() })
        }
        .onChange(of: team) { _, team in day.updateTeam(name: team.name, role: team.role) }
        .onChange(of: untimed.count) { _, count in if count < 2 { editMode = .inactive } }
        .sheet(item: $editor) { request in
            MatchEditorSheet(app: app, day: day, team: team, access: access, editing: request.match)
        }
        .confirmationDialog(deleting.map { "Delete \($0.title)?" } ?? "",
                            isPresented: Binding(get: { deleting != nil }, set: { if !$0 { deleting = nil } }),
                            titleVisibility: .visible, presenting: deleting) { match in
            Button("Delete match", role: .destructive) { Task { await day.delete(match.id) } }
        } message: { _ in Text("It comes off the schedule.") }
        .modifier(CameraTakeOverAlert(phone: $takingOver) { app.begin(.camera(access)) })
    }

    // MARK: Matches

    private var sections: [ScheduleSection] {
        ScheduleGrouping.sections(for: day.matches, onAirId: day.onAir?.id)
    }

    /// Upcoming at any time: their order is the team's to set, inside Today.
    private var untimed: [MatchSnapshot] {
        day.matches.filter { $0.status == .upcoming && $0.scheduledAt == nil }
    }

    private func sectionHeader(_ section: ScheduleSection, isFirst: Bool) -> some View {
        HStack(spacing: 8) {
            SectionLabel(section.title)
                .accessibilityIdentifier("schedule.section.\(section.id)")
            Spacer()
            if app.isAdult, section.isToday, untimed.count > 1 {
                Button(editMode.isEditing ? "Done" : "Reorder") {
                    withAnimation { editMode = editMode.isEditing ? .inactive : .active }
                }
                .font(.subheadline.weight(.semibold)).foregroundStyle(Theme.muted)
                .frame(minHeight: 44).padding(.horizontal, 6)
                .buttonStyle(.borderless)
                .accessibilityIdentifier("schedule.reorder")
            }
            if app.isAdult, isFirst, !section.isEmpty {
                Button { add() } label: {
                    Label("Add matches", systemImage: "plus")
                        .font(.subheadline.weight(.semibold)).foregroundStyle(Theme.text)
                        .padding(.horizontal, 14).frame(minHeight: 36)
                        .background(Theme.raised, in: Capsule())
                        .frame(minHeight: 44)
                }
                .buttonStyle(.borderless)
                .disabled(editMode.isEditing)
                .accessibilityIdentifier("schedule.addMatch")
            }
        }
    }

    private func row(_ match: MatchSnapshot) -> some View {
        let place = place(of: match)
        // Not disabled while reordering: that would take the drag handle with it.
        return Button { if !editMode.isEditing { score(match) } } label: { MatchRow(match: match, place: place) }
            .buttonStyle(MatchRowButtonStyle())
            .disabled(match.status == .ended)
            .accessibilityLabel(MatchRow.spoken(match, place: place))
            .accessibilityHint(match.status == .ended ? "" : "Opens the scorer")
            .accessibilityIdentifier("schedule.match.\(match.id)")
            .swipeActions(edge: .trailing, allowsFullSwipe: false) {
                if app.isAdult && match.status == .upcoming {
                    Button { deleting = match } label: { Label("Delete", systemImage: "trash") }.tint(Theme.live)
                    Button { edit(match) } label: { Label("Edit", systemImage: "pencil") }.tint(Color(hex: "#4B5563"))
                }
            }
            .contextMenu {
                if match.status != .ended {
                    Button { score(match) } label: { Label("Score", systemImage: "hand.tap") }
                }
                if app.isAdult && match.status == .upcoming {
                    Button { edit(match) } label: { Label("Edit", systemImage: "pencil") }
                    Button(role: .destructive) { deleting = match } label: { Label("Delete", systemImage: "trash") }
                }
            }
    }

    private func place(of match: MatchSnapshot) -> MatchRow.Place {
        if day.onAir?.id == match.id { return .onAir }
        if day.next?.id == match.id { return .next }
        switch match.status {
        case .active: return .playing
        case .ended: return .ended
        default: return .upcoming
        }
    }

    private func move(from source: IndexSet, to destination: Int) {
        var ids = untimed.map(\.id)
        ids.move(fromOffsets: source, toOffset: destination)
        Task { await day.move(ids) }
    }

    private func add() { day.problem = nil; editor = EditorRequest(match: nil) }
    private func edit(_ match: MatchSnapshot) { day.problem = nil; editor = EditorRequest(match: match) }

    /// The scorer, on this match rather than following the stream.
    private func score(_ match: MatchSnapshot) {
        app.matchToScore = match.id
        app.begin(.scorer(access))
    }

    // MARK: Roles

    private var roleBar: some View {
        HStack(spacing: 10) {
            Button { app.begin(.scorer(access)) } label: { Label("Score", systemImage: "hand.tap.fill") }
                .buttonStyle(BigButtonStyle(height: 56))
                .accessibilityHint("Scores the match on air, else the next one")
                .accessibilityIdentifier("schedule.score")
            if app.isAdult {
                Button(action: openCamera) { Label("Camera", systemImage: "video.fill") }
                    .buttonStyle(BigButtonStyle(kind: .surface, height: 56))
                    .accessibilityHint("Makes this phone the team's camera")
                    .accessibilityIdentifier("schedule.camera")
            }
        }
        .disabled(editMode.isEditing)
        .padding(.horizontal, 20).padding(.top, 12).padding(.bottom, 8)
        .frame(maxWidth: .infinity)
        .background {
            Theme.ground.ignoresSafeArea(edges: .bottom)
                .overlay(alignment: .top) { Theme.line.frame(height: 1) }
        }
    }

    /// Opens the camera, asking first when another phone is sending the stream's video.
    private func openCamera() {
        if let camera = day.cameraToTakeOver { takingOver = camera.deviceName } else { app.begin(.camera(access)) }
    }

    private var recordingCount: String {
        let count = film.recordings.filter { $0.status != .unavailable }.count
        return count == 1 ? "1 saved" : "\(count) saved"
    }
}

private struct EditorRequest: Identifiable {
    let match: MatchSnapshot?
    var id: String { match?.id ?? "new" }
}

/// The team (a menu to switch teams, join or make one), today's date, Team and Settings.
private struct ScheduleHeader: View {
    let team: TeamMembership
    let actions: ScheduleActions

    var body: some View {
        HStack(spacing: 10) {
            Menu {
                if actions.teams.count > 1 {
                    Section {
                        ForEach(actions.teams) { other in
                            Button { actions.switchTeam(other.id) } label: {
                                if other.id == team.id { Label(other.name, systemImage: "checkmark") } else { Text(other.name) }
                            }
                        }
                    }
                }
                Button(action: actions.join) { Label("Join with a code", systemImage: "person.badge.plus") }
                    .accessibilityIdentifier("home.join")
                if let newTeam = actions.newTeam {
                    Button(action: newTeam) { Label("New team", systemImage: "plus") }
                        .accessibilityIdentifier("home.newTeam")
                }
            } label: {
                HStack(spacing: 10) {
                    RoundedRectangle(cornerRadius: 3).fill(Theme.teamColor(team.color)).frame(width: 6, height: 40)
                    VStack(alignment: .leading, spacing: 0) {
                        HStack(spacing: 6) {
                            Text(team.name).font(Theme.score(28)).foregroundStyle(Theme.text)
                                .lineLimit(1).minimumScaleFactor(0.75)
                            Image(systemName: "chevron.down").font(.footnote.weight(.bold)).foregroundStyle(Theme.secondary)
                        }
                        Text(Date.now, format: .dateTime.weekday(.wide).month(.wide).day())
                            .font(.footnote.weight(.medium)).foregroundStyle(Theme.secondary)
                    }
                }
                .contentShape(Rectangle())
            }
            .accessibilityLabel("\(team.name), today")
            .accessibilityHint(actions.teams.count > 1 ? "Switches team, joins or makes one" : "Joins or makes a team")
            .accessibilityIdentifier("schedule.teamMenu")
            Spacer(minLength: 4)
            circle("person.2.fill", label: "Team") { actions.openTeam(team.id) }
                .accessibilityHint("Members, invites and YouTube")
                .accessibilityIdentifier("home.team.\(team.id)")
            circle("gearshape.fill", label: "Settings", action: actions.settings)
                .accessibilityIdentifier("home.settings")
        }
        .padding(.top, 8)
    }

    private func circle(_ symbol: String, label: String, action: @escaping () -> Void) -> some View {
        Button(action: action) {
            Image(systemName: symbol).font(.system(size: 17, weight: .semibold)).foregroundStyle(Theme.text)
                .frame(width: 44, height: 44).background(Theme.surface, in: Circle())
        }
        .buttonStyle(.borderless)
        .accessibilityLabel(label)
    }
}

private struct ProblemLine: View {
    let text: String
    var body: some View {
        Label(text, systemImage: "exclamationmark.triangle.fill")
            .font(.callout.weight(.medium)).foregroundStyle(Theme.warn)
            .fixedSize(horizontal: false, vertical: true)
            .padding(.horizontal, 4)
            .accessibilityIdentifier("home.error")
    }
}

/// No matches today: one clear way to add the first.
private struct EmptyDay: View {
    let loaded: Bool
    var hasOtherDays = false
    let add: () -> Void
    var body: some View {
        VStack(alignment: .leading, spacing: 14) {
            if loaded {
                VStack(alignment: .leading, spacing: 3) {
                    Text(hasOtherDays ? "No matches today" : "No matches yet").font(.headline).foregroundStyle(Theme.text)
                    Text("Add the day's matches, or start one now.")
                        .font(.subheadline).foregroundStyle(Theme.secondary)
                        .fixedSize(horizontal: false, vertical: true)
                }
                Button(action: add) { Label("Add matches", systemImage: "plus") }
                    .buttonStyle(BigButtonStyle(height: 50))
                    .accessibilityIdentifier("schedule.addMatch")
            } else {
                ProgressView().frame(maxWidth: .infinity, minHeight: 80)
            }
        }
        .padding(16)
        .frame(maxWidth: .infinity, alignment: .leading)
        .background(Theme.surface, in: RoundedRectangle(cornerRadius: 16, style: .continuous))
    }
}

/// A row that pushes another screen: "Recordings   3 saved ›".
struct RowLabel: View {
    let title: String
    var detail: String? = nil
    var body: some View {
        HStack {
            Text(title).font(.body.weight(.semibold))
            Spacer()
            if let detail { Text(detail).font(.subheadline.weight(.medium)).foregroundStyle(Theme.secondary) }
            Image(systemName: "chevron.right").font(.footnote.weight(.semibold)).foregroundStyle(Theme.secondary)
        }
        .padding(16).frame(minHeight: 56)
        .background(Theme.surface, in: RoundedRectangle(cornerRadius: 16, style: .continuous))
        .contentShape(Rectangle())
    }
}
