import AVFoundation
import ScorebugCore
import SwiftUI
import UIKit

/// The team's camera, landscape, over the picture. Top: leave (until filming), the status light
/// (LIVE, REC or OFF) with the time and the stream's health, then the camera settings and the
/// menu. Right: the lenses and the shutter, which starts and stops the camera session. Bottom:
/// Undo and the match on air with its score, or between matches the next one with Start match.
/// When another phone takes the camera, "Streaming moved to <phone>" and Take over replace the
/// status. Tapping the left or right half of the picture gives that side's team a point, so one
/// phone (or its Watch) can film and score.
struct CameraScreen: View {
    @ObservedObject var app: AppModel
    @ObservedObject var watch: PhoneWatchLink
    @StateObject private var day: MatchDayModel
    @StateObject private var live: LiveModel
    @StateObject private var preview = PreviewHandle()
    @State private var confirmStop = false
    @State private var confirmLeave = false
    @State private var confirmEndSet = false
    @State private var confirmEndMatch = false
    /// The match still going when Start match was tapped: end it first, or keep both.
    @State private var going: MatchSnapshot?
    @State private var inviting = false
    @State private var choosingFormat = false
    @State private var tutorial = false
    @State private var pinchStart: Double?
    /// A pinch's fingers lift off like taps; they must not score.
    @State private var pinching = false

    init(app: AppModel, access: TeamAccess, teamName: String, role: TeamRole, film: FilmModel, camera: CameraModel,
         streaming: CameraStreamModel, watch: PhoneWatchLink) {
        self.app = app
        self.watch = watch
        let day = MatchDayModel(source: .team(access, teamName: teamName, role: role))
        _day = StateObject(wrappedValue: day)
        _live = StateObject(wrappedValue: LiveModel(access: access, day: day, film: film, camera: camera, streaming: streaming))
    }

    private var board: ScoreboardModel? { live.board }
    private var camera: CameraModel { live.camera }
    /// Recording, or saving what was just recorded.
    private var filming: Bool { live.isRecording || live.film.state == .stopping }

    var body: some View {
        ZStack {
            CameraLayer(camera: camera, preview: preview)
            if camera.settings.grid { GridLines().ignoresSafeArea() }
            Group {
                if live.tapsScore, let board { tapHalves(board) }
                else { FocusLayer(camera: camera, pinching: pinching, convert: preview.devicePoint) }
            }
            .ignoresSafeArea()
            controls
            if choosingFormat { formatPanel }
            if tutorial {
                LiveTutorial(left: teamColor(.left), right: teamColor(.right)) {
                    app.preferences.sawLiveTutorial = true
                    withAnimation { tutorial = false }
                }
            }
            modal
            toastLayer
        }
        .simultaneousGesture(MagnifyGesture()
            .onChanged { pinch in
                pinching = true
                let start = pinchStart ?? camera.zoom
                pinchStart = start
                camera.setZoom(start * pinch.magnification)
            }
            .onEnded { _ in
                pinchStart = nil
                Task { try? await Task.sleep(for: .milliseconds(300)); if pinchStart == nil { pinching = false } }
            })
        .statusBarHidden()
        .persistentSystemOverlays(.hidden)
        .confirmationDialog("Stop recording?", isPresented: $confirmStop, titleVisibility: .visible) {
            Button("Stop recording") { Task { await live.stopRecording() } }
            Button("Cancel", role: .cancel) {}
        } message: {
            Text(day.stream?.state == .live ? "The video goes to Photos. Viewers see the break screen until you start again."
                : "The video goes to Photos.")
        }
        .confirmationDialog("Leave the camera?", isPresented: $confirmLeave, titleVisibility: .visible) {
            Button("Leave", role: .destructive) { leave() }
            Button("Cancel", role: .cancel) {}
        } message: {
            Text("This phone stops being the team's camera.")
        }
        .confirmationDialog(going.map { "End \($0.title) first?" } ?? "", isPresented: Binding(
            get: { going != nil }, set: { if !$0 { going = nil } }), titleVisibility: .visible, presenting: going) { other in
            Button("End it", role: .destructive) { Task { await day.startMatch(ending: other.id) } }
                .accessibilityIdentifier("live.endOther")
            Button("Keep both") { Task { await day.startMatch() } }
                .accessibilityIdentifier("live.keepBoth")
        }
        .confirmationDialog("End set \(board?.snapshot?.score.set ?? 1) now?", isPresented: $confirmEndSet, titleVisibility: .visible) {
            Button("End set") { board?.endSetNow() }.accessibilityIdentifier("live.endSet.confirm")
        } message: {
            Text(endSetMessage(board))
        }
        .confirmationDialog("End the match?", isPresented: $confirmEndMatch, titleVisibility: .visible) {
            Button("End match", role: .destructive) { Task { await board?.endMatch() } }
                .accessibilityIdentifier("live.endMatch.confirm")
        } message: {
            Text(board.map { "It ends at sets \($0.sets(.team1))–\($0.sets(.team2))." } ?? "")
        }
        .sheet(isPresented: $inviting) {
            if let gameId = board?.session.credential.gameId { InviteSheet(gameId: gameId, access: live.access) }
        }
        .task {
            OrientationLock.set(.landscape, rotateTo: .landscapeRight)
            tutorial = !app.preferences.sawLiveTutorial
            day.feedback = { Haptics.play($0) }
            updateTeam()
            watch.follow(day)
            async let opened: Void = camera.open()
            await live.claimCamera(deviceName: UIDevice.current.name, resume: app.routeWasRestored)
            await opened
            await ControlPollSchedule.run(interval: { .seconds(2) }, poll: { await day.refresh() })
        }
        .onChange(of: app.teams) { _, _ in updateTeam() }
        // A match that ends here stays selected so its final shows; Done moves on.
        .onChange(of: board?.isEnded) { _, ended in
            if ended == true, let id = board?.session.credential.gameId { day.select(id) }
        }
        .onDisappear {
            watch.follow(nil)
            Task { [camera] in await camera.close() }
        }
    }

