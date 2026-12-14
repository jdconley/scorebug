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

/// Live status and one-tap wrap-up controls shown on the post-match recap card.
struct MatchOverRecap {
    struct Camera {
        enum State: Equatable {
            case recording(matchSaved: Bool, saving: Bool)
            case stopping
            case off(saving: Bool)
        }
        let state: State
        let stop: () -> Void
    }

    struct Stream {
        enum State: Equatable {
            case live(cameraName: String?, isCameraHere: Bool)
            case starting
            case ending
            case off
        }
        let state: State
        let canEnd: Bool
        let end: () -> Void
    }

    let nextMatch: MatchSnapshot?
    let camera: Camera?
    let stream: Stream?
    let stopAll: (() -> Void)?
    let leave: (() -> Void)?

    var hasStatusRows: Bool { camera != nil || stream != nil }

    var cameraIsRecording: Bool {
        if case .recording = camera?.state { return true }
        return false
    }

    var streamCanBeEnded: Bool {
        guard let stream, stream.canEnd else { return false }
        switch stream.state {
        case .live, .starting: return true
        case .ending, .off: return false
        }
    }

    var isBusy: Bool {
        if case .stopping = camera?.state { return true }
        if case .ending = stream?.state { return true }
        return false
    }

    var cameraIsOff: Bool {
        if case .off = camera?.state { return true }
        return false
    }
}

/// Final result and post-match wrap-up card shown when a match ends.
struct MatchOverCard: View {
    @ObservedObject var board: ScoreboardModel
    var recap: MatchOverRecap? = nil
    let done: () -> Void
    @Environment(\.verticalSizeClass) private var verticalSizeClass

    private var compact: Bool { verticalSizeClass == .compact }

    var body: some View {
        let headline = board.snapshot.map(MatchSummary.headline) ?? (team1: 0, team2: 0, caption: nil)
        let title = board.snapshot.map(SetPointFlow.isDecided) == true ? "Final" : "Match ended"
        VStack(spacing: compact ? 12 : 16) {
            header(title: title)
            VStack(spacing: compact ? 4 : 6) {
                HStack(spacing: compact ? 14 : 18) {
                    TeamChip(team: board.info(.team1), size: compact ? 24 : 26, dim: headline.team1 < headline.team2)
                    Text("\(headline.team1) – \(headline.team2)")
                        .font(Theme.score(compact ? 40 : 44)).monospacedDigit()
                        .lineLimit(1).fixedSize()
                        .accessibilityIdentifier("matchOver.score")
                    TeamChip(team: board.info(.team2), size: compact ? 24 : 26, trailingBar: true, dim: headline.team2 < headline.team1)
                }
                if let caption = headline.caption {
                    Text(caption).font(.footnote.weight(.medium)).foregroundStyle(Theme.muted)
                }
                if let snapshot = board.snapshot, !snapshot.completedSets.isEmpty {
                    Text(MatchSummary.setScores(snapshot))
                        .font(compact ? .footnote.weight(.medium) : .subheadline)
                        .foregroundStyle(Theme.muted)
                        .monospacedDigit()
                }
            }
            if let recap, recap.hasStatusRows {
                statusPanel(recap)
            }
            actions
        }
        .padding(.horizontal, compact ? 18 : 22)
        .padding(.vertical, compact ? 14 : 22)
        .frame(maxWidth: recap?.hasStatusRows == true ? (compact ? 470 : 420) : 400)
        .background(Theme.surface, in: RoundedRectangle(cornerRadius: 18, style: .continuous))
        .overlay {
            RoundedRectangle(cornerRadius: 18, style: .continuous).stroke(Theme.line, lineWidth: 1)
        }
        .shadow(color: .black.opacity(0.5), radius: 20, y: 10)
        .accessibilityElement(children: .contain)
        .accessibilityIdentifier("matchOver.card")
    }

    @ViewBuilder private func header(title: String) -> some View {
        if let recap, recap.hasStatusRows {
            HStack(spacing: 8) {
                Text(title.uppercased())
                    .font(.caption.weight(.bold)).kerning(1)
                    .foregroundStyle(Theme.secondary)
                Spacer(minLength: 8)
                if let next = recap.nextMatch {
                    Text(Self.nextSummary(next))
                        .font(.caption.weight(.semibold))
                        .foregroundStyle(Theme.muted)
                        .lineLimit(1)
                        .accessibilityIdentifier("matchOver.nextHint")
                } else {
                    Text("No more matches scheduled")
                        .font(.caption.weight(.medium))
                        .foregroundStyle(Theme.secondary)
                        .lineLimit(1)
                        .accessibilityIdentifier("matchOver.lastHint")
                }
            }
        } else {
            Text(title).font(.title3.weight(.bold))
        }
    }

