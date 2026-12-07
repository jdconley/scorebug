import ScorebugCore
import SwiftUI

/// The team stream in a word or two, on a scoring phone: "Live · Good", "Starting…", "Off",
/// "No camera" (live, but no camera phone is sending).
struct StreamChip: View {
    let stream: TeamStreamView

    private enum Look { case live(StreamHealth.Status), starting, ending, off, noCamera }

    private var look: Look {
        switch stream.state {
        case .starting: return .starting
        case .ending: return .ending
        case .off, .unknown: return .off
        case .live:
            guard stream.camera != nil, let status = stream.health?.status, status != .offline else { return .noCamera }
            return .live(status)
        }
    }

    var body: some View {
        HStack(spacing: 7) {
            switch look {
            case .live: Circle().fill(Theme.live).frame(width: 8, height: 8)
            case .starting, .ending: ProgressView().controlSize(.mini).tint(Theme.text)
            case .off: StatusDot(color: Theme.secondary)
            case .noCamera: Image(systemName: "video.slash.fill").font(.system(size: 12, weight: .semibold)).foregroundStyle(Theme.warn)
            }
            label.font(.subheadline.weight(.semibold)).lineLimit(1)
        }
        .padding(.horizontal, 12).frame(height: 34)
        .background(Theme.surface, in: Capsule())
        .overlay {
            if case .live = look { Capsule().stroke(Theme.live.opacity(0.55), lineWidth: 1.5) }
        }
        .fixedSize()
        .accessibilityElement(children: .ignore)
        .accessibilityLabel("Stream")
        .accessibilityValue(text)
        .accessibilityIdentifier("scorer.stream")
    }

    private var label: Text {
        switch look {
        case .live(let status):
            guard let word = status.word else { return Text("Live").foregroundStyle(Theme.text) }
            return Text("Live · ").foregroundStyle(Theme.text) + Text(word).foregroundStyle(status.color)
        case .noCamera: return Text(text).foregroundStyle(Theme.warn)
        case .off: return Text(text).foregroundStyle(Theme.secondary)
        case .starting, .ending: return Text(text).foregroundStyle(Theme.text)
        }
    }

    private var text: String {
        switch look {
        case .live(let status): status.word.map { "Live · \($0)" } ?? "Live"
        case .starting: "Starting…"
        case .ending: "Ending…"
        case .off: "Off"
        case .noCamera: "No camera"
        }
    }
}

/// Set point reached: confirm, undo the last point, or keep playing.
struct SetPointCard: View {
    @ObservedObject var board: ScoreboardModel
    let prompt: SetPointPrompt
    var body: some View {
        VStack(alignment: .leading, spacing: 16) {
            VStack(alignment: .leading, spacing: 4) {
                Text("SET \(prompt.set) · SET POINT REACHED").font(.footnote.weight(.semibold)).kerning(1)
                    .foregroundStyle(Theme.secondary)
                Text(prompt.title).font(.title3.weight(.bold)).accessibilityAddTraits(.isHeader)
            }
            HStack(spacing: 18) {
                Spacer(minLength: 0)
                TeamChip(team: board.info(prompt.winner), size: 22)
                // The score never wraps; the team names give way first.
                Text(prompt.scoreLine).font(Theme.score(40)).monospacedDigit()
                    .lineLimit(1).fixedSize().layoutPriority(1)
                TeamChip(team: board.info(prompt.winner.other), size: 22, trailingBar: true, dim: true)
                Spacer(minLength: 0)
            }
            Text(prompt.detail).font(.subheadline).foregroundStyle(Theme.muted).frame(maxWidth: .infinity)
                .multilineTextAlignment(.center)
            HStack(spacing: 10) {
                Button("Undo last point") { board.undoFromPrompt() }
                    .buttonStyle(BigButtonStyle(kind: .surface, height: 48))
                    .accessibilityIdentifier("setPoint.undo")
                Button(prompt.confirmLabel) { board.confirmSetEnd() }
                    .buttonStyle(BigButtonStyle(height: 48))
                    .accessibilityIdentifier("setPoint.confirm")
            }
            Button("Keep playing") { board.declineSetEnd() }
                .font(.subheadline).foregroundStyle(Theme.muted).frame(maxWidth: .infinity, minHeight: 36)
                .accessibilityIdentifier("setPoint.keepPlaying")
        }
        .padding(22)
        .frame(maxWidth: 440)
        .background(Theme.surface, in: RoundedRectangle(cornerRadius: 18, style: .continuous))
        .shadow(color: .black.opacity(0.5), radius: 20, y: 10)
        .accessibilityElement(children: .contain)
        .accessibilityAddTraits(.isModal)
    }
}