    private func updateTeam() {
        guard let team = app.teams.first(where: { $0.id == live.access.teamId }) else { return }
        day.updateTeam(name: team.name, role: team.role)
    }

    private func teamColor(_ side: CourtSide) -> Color {
        guard let board else { return Theme.secondary }
        return Theme.teamColor(board.info(board.team(on: side))?.color)
    }

    // MARK: Tap to score

    private func tapHalves(_ board: ScoreboardModel) -> some View {
        HStack(spacing: 0) {
            ForEach(CourtSide.allCases, id: \.self) { side in
                let slot = board.team(on: side)
                Button { if !pinching { board.tap(side) } } label: {
                    Color.clear
                        // A thin team-colored edge shows which half scores whom.
                        .overlay(alignment: side == .left ? .leading : .trailing) {
                            Rectangle().fill(teamColor(side).opacity(0.85)).frame(width: 5)
                        }
                        .contentShape(Rectangle())
                }
                .buttonStyle(.plain)
                .disabled(!board.canScore || board.flow.prompt != nil || board.flow.asksToSwap)
                .accessibilityLabel("Point to \(board.info(slot)?.name ?? "team")")
                .accessibilityIdentifier("live.tap.\(side.rawValue)")
            }
        }
    }

    // MARK: Over the picture

    private var controls: some View {
        ZStack {
            VStack(spacing: 10) {
                topBar
                notices
                Spacer(minLength: 0)
                bottomBar
            }
            HStack(spacing: 14) {
                ZoomControl(camera: camera)
                ShutterButton(recording: live.isRecording, busy: live.film.state == .starting || live.film.state == .stopping, action: pressShutter)
                    .disabled(!live.canPressShutter)
                    .opacity(live.canPressShutter || live.film.state == .stopping ? 1 : 0.5)
            }
            .frame(maxWidth: .infinity, alignment: .trailing)
        }
        .padding(.horizontal, 20).padding(.vertical, 12)
    }

    /// Leave, the status in the middle, the camera settings and the menu. Both sides are as wide
    /// as the settings, so the status stays centered over the picture.
    private var topBar: some View {
        HStack(alignment: .top, spacing: 12) {
            HStack {
                if !filming {
                    CircleButton(symbol: "xmark", label: "Leave the camera", id: "live.leave") { confirmLeave = true }
                }
            }
            .frame(width: Self.sideWidth, alignment: .leading)
            Group {
                if let phone = live.movedTo {
                    MovedNotice(phone: phone) { Task { await live.claimCamera(deviceName: UIDevice.current.name, resume: false) } }
                } else {
                    StatusBar(live: live).fixedSize()
                }
            }
            .frame(maxWidth: .infinity)
            HStack(spacing: 8) {
                formatChip
                menu
            }
            .fixedSize()
            .frame(width: Self.sideWidth, alignment: .trailing)
        }
    }

