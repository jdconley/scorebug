import ScorebugCore
import SwiftUI

/// Scoring the team's matches one after another, or one match joined with a code. Portrait.
/// Top to bottom: leave, the stream's status and the menu; the match header with connection /
/// sync state and the match picker; for a team member, the camera's picture (shut to one row,
/// or open no taller than 180 pt); any sticky discard notice or problem; then the two
/// team-colored halves (left and right as the court is filmed) once the match has started, or,
/// between matches, the next match with Start match.
struct ScorerScreen: View {
    @ObservedObject var app: AppModel
    @ObservedObject var watch: PhoneWatchLink
    @StateObject private var day: MatchDayModel
    @State private var confirmLeave = false
    @State private var confirmEndStream = false
    @State private var recapSawStream = false
    @State private var endingStream = false
    @State private var question: MatchQuestion?
    @State private var sharingLink = false
    @State private var watching = false

    init(app: AppModel, source: MatchDayModel.Source, watch: PhoneWatchLink) {
        self.app = app
        self.watch = watch
        _day = StateObject(wrappedValue: MatchDayModel(source: source, guestSession: app.account?.token))
    }

    private var isGuest: Bool { if case .guest = day.source { true } else { false } }
    /// The team, for a member: its watch link and the camera's picture.
    private var team: TeamMembership? {
        guard case .team(let access, _, _) = day.source else { return nil }
        return app.teams.first { $0.id == access.teamId }
    }

    var body: some View {
        VStack(alignment: .leading, spacing: 12) {
            topBar
            if let match = day.selected {
                MatchPicker(day: day, match: match, isGuest: isGuest)
            }
            if case .team(let access, _, _) = day.source, let endpoint = try? ScoringEndpoint(access.endpoint) {
                ScorerCameraPreview(access: access, endpoint: endpoint, cameraName: day.stream?.camera?.deviceName,
                                    canWatch: day.stream?.state == .live && team != nil) { watching = true }
            }
            if let message = day.problem, !day.problemIsConnection {
                ProblemNote(text: message).accessibilityIdentifier("scorer.dayProblem")
            }
            content
        }
        .padding(.horizontal, 16).padding(.bottom, 12)
        .screenBackground()
        .overlay { if let board = day.board { BoardPrompts(board: board, recap: scorerRecap, done: done) } }
        .confirmationDialog("End the team stream?", isPresented: $confirmEndStream, titleVisibility: .visible) {
            Button("End stream", role: .destructive) { Task { await day.endStream() } }
                .accessibilityIdentifier("scorer.endStream.confirm")
            Button("Cancel", role: .cancel) {}
        } message: {
            Text("Viewers will see the stream end. Any phone filming keeps recording locally.")
        }
        .confirmationDialog("Stop scoring on this phone?", isPresented: $confirmLeave, titleVisibility: .visible) {
            Button("Stop scoring", role: .destructive) { app.finish() }
        } message: {
            Text(isGuest ? "You can join again with the same code." : "The team's matches carry on.")
        }
        .matchQuestions(day, $question, id: "scorer")
        .sheet(isPresented: $sharingLink) {
            if let team { WatchLinkSheet(app: app, team: team, base: app.server.url, canEdit: team.isOwner) }
        }
        .fullScreenCover(isPresented: $watching) {
            if let team {
                WatchStreamView(url: team.watchPlayerURL(base: app.server.url), link: team.watchURL(base: app.server.url), title: team.name)
            }
        }
        .task {
            OrientationLock.set(.portrait, rotateTo: .portrait)
            day.feedback = { Haptics.play($0) }
            day.onLayoutChange = { app.saveLayout($0) }
            updateTeam()
            // A match tapped on the Schedule, rather than the one the stream follows.
            if let id = app.matchToScore { app.matchToScore = nil; day.select(id) }
            watch.follow(day)
            await ControlPollSchedule.run(interval: { .seconds(2) }, poll: { await day.refresh() })
        }
        .onChange(of: app.teams) { _, _ in updateTeam() }
        .onChange(of: day.board?.isEnded) { _, ended in
            if ended == true {
                if let matchId = day.board?.gameId {
                    app.reviewPrompt.record(.matchCompleted(id: matchId))
                }
                recapSawStream = !isGuest && (day.stream?.state == .live || day.stream?.state == .starting || day.stream?.state == .ending)
            } else {
                recapSawStream = false
                endingStream = false
            }
        }
        .onDisappear { watch.unfollow(day) }
    }

