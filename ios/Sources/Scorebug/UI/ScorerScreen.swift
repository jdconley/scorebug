import ScorebugCore
import SwiftUI

/// Scoring the team's matches one after another, or one match joined with a code. Portrait,
/// no camera: two big team-colored halves, left and right as the court is filmed.
///
/// Interim layout until the scorer is redesigned: a header with the match picker and stream
/// state, the board once the selected match has started, else its Start match card.
struct ScorerScreen: View {
    @ObservedObject var app: AppModel
    @ObservedObject var watch: PhoneWatchLink
    @StateObject private var day: MatchDayModel
    @State private var confirmLeave = false

    init(app: AppModel, source: MatchDayModel.Source, watch: PhoneWatchLink) {
        self.app = app
        self.watch = watch
        _day = StateObject(wrappedValue: MatchDayModel(source: source))
    }

    private var isGuest: Bool { if case .guest = day.source { true } else { false } }

    var body: some View {
        VStack(spacing: 14) {
            header
            if let message = day.problem {
                Label(message, systemImage: "exclamationmark.triangle.fill")
                    .font(.footnote.weight(.medium)).foregroundStyle(Theme.text)
                    .padding(.horizontal, 12).padding(.vertical, 8)
                    .background(Theme.surface, in: Capsule())
                    .accessibilityIdentifier("scorer.dayProblem")
            }
            if let board = day.board {
                ScoringBoard(board: board) { app.finish(lastSnapshot: board.snapshot) }
            } else {
                Spacer()
                startCard
                Spacer()
            }
        }
        .padding(.horizontal, 16).padding(.bottom, 12)
        .screenBackground()
        .confirmationDialog("Stop scoring on this phone?", isPresented: $confirmLeave, titleVisibility: .visible) {
            Button("Stop scoring", role: .destructive) { app.finish(lastSnapshot: isGuest ? day.board?.snapshot : nil) }
        } message: {
            Text(isGuest ? "You can join again with the same code." : "The team's matches carry on.")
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

    private var header: some View {
        HStack(spacing: 10) {
            if isGuest {
                Text(day.selected?.title ?? "Match").font(.headline).lineLimit(1)
            } else {
                Menu {
                    Button("Follow the stream") { day.select(nil) }
                    ForEach(day.matches.filter { $0.status != .ended }, id: \.id) { match in
                        Button(match.title) { day.select(match.id) }
                    }
                } label: {
                    Label(day.selected?.title ?? "No match", systemImage: "chevron.up.chevron.down")
                        .font(.headline).lineLimit(1)
                }
                .accessibilityIdentifier("scorer.picker")
            }
            Spacer()
            if day.stream?.isLive == true {
                HStack(spacing: 6) { Circle().fill(.white).frame(width: 7, height: 7); Text("LIVE").font(.footnote.weight(.bold)).kerning(1) }
                    .padding(.horizontal, 10).padding(.vertical, 5)
                    .background(Theme.live, in: RoundedRectangle(cornerRadius: 6))
            }
            if let url = day.stream?.youtube?.url {
                ShareLink(item: url, subject: Text("Watch our match live"),
                          message: Text("Watch \(day.selected?.title ?? "our volleyball match") live on YouTube: \(url.absoluteString)")) {
                    Image(systemName: "play.rectangle.fill")
                }
                .buttonStyle(OverlayButtonStyle())
                .accessibilityLabel("Share the YouTube watch link")
                .accessibilityIdentifier("scorer.watchLink")
            }
            Button("Leave") { confirmLeave = true }
                .buttonStyle(OverlayButtonStyle())
                .accessibilityIdentifier("scorer.leave")
        }
        .padding(.top, 8)
    }

    @ViewBuilder private var startCard: some View {
        if let match = day.selected, match.status == .upcoming {
            VStack(spacing: 12) {
                Text("Next").font(.footnote.weight(.semibold)).foregroundStyle(Theme.secondary)
                Text(match.title).font(Theme.score(26)).multilineTextAlignment(.center)
                Button { Task { await day.startMatch() } } label: { Text("Start match") }
                    .buttonStyle(BigButtonStyle())
                    .disabled(day.busy)
                    .accessibilityIdentifier("scorer.startMatch")
            }
            .padding(20)
            .background(Theme.surface, in: RoundedRectangle(cornerRadius: 16, style: .continuous))
        } else {
            Text("No match to score yet.").font(.callout).foregroundStyle(Theme.secondary)
        }
    }
}

/// The board for a started match: score halves, undo, swap, take over and the set-point prompts.
private struct ScoringBoard: View {
    @ObservedObject var board: ScoreboardModel
    let done: () -> Void

    var body: some View {
        ZStack {
            VStack(spacing: 14) {
                HStack {
                    VStack(alignment: .leading, spacing: 2) {
                        Text("SET \(board.snapshot?.score.set ?? 1)").font(Theme.score(22)).kerning(1)
                        Text(setsLine).font(.footnote).foregroundStyle(Theme.secondary)
                    }
                    Spacer()
                }
                if let message = board.problem {
                    Label(message, systemImage: "exclamationmark.triangle.fill")
                        .font(.footnote.weight(.medium)).foregroundStyle(Theme.text)
                        .padding(.horizontal, 12).padding(.vertical, 8)
                        .background(Theme.surface, in: Capsule())
                        .accessibilityIdentifier("scorer.problem")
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
                HStack(spacing: 10) {
                    Button { board.undo() } label: { Label("Undo", systemImage: "arrow.uturn.backward") }
                        .buttonStyle(BigButtonStyle(kind: .surface, height: 52))
                        .disabled(!board.canUndo)
                        .accessibilityIdentifier("scorer.undo")
                    Button { board.swapSides() } label: { Label("Swap sides", systemImage: "arrow.left.arrow.right") }
                        .buttonStyle(BigButtonStyle(kind: .surface, height: 52))
                        .accessibilityIdentifier("scorer.swap")
                }
                Text("Left and right as the court is filmed.").font(.footnote).foregroundStyle(Theme.secondary)
            }
            if board.isEnded {
                Theme.ground.opacity(0.7).ignoresSafeArea()
                MatchOverCard(board: board, done: done).padding(20)
            } else if let prompt = board.flow.prompt {
                Theme.ground.opacity(0.7).ignoresSafeArea()
                SetPointCard(board: board, prompt: prompt).padding(20)
            } else if board.flow.asksToSwap {
                Theme.ground.opacity(0.7).ignoresSafeArea()
                SwapSidesCard(board: board).padding(20)
            }
        }
    }

    private var setsLine: String {
        let left = board.team(on: .left), right = board.team(on: .right)
        return "Sets \(board.info(left)?.shortName ?? "") \(board.sets(left)) – \(board.sets(right)) \(board.info(right)?.shortName ?? "")"
    }
}