    /// The settings chip and the menu.
    private static let sideWidth: CGFloat = 164

    /// A problem that needs attention, under the status.
    private var notices: some View {
        VStack(spacing: 8) {
            if let message = live.banner ?? board?.problem ?? day.problem { banner(message) }
        }
        .padding(.horizontal, 150)
    }

    /// A card over the picture: set point, switching sides, the final.
    private var hasModal: Bool {
        guard let board else { return false }
        return board.isEnded || board.flow.prompt != nil || board.flow.asksToSwap
    }

    /// A recording's news, for a moment: under the status, or below a card when one is up (a
    /// match that ends rolls the recording over while its final shows). Banners sit above it.
    private var toastLayer: some View {
        VStack(spacing: 8) {
            if !hasModal, let message = live.banner ?? board?.problem ?? day.problem {
                banner(message).hidden()
            }
            if let toast = live.toast {
                ToastView(toast: toast).id(toast.id)
                    .transition(.move(edge: hasModal ? .bottom : .top).combined(with: .opacity))
            }
        }
        .animation(.snappy(duration: 0.25), value: live.toast)
        .padding(.horizontal, hasModal ? 60 : 150)
        .padding(.top, 66).padding(.bottom, 12)
        .frame(maxWidth: .infinity, maxHeight: .infinity, alignment: hasModal ? .bottom : .top)
        .allowsHitTesting(false)
    }

    /// Undo on the left; the match in the middle.
    private var bottomBar: some View {
        HStack(alignment: .bottom, spacing: 12) {
            HStack {
                if live.tapsScore, let board {
                    CircleButton(symbol: "arrow.uturn.backward", label: "Undo", id: "live.undo") { board.undo() }
                        .disabled(!board.canUndo)
                        .opacity(board.canUndo ? 1 : 0.4)
                }
            }
            .frame(maxWidth: .infinity, alignment: .leading)
            match.fixedSize()
            Color.clear.frame(maxWidth: .infinity, maxHeight: 1)
        }
    }

    /// The match on air with its score (Take over above it when another device scores), or the
    /// next match with Start match.
    @ViewBuilder private var match: some View {
        if let board, board.snapshot != nil, !board.isEnded {
            VStack(spacing: 8) {
                if board.scoringElsewhere {
                    Button { board.takeOver() } label: { Label("Scoring on another device · Take over", systemImage: "hand.raised") }
                        .buttonStyle(OverlayButtonStyle())
                        .accessibilityIdentifier("live.takeOver")
                }
                MatchScore(board: board, onAir: day.stream.map { board.snapshot?.isOnAir(in: $0) == true } ?? false)
            }
        } else if let next = day.selected, next.status == .upcoming {
            NextMatch(match: next, streaming: day.stream?.state == .live || day.stream?.state == .starting, busy: day.busy) {
                if let other = day.stillGoing { going = other } else { Task { await day.startMatch() } }
            }
        }
    }

    private var formatChip: some View {
        Button { withAnimation(.snappy(duration: 0.2)) { choosingFormat.toggle() } } label: {
            Text(camera.settings.label).font(.footnote.weight(.semibold)).monospacedDigit()
                .padding(.horizontal, 12).frame(height: 36)
                .background(Theme.scrim, in: Capsule())
                .frame(minHeight: 44).contentShape(Rectangle())
        }
        .buttonStyle(.plain)
        .disabled(filming)
        .opacity(filming ? 0.55 : 1)
        .accessibilityLabel("Camera: \(camera.settings.label) frames per second")
        .accessibilityIdentifier("live.format")
    }