    private func updateTeam() {
        guard case .team(let access, _, _) = day.source, let team = app.teams.first(where: { $0.id == access.teamId }) else { return }
        day.updateTeam(name: team.name, role: team.role)
    }

    /// A finished match: a guest is done; a team scorer goes on to the next match.
    private func done() { if isGuest { app.finish() } else { day.select(nil) } }

    private var scorerRecap: MatchOverRecap? {
        guard !isGuest else { return nil }
        let streamState = day.stream?.state
        let streamActive = streamState == .live || streamState == .starting || streamState == .ending
        guard recapSawStream || streamActive else { return nil }
        let streamRecap = MatchOverRecap.Stream(
            state: {
                if endingStream && (streamState == .live || streamState == .starting) { return .ending }
                switch streamState {
                case .live:
                    return .live(cameraName: day.stream?.camera?.deviceName, isCameraHere: false)
                case .starting:
                    return .starting
                case .ending:
                    return .ending
                case .off, .unknown, nil:
                    return .off
                }
            }(),
            canEnd: day.canEndStream,
            end: {
                endingStream = true
                Task { await day.endStream(); endingStream = false }
            }
        )
        return MatchOverRecap(
            nextMatch: day.nextUpcoming,
            camera: nil,
            stream: streamRecap,
            stopAll: {
                endingStream = true
                Task { await day.endStream(); endingStream = false }
            },
            leave: nil
        )
    }

    // MARK: Top bar

    private var topBar: some View {
        HStack(spacing: 10) {
            circle("xmark") { confirmLeave = true }
                .accessibilityLabel("Leave")
                .accessibilityIdentifier("scorer.leave")
            Spacer(minLength: 4)
            if let stream = day.stream {
                if let board = day.board {
                    BoardStreamChip(board: board, stream: stream)
                } else if !day.problemIsConnection {
                    StreamChip(stream: stream)
                }
            }
            Spacer(minLength: 4)
            menu
        }
        .padding(.top, 8)
    }

    /// Swap sides, End set and End match while scoring, and the team's watch link.
    @ViewBuilder private var menu: some View {
        let board = day.board.flatMap { $0.isActive ? $0 : nil }
        #if DEBUG
        let hasDebug = OfflineDebugSwitch.enabled
        #else
        let hasDebug = false
        #endif
        if board != nil || team != nil || day.canEndStream || hasDebug {
            Menu {
                if let board {
                    Button { board.swapSides() } label: { Label("Switch sides", systemImage: "arrow.left.arrow.right") }
                        .accessibilityIdentifier("scorer.swap")
                    Button { question = .endSet } label: { Label("End set", systemImage: "flag.checkered") }
                        .disabled(!board.canEndSet)
                        .accessibilityIdentifier("scorer.endSet")
                    Button(role: .destructive) { question = .endMatch } label: { Label("End match", systemImage: "stop.circle") }
                        .accessibilityIdentifier("scorer.endMatch")
                }
                if day.canEndStream {
                    Button(role: .destructive) { confirmEndStream = true } label: {
                        Label("End team stream", systemImage: "dot.radiowaves.left.and.right")
                    }
                    .accessibilityIdentifier("scorer.endStream")
                }
                if team != nil {
                    WatchLinkMenuItem { sharingLink = true }.accessibilityIdentifier("scorer.watchLink")
                }
                #if DEBUG
                if OfflineDebugSwitch.enabled {
                    Button { OfflineDebugSwitch.toggle() } label: {
                        Label(DebugOfflineSwitch.isOffline ? "Go online (Debug)" : "Go offline (Debug)",
                              systemImage: DebugOfflineSwitch.isOffline ? "wifi" : "wifi.slash")
                    }
                    .accessibilityIdentifier("debug.offlineSwitch")
                }
                #endif
            } label: {
                circleFace("ellipsis")
            }
            .accessibilityLabel("More")
            .accessibilityIdentifier("scorer.menu")
        } else {
            Color.clear.frame(width: 44, height: 44).accessibilityHidden(true)
        }
    }