    private func statusPanel(_ recap: MatchOverRecap) -> some View {
        let showIndividualStops = recap.cameraIsRecording && recap.streamCanBeEnded
        return VStack(spacing: 0) {
            if let camera = recap.camera {
                cameraRow(camera, showButton: showIndividualStops)
            }
            if recap.camera != nil && recap.stream != nil {
                Rectangle().fill(Theme.line).frame(height: 1)
            }
            if let stream = recap.stream {
                streamRow(stream, showButton: showIndividualStops, cameraOff: recap.cameraIsOff, hasNext: recap.nextMatch != nil)
            }
        }
        .background(Theme.ground.opacity(0.45), in: RoundedRectangle(cornerRadius: 14, style: .continuous))
        .overlay {
            RoundedRectangle(cornerRadius: 14, style: .continuous).stroke(Theme.line, lineWidth: 1)
        }
        .accessibilityIdentifier("matchOver.status")
    }

    private func cameraRow(_ camera: MatchOverRecap.Camera, showButton: Bool) -> some View {
        let title: String
        let detail: String?
        switch camera.state {
        case .recording(let matchSaved, let saving):
            title = "Camera recording"
            detail = saving ? "Saving match to Photos…"
                : matchSaved ? "Match saved to Photos"
                : "Saves match when stopped"
        case .stopping:
            title = "Stopping camera…"
            detail = nil
        case .off(let saving):
            title = "Camera off"
            detail = saving ? "Saving match to Photos…" : "Match saved to Photos"
        }
        return statusRow(title: title, detail: detail, id: "matchOver.cameraRow") {
            switch camera.state {
            case .recording: StatusDot(color: Theme.live)
            case .stopping, .off(saving: true): ProgressView().controlSize(.mini).tint(Theme.text)
            case .off(saving: false):
                Image(systemName: "checkmark.circle.fill")
                    .font(.system(size: 14, weight: .semibold)).foregroundStyle(Theme.ok)
            }
        } trailing: {
            if showButton, case .recording = camera.state {
                quickPill("Stop", id: "matchOver.stopCamera", action: camera.stop)
            }
        }
    }

    private func streamRow(_ stream: MatchOverRecap.Stream, showButton: Bool, cameraOff: Bool, hasNext: Bool) -> some View {
        let title: String
        let detail: String?
        switch stream.state {
        case .live(let cameraName, let isCameraHere):
            title = "Team stream live"
            if isCameraHere {
                detail = cameraOff
                    ? (hasNext ? "Break screen on · Ready for next match" : "Viewers see break screen")
                    : "Viewers see break screen"
            }
            else if let cameraName { detail = "Camera: \(cameraName)" }
            else { detail = "Live to viewers" }
        case .starting:
            title = "Team stream starting…"
            detail = nil
        case .ending:
            title = "Ending team stream…"
            detail = nil
        case .off:
            title = "Team stream off"
            detail = nil
        }
        return statusRow(title: title, detail: detail, id: "matchOver.streamRow") {
            switch stream.state {
            case .live: StatusDot(color: Theme.live)
            case .starting, .ending: ProgressView().controlSize(.mini).tint(Theme.text)
            case .off:
                Image(systemName: "checkmark.circle.fill")
                    .font(.system(size: 14, weight: .semibold)).foregroundStyle(Theme.ok)
            }
        } trailing: {
            switch stream.state {
            case .live, .starting:
                if showButton, stream.canEnd {
                    quickPill("End", id: "matchOver.endStream", action: stream.end)
                } else if !stream.canEnd {
                    Text("Owner ends").font(.caption.weight(.medium)).foregroundStyle(Theme.secondary)
                }
            case .ending, .off:
                EmptyView()
            }
        }
    }