    private var menu: some View {
        Menu {
            if let board, board.isActive {
                Button { board.swapSides() } label: { Label("Swap sides", systemImage: "arrow.left.arrow.right") }
                    .accessibilityIdentifier("live.swap")
                Button { confirmEndSet = true } label: { Label("End set", systemImage: "flag.checkered") }
                    .disabled(!board.canScore || board.points(.team1) == board.points(.team2))
                    .accessibilityIdentifier("live.endSet")
                Button(role: .destructive) { confirmEndMatch = true } label: { Label("End match", systemImage: "stop.circle") }
                    .accessibilityIdentifier("live.endMatch")
                Button { inviting = true } label: { Label("Invite scorer", systemImage: "person.badge.plus") }
                    .accessibilityIdentifier("live.invite")
            }
            if let url = day.stream?.youtube?.url {
                // The team stream's one YouTube link: share it with the families watching.
                ShareLink(item: url, subject: Text("Watch \(day.teamName ?? "our match") live"),
                          message: Text("Watch \(day.teamName ?? "our volleyball team") live on YouTube: \(url.absoluteString)")) {
                    Label("Share watch link", systemImage: "square.and.arrow.up")
                }
                .accessibilityIdentifier("live.watchLink")
            }
            if camera.focusLocked {
                Button { camera.resetFocus() } label: { Label("Unlock focus", systemImage: "lock.open") }
            }
            Button { withAnimation { tutorial = true } } label: { Label("How it works", systemImage: "questionmark.circle") }
                .accessibilityIdentifier("live.help")
        } label: { CircleFace(symbol: "ellipsis") }
            .accessibilityLabel("More")
            .accessibilityIdentifier("live.menu")
    }

    private func banner(_ message: String) -> some View {
        HStack(spacing: 8) {
            Image(systemName: "exclamationmark.triangle.fill").foregroundStyle(Theme.warn)
            Text(message).font(.footnote.weight(.medium)).lineLimit(2)
            if camera.state == .denied, let settings = URL(string: UIApplication.openSettingsURLString) {
                Link("Open Settings", destination: settings).font(.footnote.weight(.semibold))
            } else if camera.state == .failed {
                Button("Try again") { Task { await camera.open() } }.font(.footnote.weight(.semibold))
            }
        }
        .padding(.horizontal, 14).padding(.vertical, 9)
        .background(Theme.scrim, in: Capsule())
        .accessibilityElement(children: .contain)
        .accessibilityIdentifier("live.banner")
    }

    private var formatPanel: some View {
        ZStack(alignment: .topTrailing) {
            Color.black.opacity(0.001).ignoresSafeArea()
                .onTapGesture { withAnimation(.snappy(duration: 0.2)) { choosingFormat = false } }
                .accessibilityLabel("Close camera options").accessibilityAddTraits(.isButton)
                .accessibilityIdentifier("camera.panel.close")
            CameraPanel(camera: camera).padding(.horizontal, 20).padding(.top, 62)
        }
    }

    @ViewBuilder private var modal: some View {
        if let board, board.isEnded {
            Theme.ground.opacity(0.6).ignoresSafeArea()
            MatchOverCard(board: board) { day.select(nil) }
        } else if let board, let prompt = board.flow.prompt {
            Theme.ground.opacity(0.6).ignoresSafeArea()
            SetPointCard(board: board, prompt: prompt)
        } else if let board, board.flow.asksToSwap {
            Theme.ground.opacity(0.6).ignoresSafeArea()
            SwapSidesCard(board: board)
        }
    }

    // MARK: Actions

    private func pressShutter() {
        choosingFormat = false
        if live.isRecording { confirmStop = true }
        else { Task { await live.startRecording() } }
    }

    private func leave() {
        let live = live
        Task { await live.leave() }
        app.finish()
    }

    /// "CASCADE wins it 14–11."
    private func endSetMessage(_ board: ScoreboardModel?) -> String {
        guard let board else { return "" }
        let home = board.points(.team1), away = board.points(.team2)
        let leader: TeamSlot = home >= away ? .team1 : .team2
        return "\(board.info(leader)?.shortName ?? "The leader") wins it \(max(home, away))–\(min(home, away))."
    }
}

// MARK: Status

/// LIVE, REC or OFF, the time filmed, then the stream: its health while live ("● Good ·
/// 1080p"), else a word on it ("Stream off", "Reconnecting…").
private struct StatusBar: View {
    @ObservedObject var live: LiveModel

    var body: some View {
        HStack(spacing: 10) {
            light
            if live.light != .off {
                TimelineView(.periodic(from: .now, by: 1)) { _ in
                    Text(Self.elapsed(live.film.elapsedSeconds))
                        .font(.subheadline.weight(.semibold)).monospacedDigit().foregroundStyle(Theme.text)
                }
                .accessibilityLabel("Filmed \(Self.elapsed(live.film.elapsedSeconds))")
            }
            if let detail {
                Rectangle().fill(Theme.text.opacity(0.25)).frame(width: 1, height: 18).accessibilityHidden(true)
                detail
            }
        }
        .lineLimit(1)
        .padding(.leading, 6).padding(.trailing, 14).frame(height: 40)
        .background(Theme.scrim, in: Capsule())
        .frame(minHeight: 44)
    }

