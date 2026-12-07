import ScorebugCore
import SwiftUI

/// Home is the team's day: its one stream, today's matches, and the two jobs a phone takes on
/// match day (scoring and the camera). One team at a time; the team name switches teams.
struct HomeView: View {
    @ObservedObject var app: AppModel
    @ObservedObject var film: FilmModel
    let camera: CameraModel
    @StateObject private var home = HomeModel()
    @State private var teamID: String?
    @State private var joining = false
    @State private var settings = false
    @State private var creatingTeam = false
    @State private var path = NavigationPath()

    enum Destination: Hashable { case team(String), recordings }

    var body: some View {
        NavigationStack(path: $path) {
            Group {
                if let team = currentTeam, let access = app.access(teamId: team.id) {
                    ScheduleView(app: app, film: film, home: home, team: team, access: access, actions: actions)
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
                case .team(let id): TeamView(app: app, teamId: id) { path = NavigationPath() }
                case .recordings: RecordingsView(film: film, preferences: app.preferences)
                }
            }
        }
        .sheet(isPresented: $joining) { JoinSheet(app: app) }
        .sheet(isPresented: $settings) { SettingsSheet(app: app, camera: camera) }
        .sheet(isPresented: $creatingTeam) {
            CreateTeamSheet(home: home, app: app) { id in show(id); path.append(Destination.team(id)) }
                .presentationDetents([.medium])
        }
        .task { await home.refresh(app) }
        .onAppear {
            teamID = app.preferences.scheduleTeamId
            // A first team just made on Welcome: show its page, where the invites are.
            if let id = app.teamToOpen { app.teamToOpen = nil; show(id); path.append(Destination.team(id)) }
            OrientationLock.set(.portrait, rotateTo: .portrait)
        }
        .onChange(of: path.isEmpty) { _, home in
            // Back from Team, where the YouTube channel may have changed.
            if home { Task { await self.home.loadChannels(app) } }
        }
        .onChange(of: app.teams) { old, new in
            // A team just joined or made: its day is the one to see.
            if !old.isEmpty, let added = new.first(where: { team in !old.contains { $0.id == team.id } }) { show(added.id) }
            Task { await home.loadChannels(app) }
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
            newTeam: { creatingTeam = true },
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
    let newTeam: () -> Void
    let settings: () -> Void
    let openTeam: (String) -> Void
    let recordings: () -> Void
}

/// One team's day, top to bottom: the stream, today's matches, Recordings; Score and Camera
/// stay at the bottom edge.
private struct ScheduleView: View {
    @ObservedObject var app: AppModel
    @ObservedObject var film: FilmModel
    @ObservedObject var home: HomeModel
    let team: TeamMembership
    let access: TeamAccess
    let actions: ScheduleActions
    @StateObject private var day: MatchDayModel
    @State private var editor: EditorRequest?
    @State private var deleting: MatchSnapshot?
    @State private var editMode: EditMode = .inactive

    init(app: AppModel, film: FilmModel, home: HomeModel, team: TeamMembership, access: TeamAccess, actions: ScheduleActions) {
        self.app = app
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
                StreamCard(day: day, team: team, channel: home.channels[team.id])
                if let problem = day.problem ?? home.error ?? app.error {
                    ProblemLine(text: problem)
                }
                todayHeader.padding(.top, 14)
                if day.matches.isEmpty {
                    EmptyDay(loaded: day.stream != nil) { add() }
                }
                ForEach(playing, id: \.id) { row($0) }
                ForEach(upcoming, id: \.id) { row($0) }
                    .onMove(perform: move)
                ForEach(ended, id: \.id) { row($0) }
                Button(action: actions.recordings) { RowLabel(title: "Recordings", detail: recordingCount) }
                    .buttonStyle(.plain)
                    .accessibilityIdentifier("home.recordings")
                    .padding(.top, 14)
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
        .onChange(of: upcoming.count) { _, count in if count < 2 { editMode = .inactive } }
        .sheet(item: $editor) { request in
            MatchEditorSheet(app: app, day: day, team: team, access: access, editing: request.match)
        }
        .confirmationDialog(deleting.map { "Delete \($0.title)?" } ?? "",
                            isPresented: Binding(get: { deleting != nil }, set: { if !$0 { deleting = nil } }),
                            titleVisibility: .visible, presenting: deleting) { match in
            Button("Delete match", role: .destructive) { Task { await day.delete(match.id) } }
        } message: { _ in Text("It comes off the schedule.") }
    }

    // MARK: Matches

    /// Started, not ended: the one on air first.
    private var playing: [MatchSnapshot] {
        let active = day.matches.filter { $0.status == .active }
        return active.filter { day.onAir?.id == $0.id } + active.filter { day.onAir?.id != $0.id }
    }
    private var upcoming: [MatchSnapshot] { day.matches.filter { $0.status == .upcoming } }
    private var ended: [MatchSnapshot] { day.matches.filter { $0.status == .ended } }

    private var todayHeader: some View {
        HStack(spacing: 8) {
            SectionLabel("Today")
            Spacer()
            if upcoming.count > 1 {
                Button(editMode.isEditing ? "Done" : "Reorder") {
                    withAnimation { editMode = editMode.isEditing ? .inactive : .active }
                }
                .font(.subheadline.weight(.semibold)).foregroundStyle(Theme.muted)
                .frame(minHeight: 44).padding(.horizontal, 6)
                .buttonStyle(.borderless)
                .accessibilityIdentifier("schedule.reorder")
            }
            if !day.matches.isEmpty {
                Button { add() } label: {
                    Label("Add match", systemImage: "plus")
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
        return Button { score(match) } label: { MatchRow(match: match, place: place) }
            .buttonStyle(MatchRowButtonStyle())
            .disabled(match.status == .ended || editMode.isEditing)
            .accessibilityLabel(MatchRow.spoken(match, place: place))
            .accessibilityHint(match.status == .ended ? "" : "Opens the scorer")
            .accessibilityIdentifier("schedule.match.\(match.id)")
            .swipeActions(edge: .trailing, allowsFullSwipe: false) {
                if match.status == .upcoming {
                    Button { deleting = match } label: { Label("Delete", systemImage: "trash") }.tint(Theme.live)
                    Button { edit(match) } label: { Label("Edit", systemImage: "pencil") }.tint(Color(hex: "#4B5563"))
                }
            }
            .contextMenu {
                if match.status != .ended {
                    Button { score(match) } label: { Label("Score", systemImage: "hand.tap") }
                }
                if match.status == .upcoming {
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
        var ids = upcoming.map(\.id)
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
            Button { app.begin(.camera(access)) } label: { Label("Camera", systemImage: "video.fill") }
                .buttonStyle(BigButtonStyle(kind: .surface, height: 56))
                .accessibilityHint("Makes this phone the team's camera")
                .accessibilityIdentifier("schedule.camera")
        }
        .disabled(editMode.isEditing)
        .padding(.horizontal, 20).padding(.top, 12).padding(.bottom, 8)
        .frame(maxWidth: .infinity)
        .background {
            Theme.ground.ignoresSafeArea(edges: .bottom)
                .overlay(alignment: .top) { Theme.line.frame(height: 1) }
        }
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
                Section {
                    ForEach(actions.teams) { other in
                        Button { actions.switchTeam(other.id) } label: {
                            if other.id == team.id { Label(other.name, systemImage: "checkmark") } else { Text(other.name) }
                        }
                    }
                }
                Button(action: actions.join) { Label("Join with a code", systemImage: "person.badge.plus") }
                    .accessibilityIdentifier("home.join")
                Button(action: actions.newTeam) { Label("New team", systemImage: "plus") }
                    .accessibilityIdentifier("home.newTeam")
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

/// The team's one stream: start it, see how it's doing, share it, end it.
private struct StreamCard: View {
    @ObservedObject var day: MatchDayModel
    let team: TeamMembership
    /// Outer nil: not read yet. Inner nil: no channel set.
    let channel: TeamYouTube??
    @State private var confirmEnd = false

    private var stream: TeamStreamView? { day.stream }
    private var state: StreamState { stream?.state ?? .off }
    private var running: Bool { state == .starting || state == .live }

    var body: some View {
        VStack(alignment: .leading, spacing: 14) {
            statusLine
            VStack(spacing: 0) {
                cameraRow
                Theme.line.frame(height: 1)
                youtubeRow
                if running, day.isOwner {
                    Theme.line.frame(height: 1)
                    showCameraRow
                }
            }
            .padding(.horizontal, 14)
            .background(Theme.raised, in: RoundedRectangle(cornerRadius: 14, style: .continuous))
            if let note = channelNote, !running {
                Label(note, systemImage: "exclamationmark.triangle.fill")
                    .font(.footnote.weight(.medium)).foregroundStyle(Theme.warn)
                    .fixedSize(horizontal: false, vertical: true)
                    .accessibilityIdentifier("home.channelNote")
            }
            action
        }
        .padding(16)
        .background(Theme.surface, in: RoundedRectangle(cornerRadius: 20, style: .continuous))
        .overlay {
            if running {
                RoundedRectangle(cornerRadius: 20, style: .continuous).stroke(Theme.live.opacity(0.55), lineWidth: 1.5)
            }
        }
        .confirmationDialog("End the stream?", isPresented: $confirmEnd, titleVisibility: .visible) {
            Button("End stream", role: .destructive) { Task { await day.endStream() } }
                .accessibilityIdentifier("schedule.endStream.confirm")
        } message: {
            Text("Viewers see it end. The schedule and scores stay.")
        }
    }

    // MARK: Status

    @ViewBuilder private var statusLine: some View {
        HStack(alignment: .center, spacing: 10) {
            StreamPill(state: state)
            if state == .live, let health = stream?.health {
                HealthLabel(health: health)
            } else {
                Text(stateDetail).font(.subheadline.weight(.medium)).foregroundStyle(Theme.secondary).lineLimit(1)
            }
            Spacer(minLength: 4)
            if running, let endsAt = stream?.endsAt { ends(endsAt) }
        }
        .accessibilityElement(children: .combine)
        .accessibilityIdentifier("schedule.streamState")
    }

    private var stateDetail: String {
        switch state {
        case .off: "One stream all day"
        case .starting: "Getting ready"
        case .ending: "Ending"
        case .live: "No signal yet"
        case .unknown: "Update Scorebug"
        }
    }

    @ViewBuilder private func ends(_ endsAt: Date) -> some View {
        if stream?.endingSoon == true {
            HStack(spacing: 8) {
                TimelineView(.periodic(from: .now, by: 30)) { context in
                    Text("Ends in \(max(1, Int((endsAt.timeIntervalSince(context.date) / 60).rounded(.up)))) min")
                        .font(.footnote.weight(.semibold)).foregroundStyle(Theme.warn).monospacedDigit()
                }
                if day.isOwner {
                    Button("Extend") { Task { await day.extendStream() } }
                        .font(.footnote.weight(.bold)).foregroundStyle(Theme.ground)
                        .padding(.horizontal, 12).frame(minHeight: 30)
                        .background(Theme.warn, in: Capsule())
                        .frame(minHeight: 44)
                        .buttonStyle(.borderless)
                        .disabled(day.busy)
                        .accessibilityHint("Two more hours")
                        .accessibilityIdentifier("schedule.extendStream")
                }
            }
        } else {
            Text("Ends \(endsAt.formatted(date: .omitted, time: .shortened))")
                .font(.footnote.weight(.medium)).foregroundStyle(Theme.secondary).lineLimit(1)
        }
    }

    // MARK: Rows

    private var cameraRow: some View {
        DetailRow(symbol: "video.fill", title: "Camera") {
            if let camera = stream?.camera {
                Text(camera.deviceName).foregroundStyle(Theme.text)
            } else {
                Text("No camera").foregroundStyle(running ? Theme.warn : Theme.secondary)
            }
        }
        .accessibilityIdentifier("schedule.cameraName")
    }

    private var youtubeRow: some View {
        DetailRow(symbol: "play.rectangle.fill", title: "YouTube") {
            if let youtube = stream?.youtube, let url = youtube.url {
                ShareLink(item: url, subject: Text("Watch \(team.name) live"),
                          message: Text("Watch \(team.name) live on YouTube: \(url.absoluteString)")) {
                    Label("Share link", systemImage: "square.and.arrow.up")
                        .font(.subheadline.weight(.semibold)).foregroundStyle(Theme.text)
                        .padding(.horizontal, 12).frame(minHeight: 32)
                        .background(Theme.surface, in: Capsule())
                        .frame(minHeight: 44)
                }
                .buttonStyle(.borderless)
                .accessibilityLabel("Share the YouTube link")
                .accessibilityIdentifier("schedule.share")
            } else {
                Text(channelName).foregroundStyle(channelMissing && team.isOwner ? Theme.warn : Theme.secondary)
            }
        }
    }

    private var showCameraRow: some View {
        Toggle(isOn: Binding(get: { stream?.showCameraBetweenMatches ?? false },
                             set: { on in Task { await day.setShowCamera(on) } })) {
            VStack(alignment: .leading, spacing: 2) {
                Text("Show camera between matches").font(.subheadline.weight(.medium)).foregroundStyle(Theme.text)
                Text("Off: a card with the next match").font(.footnote).foregroundStyle(Theme.secondary)
            }
        }
        .tint(Theme.ok)
        .disabled(day.busy)
        .padding(.vertical, 10)
        .accessibilityIdentifier("schedule.showCamera")
    }

    private var channelName: String {
        guard case .some(let current) = channel else { return "" }
        guard let current else { return team.isOwner ? "Connect in Team" : "Not connected" }
        return current.channelTitle
    }

    private var channelMissing: Bool { if case .some(.none) = channel { true } else { false } }

    /// A channel problem worth seeing before the gym.
    private var channelNote: String? {
        guard case .some(let current) = channel, let current else { return nil }
        switch current.status {
        case .ready: return nil
        case .liveDisabled: return "\(current.channelTitle) can't live stream yet (YouTube's 24-hour wait)."
        case .needsReconnect: return team.isOwner ? "YouTube needs reconnecting. Open Team." : "Ask your team owner to reconnect YouTube."
        }
    }

    // MARK: Action

    @ViewBuilder private var action: some View {
        switch state {
        case .off, .unknown:
            Button { Task { await day.startStream() } } label: {
                if day.busy { ProgressView().tint(.white) } else { Label("Start stream", systemImage: "dot.radiowaves.left.and.right") }
            }
            .buttonStyle(BigButtonStyle(kind: .live, height: 56))
            .disabled(day.busy || state == .unknown)
            .accessibilityIdentifier("schedule.startStream")
        case .starting, .live:
            if day.canEndStream {
                Button { confirmEnd = true } label: { Text("End stream") }
                    .buttonStyle(BigButtonStyle(kind: .destructive, height: 48))
                    .disabled(day.busy)
                    .accessibilityIdentifier("schedule.endStream")
            }
        case .ending:
            EmptyView()
        }
    }
}

/// "LIVE" in red, or the stream's other states, quieter.
private struct StreamPill: View {
    let state: StreamState
    var body: some View {
        HStack(spacing: 6) {
            switch state {
            case .live: Circle().fill(.white).frame(width: 7, height: 7)
            case .starting, .ending: ProgressView().controlSize(.mini).tint(Theme.text)
            default: EmptyView()
            }
            Text(label).font(.footnote.weight(.bold)).kerning(1)
        }
        .foregroundStyle(state == .live ? .white : Theme.text)
        .padding(.horizontal, 10).frame(height: 26)
        .background(state == .live ? Theme.live : Theme.raised, in: RoundedRectangle(cornerRadius: 6, style: .continuous))
        .accessibilityLabel(spoken)
    }
    private var label: String {
        switch state {
        case .live: "LIVE"
        case .starting: "STARTING"
        case .ending: "ENDING"
        case .off, .unknown: "OFF"
        }
    }
    private var spoken: String {
        switch state {
        case .live: "Stream live"
        case .starting: "Stream starting"
        case .ending: "Stream ending"
        case .off, .unknown: "Stream off"
        }
    }
}

/// A dot and a word for how viewers are getting the stream: "Good · 1080p".
struct HealthLabel: View {
    let health: StreamHealth
    var body: some View {
        HStack(spacing: 6) {
            StatusDot(color: color)
            Text(text).font(.subheadline.weight(.semibold)).foregroundStyle(Theme.text).lineLimit(1)
        }
        .accessibilityLabel("Stream health \(text)")
    }
    private var color: Color {
        switch health.status {
        case .good: Theme.ok
        case .fair: Theme.warn
        case .poor: Theme.live
        case .offline, .unknown: Theme.secondary
        }
    }
    private var text: String {
        let word: String
        switch health.status {
        case .good: word = "Good"
        case .fair: word = "Fair"
        case .poor: word = "Poor"
        case .offline, .unknown: return "No signal"
        }
        return health.rung.map { "\(word) · \($0.label)" } ?? word
    }
}

/// "Camera      Riley's iPhone" inside the stream card.
private struct DetailRow<Value: View>: View {
    let symbol: String
    let title: String
    @ViewBuilder let value: Value
    var body: some View {
        HStack(spacing: 10) {
            Image(systemName: symbol).font(.system(size: 14, weight: .semibold)).foregroundStyle(Theme.secondary)
                .frame(width: 20).accessibilityHidden(true)
            Text(title).font(.subheadline.weight(.medium)).foregroundStyle(Theme.muted)
            Spacer(minLength: 8)
            value.font(.subheadline.weight(.semibold)).lineLimit(1).truncationMode(.middle)
        }
        .frame(minHeight: 48)
        .accessibilityElement(children: .combine)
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
    let add: () -> Void
    var body: some View {
        VStack(alignment: .leading, spacing: 14) {
            if loaded {
                VStack(alignment: .leading, spacing: 3) {
                    Text("No matches yet").font(.headline).foregroundStyle(Theme.text)
                    Text("Add the day's matches, or start one now.")
                        .font(.subheadline).foregroundStyle(Theme.secondary)
                        .fixedSize(horizontal: false, vertical: true)
                }
                Button(action: add) { Label("Add match", systemImage: "plus") }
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

/// Dims a match card while pressed.
private struct MatchRowButtonStyle: ButtonStyle {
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
                } else if let time = match.scheduledAt {
                    Text(Self.time(time)).font(.footnote.weight(.semibold)).foregroundStyle(Theme.muted).monospacedDigit()
                    if let day = Self.day(time) { Text(day).font(.caption).foregroundStyle(Theme.secondary) }
                }
            case .upcoming:
                if let time = match.scheduledAt {
                    Text(Self.time(time)).font(Theme.score(19)).foregroundStyle(Theme.text).monospacedDigit()
                        .lineLimit(1).minimumScaleFactor(0.8)
                    if let day = Self.day(time) { Text(day).font(.caption).foregroundStyle(Theme.secondary) }
                } else {
                    Text("Any time").font(.footnote.weight(.medium)).foregroundStyle(Theme.secondary)
                }
            case .ended:
                Tag(text: SetPointFlow.isDecided(match) ? "FINAL" : "ENDED", foreground: Theme.secondary, background: Theme.surface)
            }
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

    /// "Tue" for a match not today.
    static func day(_ date: Date) -> String? {
        Calendar.current.isDateInToday(date) ? nil
            : Calendar.current.isDateInTomorrow(date) ? "Tomorrow" : date.formatted(.dateTime.weekday(.abbreviated))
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