/// After a set ends: teams usually change ends, so the tap halves should too.
struct SwapSidesCard: View {
    @ObservedObject var board: ScoreboardModel
    var body: some View {
        let left = board.team(on: .left), right = board.team(on: .right)
        VStack(spacing: 16) {
            Text("Teams switching sides?").font(.title3.weight(.bold)).accessibilityAddTraits(.isHeader)
            HStack(spacing: 14) {
                TeamChip(team: board.info(right), size: 22)
                Image(systemName: "arrow.left.arrow.right").foregroundStyle(Theme.secondary)
                TeamChip(team: board.info(left), size: 22, trailingBar: true)
            }
            Text("Set \(board.snapshot?.score.set ?? 2) starts with \(board.info(right)?.shortName ?? "") on the left.")
                .font(.subheadline).foregroundStyle(Theme.muted).multilineTextAlignment(.center)
            HStack(spacing: 10) {
                Button("Keep sides") { board.answerSwap(false) }
                    .buttonStyle(BigButtonStyle(kind: .surface, height: 48))
                    .accessibilityIdentifier("swap.no")
                Button("Yes, switch") { board.answerSwap(true) }
                    .buttonStyle(BigButtonStyle(height: 48))
                    .accessibilityIdentifier("swap.yes")
            }
        }
        .padding(22)
        .frame(maxWidth: 400)
        .background(Theme.surface, in: RoundedRectangle(cornerRadius: 18, style: .continuous))
        .shadow(color: .black.opacity(0.5), radius: 20, y: 10)
        .accessibilityElement(children: .contain)
        .accessibilityAddTraits(.isModal)
    }
}

/// Final result card shown when the match ends.
struct MatchOverCard: View {
    @ObservedObject var board: ScoreboardModel
    let done: () -> Void
    var body: some View {
        VStack(spacing: 16) {
            Text(board.snapshot.map(SetPointFlow.isDecided) == true ? "Final" : "Match ended").font(.title3.weight(.bold))
            let headline = board.snapshot.map(MatchSummary.headline) ?? (team1: 0, team2: 0, caption: nil)
            HStack(spacing: 18) {
                TeamChip(team: board.info(.team1), size: 26, dim: headline.team1 < headline.team2)
                Text("\(headline.team1) – \(headline.team2)").font(Theme.score(44)).monospacedDigit()
                    .accessibilityIdentifier("matchOver.score")
                TeamChip(team: board.info(.team2), size: 26, trailingBar: true, dim: headline.team2 < headline.team1)
            }
            if let caption = headline.caption {
                Text(caption).font(.subheadline).foregroundStyle(Theme.muted)
            }
            if let snapshot = board.snapshot, !snapshot.completedSets.isEmpty {
                Text(MatchSummary.setScores(snapshot)).font(.subheadline).foregroundStyle(Theme.muted)
            }
            Button("Done", action: done)
                .buttonStyle(BigButtonStyle(height: 48))
                .accessibilityIdentifier("matchOver.done")
        }
        .padding(22)
        .frame(maxWidth: 400)
        .background(Theme.surface, in: RoundedRectangle(cornerRadius: 18, style: .continuous))
        .shadow(color: .black.opacity(0.5), radius: 20, y: 10)
    }
}

/// Invite scorer: QR, short code and a share sheet for the join link.
struct InviteSheet: View {
    let gameId: String
    let access: TeamAccess?
    @StateObject private var model = InviteModel()
    @Environment(\.dismiss) private var dismiss