    /// A Text, so tests find it as one: "live.livePill" while live, else "live.status".
    private var light: some View {
        let text: Text = switch live.light {
        case .live: Text("LIVE")
        case .rec: Text(Image(systemName: "circle.fill")).font(.system(size: 9)).foregroundStyle(Theme.live) + Text(" REC")
        case .off: Text("OFF")
        }
        return text
            .font(.footnote.weight(.heavy)).kerning(1)
            .foregroundStyle(live.light == .off ? Theme.secondary : .white)
            .padding(.horizontal, 10).frame(height: 28)
            .background(live.light == .live ? Theme.live : live.light == .rec ? Theme.ground.opacity(0.6) : Theme.raised,
                        in: RoundedRectangle(cornerRadius: 7, style: .continuous))
            .accessibilityLabel(live.light == .live ? "Live" : live.light == .rec ? "Recording" : "Not recording")
            .accessibilityIdentifier(live.light == .live ? "live.livePill" : "live.status")
    }

    private var detail: AnyView? {
        if live.light == .live {
            if let health = live.day.stream?.health { return AnyView(HealthLabel(health: health)) }
            return AnyView(note("No signal", warning: true))
        }
        guard let note = live.streamNote else { return nil }
        return AnyView(self.note(note.text, warning: note.warning))
    }

    private func note(_ text: String, warning: Bool) -> some View {
        Text(text).font(.subheadline.weight(.semibold)).foregroundStyle(warning ? Theme.warn : Theme.muted)
            .accessibilityIdentifier("live.stream")
    }

    static func elapsed(_ seconds: Double) -> String {
        Duration.seconds(seconds).formatted(seconds >= 3600 ? .time(pattern: .hourMinuteSecond) : .time(pattern: .minuteSecond))
    }
}

/// Another phone is the team's camera now; Take over makes it this one again.
private struct MovedNotice: View {
    let phone: String
    let takeOver: () -> Void

    var body: some View {
        ViewThatFits(in: .horizontal) {
            notice(oneLine: true)
            notice(oneLine: false)
        }
    }

    private func notice(oneLine: Bool) -> some View {
        HStack(spacing: 12) {
            if oneLine {
                Image(systemName: "video.slash.fill").font(.system(size: 14, weight: .semibold)).foregroundStyle(Theme.warn)
                    .accessibilityHidden(true)
            }
            Group {
                if oneLine {
                    Text("Streaming moved to \(phone)").font(.subheadline.weight(.semibold))
                } else {
                    VStack(alignment: .leading, spacing: 0) {
                        Text("Streaming moved to").font(.caption.weight(.medium)).foregroundStyle(Theme.muted)
                        Text(phone).font(.subheadline.weight(.semibold)).truncationMode(.middle)
                    }
                }
            }
            .foregroundStyle(Theme.text)
            .lineLimit(1)
            .accessibilityElement(children: .ignore)
            .accessibilityLabel("Streaming moved to \(phone)")
            .accessibilityIdentifier("live.moved")
            Button(action: takeOver) {
                Text("Take over").font(.subheadline.weight(.bold)).foregroundStyle(Theme.ground)
                    .padding(.horizontal, 14).frame(height: 32)
                    .background(Theme.text, in: Capsule())
                    .frame(minHeight: 44).contentShape(Rectangle())
            }
            .buttonStyle(PressableStyle())
            .fixedSize()
            .accessibilityHint("Makes this phone the team's camera again")
            .accessibilityIdentifier("live.takeOverCamera")
        }
        .padding(.leading, oneLine ? 14 : 16).padding(.trailing, 4).frame(height: 40)
        .background(Theme.scrim, in: Capsule())
        .frame(minHeight: 44)
        .fixedSize(horizontal: oneLine, vertical: false)
    }
}