    private func circle(_ symbol: String, action: @escaping () -> Void) -> some View {
        Button(action: action) { circleFace(symbol) }.buttonStyle(.borderless)
    }

    private func circleFace(_ symbol: String) -> some View {
        Image(systemName: symbol).font(.system(size: 17, weight: .semibold)).foregroundStyle(Theme.text)
            .frame(width: 44, height: 44)
            .background(Theme.surface, in: Circle())
            .overlay { Circle().stroke(Theme.line, lineWidth: 1) }
            .contentShape(Circle())
    }

    // MARK: Content

    @ViewBuilder private var content: some View {
        if let board = day.board {
            ScoringBoard(board: board) { if !isGuest { day.select(board.gameId) } }
        } else if let match = day.selected, match.status == .upcoming {
            betweenMatches(match)
        } else if day.selected == nil, day.stream != nil {
            Spacer(minLength: 0)
            EmptyScorer()
            Spacer(minLength: 0)
        } else {
            Spacer(minLength: 0)
            ProgressView().tint(Theme.secondary).frame(maxWidth: .infinity)
            Spacer(minLength: 0)
        }
    }
}

extension ScorerScreen {
    /// The selected match with Start match, then the rest of the day still to play.
    private func betweenMatches(_ match: MatchSnapshot) -> some View {
        let others = day.matches.filter { $0.status == .upcoming && $0.id != match.id }
        return ScrollView {
            VStack(alignment: .leading, spacing: 12) {
                NextMatchCard(match: match, isNext: day.stream.map(match.isNext) ?? true, stillGoing: day.stillGoing,
                              streaming: day.stream?.state == .live || day.stream?.state == .starting, busy: day.busy) {
                    MatchQuestion.start(day, asking: $question)
                }
                if !isGuest, !others.isEmpty {
                    SectionLabel("Other matches").padding(.top, 10)
                    ForEach(others, id: \.id) { other in
                        let place: MatchRow.Place = day.stream.map(other.isNext) == true ? .next : .upcoming
                        Button { day.select(other.id) } label: { MatchRow(match: other, place: place) }
                            .buttonStyle(MatchRowButtonStyle())
                            .accessibilityLabel(MatchRow.spoken(other, place: place))
                            .accessibilityHint("Picks this match to score")
                            .accessibilityIdentifier("scorer.match.\(other.id)")
                    }
                }
            }
            .padding(.bottom, 8)
        }
        .scrollIndicators(.hidden)
    }
}

// MARK: Camera

/// The camera's picture for a team member, polled twice a second while it's open.
private struct ScorerCameraPreview: View {
    @StateObject private var model: CameraPreviewModel
    let cameraName: String?
    let canWatch: Bool
    let watch: () -> Void

    init(access: TeamAccess, endpoint: ScoringEndpoint, cameraName: String?, canWatch: Bool, watch: @escaping () -> Void) {
        _model = StateObject(wrappedValue: CameraPreviewModel(access: access, fps: 2, client: {
            MatchHTTPClient(endpoint: endpoint).team($0.teamId)
        }))
        self.cameraName = cameraName
        self.canWatch = canWatch
        self.watch = watch
    }

    var body: some View {
        CameraPreviewPanel(model: model, cameraName: cameraName, canWatch: canWatch, watch: watch)
    }
}

// MARK: Match picker

/// The match this phone scores: status and connection / sync badge on top, then its teams.
/// A team scorer picks any match not over; a guest has its one match.
private struct MatchPicker: View {
    @ObservedObject var day: MatchDayModel
    let match: MatchSnapshot
    let isGuest: Bool