    var body: some View {
        NavigationStack {
            ScrollView {
                VStack(spacing: 18) {
                    Text("Another phone can score this match. Point its camera at this code, or type the code in Scorebug → Join with a code.")
                        .font(.subheadline).foregroundStyle(Theme.muted).multilineTextAlignment(.center)
                    if let invite = model.invite {
                        QRCodeImage(text: invite.link)
                            .frame(width: 220, height: 220)
                            .padding(14).background(.white, in: RoundedRectangle(cornerRadius: 16))
                        Text(invite.code).font(Theme.score(44)).kerning(6)
                            .textSelection(.enabled)
                            .accessibilityLabel("Code \(invite.code.map(String.init).joined(separator: " "))")
                            .accessibilityIdentifier("invite.code")
                        if let text = model.shareText, let url = URL(string: invite.link) {
                            ShareLink(item: url, subject: Text("Score our match"), message: Text(text)) {
                                Label("Share invite", systemImage: "square.and.arrow.up")
                            }
                            .buttonStyle(BigButtonStyle(kind: .surface, height: 52))
                        }
                        Text("Works until the match ends.").font(.footnote).foregroundStyle(Theme.secondary)
                    } else if let error = model.error {
                        Text(error).foregroundStyle(Theme.warn).multilineTextAlignment(.center)
                        Button("Try again") { Task { await model.create(gameId: gameId, access: access) } }
                            .buttonStyle(BigButtonStyle(kind: .surface, height: 48))
                    } else {
                        ProgressView().padding(40)
                    }
                }
                .padding(20)
                .frame(maxWidth: .infinity)
            }
            .screenBackground()
            .navigationTitle("Invite scorer")
            .navigationBarTitleDisplayMode(.inline)
            .toolbar { ToolbarItem(placement: .confirmationAction) { Button("Done") { dismiss() } } }
        }
        .task { await model.create(gameId: gameId, access: access) }
    }
}

/// One big team-colored half for the scorer screen.
struct ScoreHalf: View {
    @ObservedObject var board: ScoreboardModel
    let side: CourtSide
    var body: some View {
        let slot = board.team(on: side)
        let team = board.info(slot)
        Button { board.tap(side) } label: {
            VStack(spacing: 6) {
                Text(team?.shortName ?? "—").font(Theme.score(30)).lineLimit(1).minimumScaleFactor(0.6)
                Text("\(board.points(slot))").font(Theme.score(120)).monospacedDigit().minimumScaleFactor(0.5)
                Text("Sets \(board.sets(slot))").font(.subheadline.weight(.semibold)).opacity(0.85)
            }
            .foregroundStyle(Theme.onTeam(team?.color))
            .frame(maxWidth: .infinity, maxHeight: .infinity)
            .background(Theme.teamColor(team?.color), in: RoundedRectangle(cornerRadius: 24, style: .continuous))
            .contentShape(Rectangle())
        }
        .buttonStyle(PressableStyle())
        .disabled(!board.canScore)
        .accessibilityLabel("Point to \(team?.name ?? "team")")
        .accessibilityValue("\(board.points(slot))")
        .accessibilityIdentifier("score.\(side.rawValue)")
    }
}

struct PressableStyle: ButtonStyle {
    func makeBody(configuration: Configuration) -> some View {
        configuration.label.scaleEffect(configuration.isPressed ? 0.98 : 1).opacity(configuration.isPressed ? 0.85 : 1)
            .animation(.easeOut(duration: 0.08), value: configuration.isPressed)
    }
}

// MARK: Running the day

/// What a scoring screen asks before it acts: End set, End match, or ending a match still going
/// before starting the next. The Camera and the Scorer ask the same way.
enum MatchQuestion: Equatable {
    case endSet, endMatch
    /// Start match while `MatchSnapshot` is still going: end it first, or keep both.
    case endFirst(MatchSnapshot)