/// A moment of news: "Saved to Photos: Eagles vs Hawks".
private struct ToastView: View {
    let toast: LiveModel.Toast
    var body: some View {
        Label {
            Text(toast.text).font(.subheadline.weight(.semibold)).foregroundStyle(Theme.text).lineLimit(2)
        } icon: {
            Image(systemName: toast.saved ? "checkmark.circle.fill" : "info.circle.fill")
                .foregroundStyle(toast.saved ? Theme.ok : Theme.muted)
        }
        .padding(.horizontal, 16).padding(.vertical, 10)
        .background(Theme.surface.opacity(0.94), in: Capsule())
        .shadow(color: .black.opacity(0.35), radius: 10, y: 4)
        .accessibilityElement(children: .combine)
        .accessibilityIdentifier("live.toast")
    }
}

// MARK: The match

/// The selected match with its score, ordered by court side: "ON AIR  CASCADE 18  SET 2 · 1–0
/// 15 SUMMIT". PLAYING when it's going but not the one on air.
private struct MatchScore: View {
    @ObservedObject var board: ScoreboardModel
    let onAir: Bool

    var body: some View {
        let left = board.team(on: .left), right = board.team(on: .right)
        HStack(spacing: 14) {
            Tag(text: onAir ? "ON AIR" : "PLAYING", foreground: onAir ? .white : Theme.text,
                background: onAir ? Theme.live : Theme.raised)
            TeamChip(team: board.info(left), size: 24)
            Text("\(board.points(left))").font(Theme.score(38)).monospacedDigit()
            VStack(spacing: 0) {
                Text("SET \(board.snapshot?.score.set ?? 1)").font(Theme.score(14, weight: .semibold)).kerning(1)
                Text("\(board.sets(left))–\(board.sets(right))").font(Theme.score(16, weight: .semibold)).monospacedDigit()
            }
            .foregroundStyle(Theme.secondary)
            Text("\(board.points(right))").font(Theme.score(38)).monospacedDigit()
            TeamChip(team: board.info(right), size: 24, trailingBar: true)
        }
        .foregroundStyle(Theme.text)
        .lineLimit(1)
        .padding(.leading, 12).padding(.trailing, 16).frame(height: 56)
        .background(Theme.scrim, in: RoundedRectangle(cornerRadius: 14, style: .continuous))
        .overlay {
            if onAir { RoundedRectangle(cornerRadius: 14, style: .continuous).stroke(Theme.live.opacity(0.6), lineWidth: 1.5) }
        }
        .accessibilityElement(children: .ignore)
        .accessibilityLabel(spoken)
        .accessibilityIdentifier("live.score")
    }

    private var spoken: String {
        let left = board.team(on: .left), right = board.team(on: .right)
        return "\(onAir ? "On air" : "Playing"). \(board.info(left)?.name ?? "") \(board.points(left)), "
            + "\(board.info(right)?.name ?? "") \(board.points(right)), set \(board.snapshot?.score.set ?? 1)"
    }
}

/// Between matches: the next one, when and where, with Start match.
private struct NextMatch: View {
    let match: MatchSnapshot
    let streaming: Bool
    let busy: Bool
    let start: () -> Void

    var body: some View {
        HStack(spacing: 16) {
            VStack(alignment: .leading, spacing: 4) {
                HStack(spacing: 8) {
                    Tag(text: "NEXT", foreground: Theme.ground, background: Theme.text)
                    Text(when).font(.footnote.weight(.semibold)).foregroundStyle(Theme.muted)
                }
                HStack(spacing: 8) {
                    bar(.team1)
                    Text("\(match.teams.home.shortName) vs \(match.teams.away.shortName)")
                        .font(Theme.score(24)).foregroundStyle(Theme.text)
                    bar(.team2)
                }
            }
            .lineLimit(1)
            .accessibilityElement(children: .ignore)
            .accessibilityLabel(["Next: \(match.title)", when].joined(separator: " · "))
            .accessibilityIdentifier("live.next")
            Button(action: start) {
                Group {
                    if busy { ProgressView().tint(Theme.ground) } else { Label("Start match", systemImage: "play.fill") }
                }
                .font(.subheadline.weight(.bold)).foregroundStyle(Theme.ground)
                .padding(.horizontal, 16).frame(height: 40)
                .background(Theme.text, in: Capsule())
                .contentShape(Capsule())
            }
            .buttonStyle(PressableStyle())
            .disabled(busy)
            .accessibilityHint(streaming ? "Puts this match on air" : "Starts scoring this match")
            .accessibilityIdentifier("live.startMatch")
        }
        .padding(.leading, 14).padding(.trailing, 8).padding(.vertical, 8)
        .background(Theme.scrim, in: RoundedRectangle(cornerRadius: 16, style: .continuous))
    }

