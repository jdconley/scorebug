import ScorebugCore
import SwiftUI

/// Scoring the team's matches one after another, or one match joined with a code. Portrait, no
/// camera. Top to bottom: leave, the stream's status and the menu; the match picker; then the
/// two team-colored halves (left and right as the court is filmed) once the match has started,
/// or, between matches, the next match with Start match.
struct ScorerScreen: View {
    @ObservedObject var app: AppModel
    @ObservedObject var watch: PhoneWatchLink
    @StateObject private var day: MatchDayModel
    @State private var confirmLeave = false
    @State private var confirmEndSet = false
    @State private var confirmEndMatch = false
    /// The match still going when Start match was tapped: end it first, or keep both.
    @State private var going: MatchSnapshot?

    init(app: AppModel, source: MatchDayModel.Source, watch: PhoneWatchLink) {
        self.app = app
        self.watch = watch
        _day = StateObject(wrappedValue: MatchDayModel(source: source))
    }

    private var isGuest: Bool { if case .guest = day.source { true } else { false } }

    var body: some View {
        VStack(alignment: .leading, spacing: 14) {
            topBar
            if let match = day.selected {
                MatchPicker(day: day, match: match, isGuest: isGuest)
            }
            if let message = day.problem {
                ProblemNote(text: message).accessibilityIdentifier("scorer.dayProblem")
            }
            content
        }
        .padding(.horizontal, 16).padding(.bottom, 12)
        .screenBackground()
        .overlay { if let board = day.board { BoardPrompts(board: board, done: done) } }
        .confirmationDialog("Stop scoring on this phone?", isPresented: $confirmLeave, titleVisibility: .visible) {
            Button("Stop scoring", role: .destructive) { app.finish() }
        } message: {
            Text(isGuest ? "You can join again with the same code." : "The team's matches carry on.")
        }
        .confirmationDialog(going.map { "End \($0.title) first?" } ?? "", isPresented: Binding(
            get: { going != nil }, set: { if !$0 { going = nil } }), titleVisibility: .visible, presenting: going) { other in
            Button("End it", role: .destructive) { Task { await day.startMatch(ending: other.id) } }
                .accessibilityIdentifier("scorer.endOther")
            Button("Keep both") { Task { await day.startMatch() } }
                .accessibilityIdentifier("scorer.keepBoth")
        }
        .confirmationDialog("End set \(day.board?.snapshot?.score.set ?? 1) now?", isPresented: $confirmEndSet, titleVisibility: .visible) {
            Button("End set") { day.board?.endSetNow() }.accessibilityIdentifier("scorer.endSet.confirm")
        } message: {
            Text(endSetMessage(day.board))
        }
        .confirmationDialog("End the match?", isPresented: $confirmEndMatch, titleVisibility: .visible) {
            Button("End match", role: .destructive) { Task { await day.board?.endMatch() } }
                .accessibilityIdentifier("scorer.endMatch.confirm")
        } message: {
            Text(day.board.map { "It ends at sets \($0.sets(.team1))–\($0.sets(.team2))." } ?? "")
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
        .onDisappear { watch.follow(nil) }
    }

    private func updateTeam() {
        guard case .team(let access, _, _) = day.source, let team = app.teams.first(where: { $0.id == access.teamId }) else { return }
        day.updateTeam(name: team.name, role: team.role)
    }

    /// A finished match: a guest is done; a team scorer goes on to the next match.
    private func done() { if isGuest { app.finish() } else { day.select(nil) } }

    // MARK: Top bar

    private var topBar: some View {
        HStack(spacing: 10) {
            circle("xmark") { confirmLeave = true }
                .accessibilityLabel("Leave")
                .accessibilityIdentifier("scorer.leave")
            Spacer(minLength: 4)
            if let stream = day.stream { StreamChip(stream: stream) }
            Spacer(minLength: 4)
            menu
        }
        .padding(.top, 8)
    }

    /// End set and End match while scoring, and the watch link.
    @ViewBuilder private var menu: some View {
        let board = day.board.flatMap { $0.isActive ? $0 : nil }
        let url = day.stream?.youtube?.url
        if board != nil || url != nil {
            Menu {
                if let board {
                    Button { confirmEndSet = true } label: { Label("End set", systemImage: "flag.checkered") }
                        .disabled(!board.canScore || board.points(.team1) == board.points(.team2))
                        .accessibilityIdentifier("scorer.endSet")
                    Button(role: .destructive) { confirmEndMatch = true } label: { Label("End match", systemImage: "stop.circle") }
                        .accessibilityIdentifier("scorer.endMatch")
                }
                if let url {
                    ShareLink(item: url, subject: Text("Watch \(day.teamName ?? "our match") live"),
                              message: Text("Watch \(day.teamName ?? "our volleyball match") live on YouTube: \(url.absoluteString)")) {
                        Label("Share watch link", systemImage: "square.and.arrow.up")
                    }
                    .accessibilityIdentifier("scorer.watchLink")
                }
            } label: {
                circleFace("ellipsis")
            }
            .accessibilityLabel("More")
            .accessibilityIdentifier("scorer.menu")
        } else {
            Color.clear.frame(width: 44, height: 44).accessibilityHidden(true)
        }
    }

    /// "CASCADE wins it 14–11."
    private func endSetMessage(_ board: ScoreboardModel?) -> String {
        guard let board else { return "" }
        let home = board.points(.team1), away = board.points(.team2)
        let leader: TeamSlot = home >= away ? .team1 : .team2
        return "\(board.info(leader)?.shortName ?? "The leader") wins it \(max(home, away))–\(min(home, away))."
    }

    private func circle(_ symbol: String, action: @escaping () -> Void) -> some View {
        Button(action: action) { circleFace(symbol) }.buttonStyle(.borderless)
    }

    private func circleFace(_ symbol: String) -> some View {
        Image(systemName: symbol).font(.system(size: 17, weight: .semibold)).foregroundStyle(Theme.text)
            .frame(width: 44, height: 44).background(Theme.surface, in: Circle()).contentShape(Circle())
    }

    // MARK: Content

    @ViewBuilder private var content: some View {
        if let board = day.board {
            ScoringBoard(board: board) { if !isGuest { day.select(board.session.credential.gameId) } }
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
                    if let other = day.stillGoing { going = other } else { Task { await day.startMatch() } }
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

// MARK: Match picker

/// The match this phone scores: where it is in the day, then its teams. A team scorer picks
/// any match not over; a guest has its one match.
private struct MatchPicker: View {
    @ObservedObject var day: MatchDayModel
    let match: MatchSnapshot
    let isGuest: Bool

    var body: some View {
        if isGuest {
            face(chevron: false)
                .accessibilityElement(children: .combine)
                .accessibilityIdentifier("scorer.match")
        } else {
            Menu {
                ForEach(day.matches.filter { $0.status != .ended }, id: \.id) { item in
                    Button { day.select(item.id) } label: {
                        if item.id == match.id { Label(item.title, systemImage: "checkmark") } else { Text(item.title) }
                        Text(Self.subtitle(item, stream: day.stream))
                    }
                }
            } label: {
                face(chevron: true)
            }
            .disabled(day.matches.allSatisfy { $0.status == .ended })
            .accessibilityLabel(match.title)
            .accessibilityValue(Self.subtitle(match, stream: day.stream))
            .accessibilityHint("Picks the match to score")
            .accessibilityIdentifier("scorer.picker")
        }
    }

    private func face(chevron: Bool) -> some View {
        VStack(alignment: .leading, spacing: 4) {
            // Before it starts, the card below says when, where and whether it's next.
            if match.status != .upcoming {
                HStack(spacing: 8) {
                    tag
                    Text(Self.detail(match)).font(.footnote.weight(.medium)).foregroundStyle(Theme.secondary).lineLimit(1)
                }
            }
            HStack(spacing: 8) {
                bar(.team1)
                Text("\(match.teams.home.shortName) vs \(match.teams.away.shortName)")
                    .font(Theme.score(28)).foregroundStyle(Theme.text)
                    .lineLimit(1).minimumScaleFactor(0.7)
                bar(.team2)
                if chevron {
                    Image(systemName: "chevron.down").font(.footnote.weight(.bold)).foregroundStyle(Theme.secondary)
                }
            }
        }
        .frame(maxWidth: .infinity, alignment: .leading)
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
                    Label(place, systemImage: "mappin.and.ellipse")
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

/// A started match: take over, the halves, Undo and Swap sides.
private struct ScoringBoard: View {
    @ObservedObject var board: ScoreboardModel
    /// The match just ended here: keep it shown until Done.
    let ended: () -> Void

    var body: some View {
        VStack(spacing: 12) {
            if let message = board.problem {
                ProblemNote(text: message).accessibilityIdentifier("scorer.problem")
            }
            if board.scoringElsewhere {
                Button { board.takeOver() } label: { Label("Scoring on another device · Take over", systemImage: "hand.raised") }
                    .buttonStyle(BigButtonStyle(kind: .surface, height: 48))
                    .accessibilityIdentifier("scorer.takeOver")
            }
            HStack(spacing: 10) {
                ScoreHalf(board: board, side: .left)
                ScoreHalf(board: board, side: .right)
            }
            .frame(maxHeight: .infinity)
            .accessibilityHint("Left and right as the court is filmed")
            HStack(spacing: 10) {
                Button { board.undo() } label: { Label("Undo", systemImage: "arrow.uturn.backward") }
                    .buttonStyle(BigButtonStyle(kind: .surface, height: 52))
                    .disabled(!board.canUndo)
                    .accessibilityIdentifier("score.undo")
                Button { board.swapSides() } label: { Label("Swap sides", systemImage: "arrow.left.arrow.right") }
                    .buttonStyle(BigButtonStyle(kind: .surface, height: 52))
                    .accessibilityIdentifier("scorer.swap")
            }
        }
        .onChange(of: board.isEnded) { _, isEnded in if isEnded { ended() } }
    }
}

/// Set point, switching sides and the final, over the whole screen.
private struct BoardPrompts: View {
    @ObservedObject var board: ScoreboardModel
    let done: () -> Void

    var body: some View {
        if board.isEnded {
            scrim
            MatchOverCard(board: board, done: done).padding(20)
        } else if let prompt = board.flow.prompt {
            scrim
            SetPointCard(board: board, prompt: prompt).padding(20)
        } else if board.flow.asksToSwap {
            scrim
            SwapSidesCard(board: board).padding(20)
        }
    }

    private var scrim: some View { Theme.ground.opacity(0.75).ignoresSafeArea() }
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