    private func statusRow<Leading: View, Trailing: View>(
        title: String,
        detail: String?,
        id: String,
        @ViewBuilder leading: () -> Leading,
        @ViewBuilder trailing: () -> Trailing
    ) -> some View {
        HStack(spacing: 10) {
            leading().frame(width: 16, alignment: .center)
            VStack(alignment: .leading, spacing: 1) {
                Text(title).font(.subheadline.weight(.semibold)).foregroundStyle(Theme.text).lineLimit(1)
                if let detail {
                    Text(detail).font(.caption.weight(.medium)).foregroundStyle(Theme.secondary).lineLimit(1)
                }
            }
            .frame(maxWidth: .infinity, alignment: .leading)
            trailing()
        }
        .padding(.horizontal, 12)
        .padding(.vertical, compact ? 8 : 10)
        .accessibilityElement(children: .contain)
        .accessibilityIdentifier(id)
    }

    private func quickPill(_ title: String, id: String, action: @escaping () -> Void) -> some View {
        Button(action: action) {
            Text(title)
                .font(.footnote.weight(.bold))
                .foregroundStyle(Theme.live)
                .padding(.horizontal, 12)
                .frame(height: 30)
                .background(Theme.raised, in: Capsule())
                .overlay { Capsule().stroke(Theme.line, lineWidth: 1) }
                .frame(minHeight: 36)
                .contentShape(Rectangle())
        }
        .buttonStyle(PressableStyle())
        .fixedSize()
        .accessibilityIdentifier(id)
    }

    @ViewBuilder private var actions: some View {
        let height: CGFloat = compact ? 44 : 48
        if let recap, recap.cameraIsRecording || recap.streamCanBeEnded {
            let bothActive = recap.cameraIsRecording && recap.streamCanBeEnded
            let stopTitle = bothActive
                ? "Stop camera & stream"
                : recap.cameraIsRecording ? "Stop camera" : "End stream"
            let keepTitle = bothActive
                ? "Keep both on"
                : recap.cameraIsRecording ? "Keep recording" : "Keep stream up"
            let stopAction: () -> Void = {
                if bothActive, let stopAll = recap.stopAll { stopAll() }
                else if recap.cameraIsRecording { recap.camera?.stop() }
                else { recap.stream?.end() }
            }
            let hasNext = recap.nextMatch != nil
            if hasNext {
                HStack(spacing: 10) {
                    Button(action: stopAction) {
                        Text(stopTitle).lineLimit(1).minimumScaleFactor(0.8).padding(.horizontal, 6)
                    }
                    .buttonStyle(BigButtonStyle(kind: .destructive, height: height))
                    .disabled(recap.isBusy)
                    .accessibilityIdentifier("matchOver.stopAll")

                    Button(action: done) {
                        Text(keepTitle).lineLimit(1).minimumScaleFactor(0.85).padding(.horizontal, 6)
                    }
                    .buttonStyle(BigButtonStyle(kind: .primary, height: height))
                    .accessibilityIdentifier("matchOver.done")
                }
            } else {
                HStack(spacing: 10) {
                    Button(action: done) {
                        Text(keepTitle).lineLimit(1).minimumScaleFactor(0.85).padding(.horizontal, 6)
                    }
                    .buttonStyle(BigButtonStyle(kind: .raised, height: height))
                    .accessibilityIdentifier("matchOver.done")

                    Button(action: stopAction) {
                        Text(stopTitle).lineLimit(1).minimumScaleFactor(0.8).padding(.horizontal, 6)
                    }
                    .buttonStyle(BigButtonStyle(kind: .primary, height: height))
                    .disabled(recap.isBusy)
                    .accessibilityIdentifier("matchOver.stopAll")
                }
            }
        } else if let recap, recap.nextMatch == nil, recap.cameraIsOff, let leave = recap.leave {
            HStack(spacing: 10) {
                Button(action: leave) {
                    Text("Leave camera").lineLimit(1).minimumScaleFactor(0.85).padding(.horizontal, 6)
                }
                .buttonStyle(BigButtonStyle(kind: .raised, height: height))
                .accessibilityIdentifier("matchOver.leave")

                Button("Done", action: done)
                    .buttonStyle(BigButtonStyle(kind: .primary, height: height))
                    .accessibilityIdentifier("matchOver.done")
            }
        } else {
            Button("Done", action: done)
                .buttonStyle(BigButtonStyle(height: height))
                .accessibilityIdentifier("matchOver.done")
        }
    }

    private static func nextSummary(_ match: MatchSnapshot) -> String {
        let matchup = "\(match.teams.home.shortName) vs \(match.teams.away.shortName)"
        if let when = match.scheduledAt {
            return "Next up: \(matchup) · \(MatchRow.time(when))"
        }
        return "Next up: \(matchup)"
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
