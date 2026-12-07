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

/// Offline / syncing / online status for a scoring screen:
/// "Online", "Syncing…" (or "Syncing · 3"), "Offline", "Offline · 3 to sync", or "Can't sync · 3 to sync".
struct SyncStatusBadge: View {
    let connection: Connection
    let queued: Int
    var scrim = false
    var identifier = "scorer.connection"

    private var isWarning: Bool { connection != .online }
    private var isSyncing: Bool { connection == .online && queued > 0 }

    private var text: String {
        switch connection {
        case .online:
            queued > 1 ? "Syncing · \(queued)" : queued == 1 ? "Syncing…" : "Online"
        case .offline:
            queued > 0 ? "Offline · \(queued) to sync" : "Offline"
        case .failing:
            queued > 0 ? "Can't sync · \(queued) to sync" : "Can't sync"
        }
    }

    var body: some View {
        HStack(spacing: 6) {
            if isSyncing {
                ProgressView().controlSize(.mini).tint(Theme.text)
            } else {
                Circle().fill(isWarning ? Theme.warn : Theme.ok).frame(width: 7, height: 7)
                    .accessibilityHidden(true)
            }
            Text(text)
                .font(.caption.weight(.semibold))
                .monospacedDigit()
                .foregroundStyle(isWarning ? Theme.warn : isSyncing ? Theme.text : Theme.secondary)
                .lineLimit(1)
        }
        .padding(.horizontal, 10)
        .frame(height: 26)
        .background(background, in: Capsule())
        .overlay {
            Capsule().stroke(isWarning ? Theme.warn.opacity(0.65) : Theme.line, lineWidth: 1)
        }
        .fixedSize()
        .layoutPriority(1)
        .accessibilityElement(children: .ignore)
        .accessibilityLabel("Connection")
        .accessibilityValue(text)
        .accessibilityIdentifier(identifier)
    }

    private var background: Color {
        if isWarning { return scrim ? Theme.scrim : Theme.warn.opacity(0.14) }
        return scrim ? Theme.scrim : Theme.surface
    }
}

/// Observes a board's connection and queue count so the badge updates live on every tap and sync.
struct BoardSyncBadge: View {
    @ObservedObject var board: ScoreboardModel
    var scrim = false
    var identifier = "scorer.connection"

    var body: some View {
        SyncStatusBadge(connection: board.connection, queued: board.queued, scrim: scrim, identifier: identifier)
    }
}

/// Sticky notice when offline operations were rejected by the server (e.g. another device took over).
/// Stays on screen across polls and relaunches until the scorer taps OK.
struct DiscardedNoticeCard: View {
    let summary: WatchRemote.DiscardedSummary
    var scrim = false
    var identifier = "scorer.discarded"
    let acknowledge: () -> Void

    var body: some View {
        HStack(alignment: .center, spacing: 12) {
            Image(systemName: "exclamationmark.triangle.fill")
                .font(.system(size: 18, weight: .semibold))
                .foregroundStyle(Theme.warn)
                .accessibilityHidden(true)
            VStack(alignment: .leading, spacing: 3) {
                Text(summary.title)
                    .font(.subheadline.weight(.bold))
                    .foregroundStyle(Theme.text)
                    .fixedSize(horizontal: false, vertical: true)
                if !summary.detail.isEmpty {
                    Text("Discarded: \(summary.detail.replacingOccurrences(of: " ×", with: "\u{00A0}×"))")
                        .font(.footnote.weight(.medium))
                        .foregroundStyle(Theme.muted)
                        .fixedSize(horizontal: false, vertical: true)
                        .accessibilityLabel("Discarded: \(summary.detail)")
                }
            }
            .frame(maxWidth: .infinity, alignment: .leading)
            Button(action: acknowledge) {
                Text("OK")
                    .font(.subheadline.weight(.bold))
                    .foregroundStyle(Theme.ground)
                    .padding(.horizontal, 16)
                    .frame(height: 34)
                    .background(Theme.text, in: Capsule())
                    .frame(minHeight: 44)
                    .contentShape(Rectangle())
            }
            .buttonStyle(PressableStyle())
            .fixedSize()
            .accessibilityLabel("OK, dismiss discarded changes")
            .accessibilityIdentifier("\(identifier).ok")
        }
        .padding(.horizontal, 14)
        .padding(.vertical, 10)
        .background(scrim ? Theme.scrim : Theme.raised, in: RoundedRectangle(cornerRadius: 16, style: .continuous))
        .overlay {
            RoundedRectangle(cornerRadius: 16, style: .continuous).stroke(Theme.warn.opacity(0.75), lineWidth: 1.5)
        }
        .accessibilityElement(children: .contain)
        .accessibilityIdentifier(identifier)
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
        let ink = Theme.onTeam(team?.color)
        let setsWon = board.sets(slot)
        Button { board.tap(side) } label: {
            VStack(spacing: 4) {
                Text(team?.shortName ?? "—")
                    .font(Theme.score(28))
                    .kerning(0.5)
                    .lineLimit(1)
                    .minimumScaleFactor(0.6)
                Text("\(board.points(slot))")
                    .font(Theme.score(120))
                    .monospacedDigit()
                    .lineLimit(1)
                    .minimumScaleFactor(0.45)
                Text(setsWon == 1 ? "1 SET" : "\(setsWon) SETS")
                    .font(.caption.weight(.bold))
                    .kerning(0.8)
                    .monospacedDigit()
                    .padding(.horizontal, 10)
                    .padding(.vertical, 4)
                    .background(ink.opacity(0.14), in: Capsule())
            }
            .foregroundStyle(ink)
            .padding(.horizontal, 10)
            .padding(.vertical, 12)
            .frame(maxWidth: .infinity, maxHeight: .infinity)
            .background(Theme.teamColor(team?.color), in: RoundedRectangle(cornerRadius: 24, style: .continuous))
            .overlay {
                RoundedRectangle(cornerRadius: 24, style: .continuous)
                    .stroke(.white.opacity(0.12), lineWidth: 1)
            }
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

/// The words sent with the team's watch link, wherever it's shared.
enum WatchLinkText {
    static func subject(_ team: String) -> Text { Text("Watch \(team) live") }
    static func message(_ team: String, _ url: URL) -> Text { Text("Watch \(team) live: \(url.absoluteString)") }
}

/// Share watch link in a scoring screen's menu: opens the link sheet (QR code, Share, Copy).
struct WatchLinkMenuItem: View {
    let action: () -> Void
    var body: some View {
        Button(action: action) { Label("Share watch link", systemImage: "square.and.arrow.up") }
    }
}