    /// "3:30 PM · Court 3", or "Any time".
    private var when: String {
        let time = match.scheduledAt.map { [MatchRow.day($0), MatchRow.time($0)].compactMap { $0 }.joined(separator: " ") }
        return [time ?? "Any time", match.court].compactMap { $0 }.joined(separator: " · ")
    }

    private func bar(_ slot: TeamSlot) -> some View {
        RoundedRectangle(cornerRadius: 2).fill(Theme.teamColor(match.teams[slot].color)).frame(width: 5, height: 20)
    }
}

// MARK: Pieces

private struct CircleButton: View {
    let symbol: String
    let label: String
    let id: String
    let action: () -> Void
    var body: some View {
        Button(action: action) { CircleFace(symbol: symbol) }
            .buttonStyle(.plain)
            .accessibilityLabel(label)
            .accessibilityIdentifier(id)
    }
}

private struct CircleFace: View {
    let symbol: String
    var body: some View {
        Image(systemName: symbol).font(.system(size: 17, weight: .semibold)).foregroundStyle(Theme.text)
            .frame(width: 44, height: 44).background(Theme.scrim, in: Circle()).contentShape(Circle())
    }
}

/// The camera picture, or a labeled stand-in on the Simulator.
private struct CameraLayer: View {
    @ObservedObject var camera: CameraModel
    let preview: PreviewHandle
    var body: some View {
        ZStack {
            Color(hex: "#262A30")
            #if DEBUG && targetEnvironment(simulator)
            SimulatedCourt().scaleEffect(max(1, camera.zoom))
            #else
            if let session = camera.backend.previewSession {
                CameraPreviewView(session: session, handle: preview) { [weak camera] in camera?.backend.setRotation($0) }
            }
            if camera.state == .opening { ProgressView().tint(Theme.text) }
            #endif
        }
        .clipped()
        .ignoresSafeArea()
        .accessibilityHidden(true)
    }
}

#if DEBUG && targetEnvironment(simulator)
/// Simulator stand-in for the camera: the staged clip the capture source reads
/// (SCOREBUG_TEST_FILE_CAPTURE), or else a court seen from the stands.
private struct SimulatedCourt: View {
    var body: some View {
        if ProcessInfo.processInfo.environment["SCOREBUG_TEST_FILE_CAPTURE"] == "1" {
            FixtureClipView(url: FileManager.default.urls(for: .applicationSupportDirectory, in: .userDomainMask)[0]
                .appendingPathComponent("Scorebug/QA/input.mov"))
        } else {
            drawnCourt
        }
    }

    private var drawnCourt: some View {
        GeometryReader { geo in
            let w = geo.size.width, h = geo.size.height
            ZStack(alignment: .topLeading) {
                LinearGradient(colors: [Color(hex: "#2E3238"), Color(hex: "#1D2025")], startPoint: .top, endPoint: .bottom)
                Rectangle().fill(Color(hex: "#8A6A4A"))
                    .overlay(Rectangle().stroke(Color(hex: "#E9E2D6"), lineWidth: 4))
                    .frame(width: w * 0.8, height: h * 0.52).offset(x: w * 0.1, y: h * 0.42)
                Rectangle().fill(Color(hex: "#1B1D21")).frame(width: 8, height: h * 0.64).offset(x: w * 0.5 - 4, y: h * 0.3)
                Rectangle().fill(Color.white.opacity(0.85)).frame(width: w * 0.7, height: 3).offset(x: w * 0.15, y: h * 0.34)
                Text("Simulator camera").font(.caption2).foregroundStyle(Theme.secondary)
                    .offset(x: w - 130, y: h - 26)
            }
        }
    }
}

/// A frame of the staged clip, filling the screen like the camera preview (a tripod barely moves).
private struct FixtureClipView: View {
    let url: URL
    @State private var frame: UIImage?
    var body: some View {
        GeometryReader { geo in
            if let frame {
                Image(uiImage: frame).resizable().scaledToFill().frame(width: geo.size.width, height: geo.size.height).clipped()
            } else {
                Color.black
            }
        }
        .task {
            let generator = AVAssetImageGenerator(asset: AVURLAsset(url: url))
            if let image = try? await generator.image(at: CMTime(seconds: 1, preferredTimescale: 600)).image {
                frame = UIImage(cgImage: image)
            }
        }
    }
}
#endif