    var body: some View {
        if match.status == .upcoming, !isGuest {
            HStack(spacing: 8) {
                pickerMenu { quietFace }
                Spacer(minLength: 6)
                syncBadge
            }
        } else {
            VStack(alignment: .leading, spacing: 4) {
                if match.status != .upcoming {
                    HStack(spacing: 8) {
                        tag
                        Text(Self.detail(match))
                            .font(.footnote.weight(.medium))
                            .foregroundStyle(Theme.secondary)
                            .lineLimit(1)
                            .truncationMode(.tail)
                        Spacer(minLength: 6)
                        syncBadge
                    }
                }
                if isGuest {
                    titleRow(chevron: false)
                        .accessibilityElement(children: .combine)
                        .accessibilityIdentifier("scorer.match")
                } else {
                    pickerMenu { titleRow(chevron: true) }
                }
            }
            .frame(maxWidth: .infinity, alignment: .leading)
        }
    }

    @ViewBuilder private var syncBadge: some View {
        if let board = day.board {
            BoardSyncBadge(board: board, identifier: "scorer.connection")
        } else {
            SyncStatusBadge(connection: day.problemIsConnection ? .offline : .online, queued: 0, identifier: "scorer.connection")
        }
    }

    private func pickerMenu<LabelContent: View>(@ViewBuilder label: () -> LabelContent) -> some View {
        Menu {
            ForEach(day.matches.filter { $0.status != .ended }, id: \.id) { item in
                Button { day.select(item.id) } label: {
                    if item.id == match.id { Label(item.title, systemImage: "checkmark") } else { Text(item.title) }
                    Text(Self.subtitle(item, stream: day.stream))
                }
            }
        } label: {
            label()
        }
        .disabled(day.matches.allSatisfy { $0.status == .ended })
        .accessibilityLabel(match.status == .upcoming ? "Choose match" : match.title)
        .accessibilityValue(match.status == .upcoming ? match.title : Self.subtitle(match, stream: day.stream))
        .accessibilityHint("Picks the match to score")
        .accessibilityIdentifier("scorer.picker")
    }

    private func titleRow(chevron: Bool) -> some View {
        HStack(spacing: 8) {
            bar(.team1)
            Text("\(match.teams.home.shortName) vs \(match.teams.away.shortName)")
                .font(Theme.score(28)).foregroundStyle(Theme.text)
                .lineLimit(1).minimumScaleFactor(0.7)
            bar(.team2)
            if chevron {
                Image(systemName: "chevron.down").font(.footnote.weight(.bold)).foregroundStyle(Theme.secondary)
            }
            Spacer(minLength: 0)
        }
        .frame(maxWidth: .infinity, alignment: .leading)
        .contentShape(Rectangle())
    }

    /// "Choose match ▾", small.
    private var quietFace: some View {
        HStack(spacing: 5) {
            Text("Choose match").font(.subheadline.weight(.semibold))
            Image(systemName: "chevron.down").font(.caption.weight(.bold))
        }
        .foregroundStyle(Theme.secondary)
        .frame(minHeight: 32)
        .contentShape(Rectangle())
    }

    private func bar(_ slot: TeamSlot) -> some View {
        RoundedRectangle(cornerRadius: 2).fill(Theme.teamColor(match.teams[slot].color)).frame(width: 5, height: 22)
    }

    @ViewBuilder private var tag: some View {
        let stream = day.stream
        if match.status == .ended {
            Tag(text: SetPointFlow.isDecided(match) ? "FINAL" : "ENDED", foreground: Theme.secondary, background: Theme.surface)
        } else if stream.map(match.isOnAir) == true {
            Tag(text: "ON AIR", foreground: .white, background: Theme.live)
        } else {
            Tag(text: "PLAYING", foreground: Theme.text, background: Theme.raised)
        }
    }

    /// "Set 2 · Court 3" while it's played, "9:30 AM · Court 3" before.
    static func detail(_ match: MatchSnapshot) -> String {
        var parts: [String] = []
        switch match.status {
        case .upcoming: parts.append(match.scheduledAt.map(NextMatchCard.time) ?? "Any time")
        case .active: parts.append("Set \(match.score.set)")
        default: break
        }
        if let court = match.court { parts.append(court) }
        if match.status == .ended, let tournament = match.tournament { parts.append(tournament) }
        return parts.joined(separator: " · ")
    }