    static func == (a: MatchQuestion, b: MatchQuestion) -> Bool {
        switch (a, b) {
        case (.endSet, .endSet), (.endMatch, .endMatch): true
        case let (.endFirst(x), .endFirst(y)): x.id == y.id
        default: false
        }
    }

    /// Start match: at once, or first asking about the match still going.
    @MainActor static func start(_ day: MatchDayModel, asking question: Binding<MatchQuestion?>) {
        if let other = day.stillGoing { question.wrappedValue = .endFirst(other) } else { Task { await day.startMatch() } }
    }
}

extension ScoreboardModel {
    /// A set can be ended early by the side ahead, while this phone scores.
    var canEndSet: Bool { canScore && points(.team1) != points(.team2) }

    /// "CASCADE wins it 14–11."
    var endSetMessage: String {
        let home = points(.team1), away = points(.team2)
        let leader: TeamSlot = home >= away ? .team1 : .team2
        return "\(info(leader)?.shortName ?? "The leader") wins it \(max(home, away))–\(min(home, away))."
    }
}

/// The confirmations for `MatchQuestion`. `id` prefixes the buttons' identifiers ("live",
/// "scorer"): `<id>.endOther`, `<id>.keepBoth`, `<id>.endSet.confirm`, `<id>.endMatch.confirm`.
private struct MatchQuestions: ViewModifier {
    @ObservedObject var day: MatchDayModel
    @Binding var question: MatchQuestion?
    let id: String

    func body(content: Content) -> some View {
        content
            .confirmationDialog(going.map { "End \($0.title) first?" } ?? "", isPresented: asking { if case .endFirst = $0 { true } else { false } },
                                titleVisibility: .visible, presenting: going) { other in
                Button("End it", role: .destructive) { Task { await day.startMatch(ending: other.id) } }
                    .accessibilityIdentifier("\(id).endOther")
                Button("Keep both") { Task { await day.startMatch() } }
                    .accessibilityIdentifier("\(id).keepBoth")
            }
            .confirmationDialog("End set \(day.board?.snapshot?.score.set ?? 1) now?", isPresented: asking { $0 == .endSet },
                                titleVisibility: .visible) {
                Button("End set") { day.board?.endSetNow() }.accessibilityIdentifier("\(id).endSet.confirm")
            } message: {
                Text(day.board?.endSetMessage ?? "")
            }
            .confirmationDialog("End the match?", isPresented: asking { $0 == .endMatch }, titleVisibility: .visible) {
                Button("End match", role: .destructive) { Task { await day.board?.endMatch() } }
                    .accessibilityIdentifier("\(id).endMatch.confirm")
            } message: {
                Text(day.board.map { "It ends at sets \($0.sets(.team1))–\($0.sets(.team2))." } ?? "")
            }
    }

    private var going: MatchSnapshot? { if case .endFirst(let match) = question { match } else { nil } }

    private func asking(_ matches: @escaping (MatchQuestion) -> Bool) -> Binding<Bool> {
        Binding(get: { question.map(matches) ?? false }, set: { if !$0 { question = nil } })
    }
}

extension View {
    /// Asks `question` when it's set: see `MatchQuestion`.
    func matchQuestions(_ day: MatchDayModel, _ question: Binding<MatchQuestion?>, id: String) -> some View {
        modifier(MatchQuestions(day: day, question: question, id: id))
    }
}

/// The words sent with the team stream's YouTube link, wherever it's shared.
enum WatchLinkText {
    static func subject(_ team: String?) -> Text { Text("Watch \(team ?? "our match") live") }
    static func message(_ team: String?, _ url: URL) -> Text {
        Text("Watch \(team ?? "our volleyball match") live on YouTube: \(url.absoluteString)")
    }
}

/// Share watch link in a scoring screen's menu, for the families watching.
struct WatchLinkMenuItem: View {
    let url: URL
    let teamName: String?
    var body: some View {
        ShareLink(item: url, subject: WatchLinkText.subject(teamName), message: WatchLinkText.message(teamName, url)) {
            Label("Share watch link", systemImage: "square.and.arrow.up")
        }
    }
}