    /// A picker row's second line: "On air · Set 2 · Court 3".
    static func subtitle(_ match: MatchSnapshot, stream: TeamStreamView?) -> String {
        let place: String? = if stream.map(match.isOnAir) == true { "On air" }
            else if match.status == .active { "Playing" }
            else if stream.map(match.isNext) == true { "Next" }
            else { nil }
        return [place, detail(match)].compactMap { $0?.isEmpty == false ? $0 : nil }.joined(separator: " · ")
    }
}

// MARK: Between matches

/// "Next: Eagles vs Hawks · 9:30 AM · Court 3", with Start match.
private struct NextMatchCard: View {
    let match: MatchSnapshot
    let isNext: Bool
    let stillGoing: MatchSnapshot?
    let streaming: Bool
    let busy: Bool
    let start: () -> Void

    var body: some View {
        VStack(alignment: .leading, spacing: 18) {
            VStack(alignment: .leading, spacing: 14) {
                HStack(spacing: 8) {
                    Tag(text: isNext ? "NEXT" : "LATER", foreground: isNext ? Theme.ground : Theme.text,
                        background: isNext ? Theme.text : Theme.raised)
                    Spacer(minLength: 4)
                    Text(match.scheduledAt.map(Self.time) ?? "Any time")
                        .font(Theme.score(24)).foregroundStyle(Theme.text).monospacedDigit()
                }
                VStack(alignment: .leading, spacing: 6) {
                    team(.team1)
                    Text("vs").font(.subheadline.weight(.semibold)).foregroundStyle(Theme.secondary).padding(.leading, 16)
                    team(.team2)
                }
                if let place = MatchRow.detail(match) {
                    Label(place, systemImage: "sportscourt")
                        .font(.subheadline.weight(.medium)).foregroundStyle(Theme.muted).lineLimit(2)
                }
            }
            .accessibilityElement(children: .ignore)
            .accessibilityLabel(spoken)
            .accessibilityIdentifier("scorer.next")
            VStack(spacing: 10) {
                if let stillGoing {
                    Label("\(stillGoing.title) is still going.", systemImage: "exclamationmark.circle.fill")
                        .font(.footnote.weight(.medium)).foregroundStyle(Theme.warn)
                        .frame(maxWidth: .infinity, alignment: .leading)
                        .fixedSize(horizontal: false, vertical: true)
                }
                Button(action: start) {
                    if busy { ProgressView().tint(Theme.ground) } else { Label("Start match", systemImage: "play.fill") }
                }
                .buttonStyle(BigButtonStyle())
                .disabled(busy)
                .accessibilityHint(streaming ? "Puts this match on air" : "Starts scoring this match")
                .accessibilityIdentifier("scorer.startMatch")
                if streaming {
                    Text("Viewers see this match when you start.")
                        .font(.footnote).foregroundStyle(Theme.secondary).frame(maxWidth: .infinity)
                }
            }
        }
        .padding(18)
        .background(Theme.surface, in: RoundedRectangle(cornerRadius: 20, style: .continuous))
    }

    private func team(_ slot: TeamSlot) -> some View {
        HStack(spacing: 10) {
            RoundedRectangle(cornerRadius: 3).fill(Theme.teamColor(match.teams[slot].color)).frame(width: 6, height: 34)
            Text(match.teams[slot].name).font(Theme.score(34)).foregroundStyle(Theme.text)
                .lineLimit(1).minimumScaleFactor(0.6)
        }
    }

    private var spoken: String {
        let parts = ["\(isNext ? "Next" : "Later"): \(match.title)", match.scheduledAt.map(Self.time), match.court]
        return parts.compactMap { $0 }.joined(separator: " · ")
    }

    /// "9:30 AM", with the day when it isn't today.
    static func time(_ date: Date) -> String {
        [MatchRow.day(date), MatchRow.time(date)].compactMap { $0 }.joined(separator: " ")
    }
}

/// Nothing left to score today.
private struct EmptyScorer: View {
    var body: some View {
        VStack(spacing: 8) {
            Image(systemName: "checkmark.circle").font(.system(size: 34, weight: .semibold)).foregroundStyle(Theme.secondary)
                .accessibilityHidden(true)
            Text("No matches to score").font(.title3.weight(.bold)).foregroundStyle(Theme.text)
            Text("Add the next one on the Schedule.").font(.subheadline).foregroundStyle(Theme.muted)
        }
        .multilineTextAlignment(.center)
        .frame(maxWidth: .infinity)
        .padding(.vertical, 28)
        .background(Theme.surface, in: RoundedRectangle(cornerRadius: 20, style: .continuous))
        .accessibilityElement(children: .combine)
        .accessibilityIdentifier("scorer.empty")
    }
}

// MARK: Scoring

/// A started match: sticky discard notice, take over, the halves, and Undo.
private struct ScoringBoard: View {
    @ObservedObject var board: ScoreboardModel
    /// The match just ended here: keep it shown until Done.
    let ended: () -> Void

    var body: some View {
        VStack(spacing: 12) {
            if let summary = board.discardedSummary, !board.isEnded {
                DiscardedNoticeCard(summary: summary, identifier: "scorer.discarded") {
                    board.acknowledgeDiscarded()
                }
            }
            if let message = board.problem {
                ProblemNote(text: message).accessibilityIdentifier("scorer.problem")
            }
            if board.scoringElsewhere {
                Button { board.takeOver() } label: { Label("Scoring on another device · Take over", systemImage: "hand.raised") }
                    .buttonStyle(BigButtonStyle(kind: .surface, height: 48))
                    .overlay { RoundedRectangle(cornerRadius: 16, style: .continuous).stroke(Theme.line, lineWidth: 1) }
                    .accessibilityIdentifier("scorer.takeOver")
            }
            HStack(spacing: 10) {
                ScoreHalf(board: board, side: .left)
                ScoreHalf(board: board, side: .right)
            }
            .frame(maxHeight: .infinity)
            .accessibilityHint("Left and right as the court is filmed")
            Button { board.undo() } label: { Label("Undo", systemImage: "arrow.uturn.backward") }
                .buttonStyle(BigButtonStyle(kind: .surface, height: 52))
                .overlay { RoundedRectangle(cornerRadius: 16, style: .continuous).stroke(Theme.line, lineWidth: 1) }
                .disabled(!board.canUndo)
                .accessibilityIdentifier("score.undo")
        }
        .onChange(of: board.isEnded) { _, isEnded in if isEnded { ended() } }
    }
}

/// Set point and the final, over the whole screen.
private struct BoardPrompts: View {
    @ObservedObject var board: ScoreboardModel
    var recap: MatchOverRecap? = nil
    let done: () -> Void

    var body: some View {
        if board.isEnded {
            scrim
            VStack(spacing: 12) {
                if let summary = board.discardedSummary {
                    DiscardedNoticeCard(summary: summary, identifier: "scorer.discarded") {
                        board.acknowledgeDiscarded()
                    }
                    .frame(maxWidth: 420)
                }
                MatchOverCard(board: board, recap: recap, done: done)
            }
            .padding(20)
        } else if let prompt = board.flow.prompt {
            scrim
            SetPointCard(board: board, prompt: prompt).padding(20)
        }
    }

    private var scrim: some View { Theme.ground.opacity(0.75).ignoresSafeArea() }
}

/// Shows `StreamChip` while online; hides it offline so stale cached camera/health never misleads.
private struct BoardStreamChip: View {
    @ObservedObject var board: ScoreboardModel
    let stream: TeamStreamView
    var body: some View {
        if board.connection == .online {
            StreamChip(stream: stream)
        }
    }
}

private struct ProblemNote: View {
    let text: String
    var body: some View {
        Label(text, systemImage: "exclamationmark.triangle.fill")
            .font(.footnote.weight(.medium)).foregroundStyle(Theme.text)
            .padding(.horizontal, 12).padding(.vertical, 8)
            .background(Theme.surface, in: Capsule())
            .fixedSize(horizontal: false, vertical: true)
    }
}
