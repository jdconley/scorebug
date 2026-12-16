import AVFoundation
import ScorebugCore
import SwiftUI
import UIKit

/// The team's camera, landscape, over the picture. Top: leave (until filming), the status light
/// (LIVE, REC or OFF) with the time and the stream's health, then the camera settings and the
/// menu. Right: the lenses and the shutter, which starts and stops the camera session. Bottom:
/// Undo and the match on air with its score, or between matches the next one with Start match.
/// When another phone takes the camera, "Streaming moved to <phone>" and Take over replace the
/// stream's status; this phone keeps recording (REC) until the shutter stops it. Tapping the left or right half of the picture gives that side's team a point, so one
/// phone (or its Watch) can film and score.
struct CameraScreen: View {
    @ObservedObject var app: AppModel
    @ObservedObject var watch: PhoneWatchLink
    @StateObject private var day: MatchDayModel
    @StateObject private var live: LiveModel
    @StateObject private var preview = PreviewHandle()
    @State private var confirmStop = false
    @State private var confirmLeave = false
    @State private var confirmEndStream = false
    @State private var recapSawCamera = false
    @State private var recapSawStream = false
    @State private var endingStream = false
    @State private var question: MatchQuestion?
    @State private var inviting = false
    @State private var sharingLink = false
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
    private var team: TeamMembership? { app.teams.first { $0.id == live.access.teamId } }
    private var camera: CameraModel { live.camera }
    private var filming: Bool { live.isFilming }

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
            if hasModal { toastOverCard }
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
            if live.hasPostMatchTail {
                Button("Stop without saving", role: .destructive) {
                    Task { await live.stopRecording(discardPostMatchTail: true) }
                }
                .accessibilityIdentifier("live.stopDiscard")
            }
            Button("Stop recording") { Task { await live.stopRecording() } }
            Button("Cancel", role: .cancel) {}
        } message: {
            if live.hasPostMatchTail {
                Text("The match was already saved to Photos. Discard the clip recorded since then, or save it?")
            } else {
                Text(live.light == .live ? "The video goes to Photos. Viewers see the break screen until you start again."
                    : "The video goes to Photos.")
            }
        }
        .confirmationDialog("End the team stream?", isPresented: $confirmEndStream, titleVisibility: .visible) {
            Button("End stream", role: .destructive) { Task { await day.endStream() } }
                .accessibilityIdentifier("live.endStream.confirm")
            Button("Cancel", role: .cancel) {}
        } message: {
            Text("Viewers will see the stream end. Local recording keeps going until you stop the camera.")
        }
        .confirmationDialog("Leave the camera?", isPresented: $confirmLeave, titleVisibility: .visible) {
            Button("Leave", role: .destructive) { leave() }
            Button("Cancel", role: .cancel) {}
        } message: {
            Text("This phone stops being the team's camera.")
        }
        .matchQuestions(day, $question, id: "live")
        .sheet(isPresented: $inviting) {
            if let gameId = board?.gameId { InviteSheet(gameId: gameId, access: live.access) }
        }
        .sheet(isPresented: $sharingLink) {
            if let team { WatchLinkSheet(app: app, team: team, base: app.server.url, canEdit: team.isOwner) }
        }
        .task {
            OrientationLock.set(.landscape, rotateTo: .landscapeRight)
            tutorial = !app.preferences.sawLiveTutorial
            day.feedback = { Haptics.play($0) }
            updateTeam()
            watch.follow(day)
            async let opened: Void = camera.open()
            await live.claimCamera(deviceName: app.phoneName, resume: app.routeWasRestored)
            await opened
            await ControlPollSchedule.run(interval: { .seconds(2) }, poll: { await day.refresh() })
        }
        .onChange(of: app.teams) { _, _ in updateTeam() }
        // A match that ends here stays selected so its recap shows; Done moves on.
        .onChange(of: board?.isEnded) { _, ended in
            if ended == true, let id = board?.gameId {
                app.reviewPrompt.record(.matchCompleted(id: id))
                day.select(id)
                recapSawCamera = live.isFilming || !live.film.savingIDs.isEmpty
                recapSawStream = day.stream?.state == .live || day.stream?.state == .starting || day.stream?.state == .ending
            } else {
                recapSawCamera = false
                recapSawStream = false
                endingStream = false
            }
        }
        .onChange(of: live.toast) { _, toast in
            if let toast, toast.saved {
                app.reviewPrompt.record(.recordingSaved(id: toast.text))
            }
        }
        .onDisappear {
            watch.unfollow(day)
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
                .disabled(!board.canScore || board.flow.prompt != nil)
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
            HStack(spacing: Self.lensSpacing) {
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
            status.frame(maxWidth: .infinity)
            HStack(spacing: 8) {
                formatChip
                menu
            }
            .fixedSize()
            .frame(width: Self.sideWidth, alignment: .trailing)
        }
    }

    /// The light, the time and the stream. Once another phone has the camera: "Streaming moved
    /// to <phone>" with Take over, beside (or under) REC while this phone still records.
    @ViewBuilder private var status: some View {
        if let phone = live.movedTo {
            let notice = MovedNotice(phone: phone) { Task { await live.claimCamera(deviceName: app.phoneName, resume: false) } }
            ViewThatFits(in: .horizontal) {
                HStack(spacing: 8) { recordingStatus; notice }
                VStack(spacing: 8) { recordingStatus; notice }
            }
        } else {
            StatusBar(live: live).fixedSize()
        }
    }

    @ViewBuilder private var recordingStatus: some View {
        if live.isFilming { StatusBar(live: live).fixedSize() }
    }

    /// The settings chip and the menu.
    private static let sideWidth: CGFloat = 164

    /// A sticky discard notice, a problem that needs attention, then a recording's news for a moment, under the status.
    private var notices: some View {
        let dayProblem = (day.problemIsConnection && board != nil) ? nil : day.problem
        return VStack(spacing: 8) {
            if let board { CameraDiscardedNotice(board: board) }
            if let message = live.banner ?? board?.problem ?? dayProblem { banner(message) }
            if !hasModal { toast }
        }
        .animation(.snappy(duration: 0.25), value: live.toast)
        // Centered under the status, clear of the lenses and the shutter on the right.
        .padding(.horizontal, Self.lensColumn + 12)
    }

    private static let lensSpacing: CGFloat = 14
    /// The lenses and the shutter, side by side on the right.
    private static let lensColumn = ZoomControl.width + lensSpacing + ShutterFace.size

    /// A card over the picture: set point or the final.
    private var hasModal: Bool {
        guard let board else { return false }
        return board.isEnded || board.flow.prompt != nil
    }

    @ViewBuilder private var toast: some View {
        if let toast = live.toast {
            ToastView(toast: toast).id(toast.id)
                .transition(.move(edge: hasModal ? .bottom : .top).combined(with: .opacity))
                .allowsHitTesting(false)
        }
    }

    /// While a card is up (a match that ends rolls the recording over as its final shows), the
    /// news sits under it.
    private var toastOverCard: some View {
        toast
            .animation(.snappy(duration: 0.25), value: live.toast)
            .padding(12)
            .frame(maxWidth: .infinity, maxHeight: .infinity, alignment: .bottom)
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

    /// The match on air with its score (offline/sync pill and Take over above it when needed),
    /// or the next match with Start match.
    @ViewBuilder private var match: some View {
        if let board, board.snapshot != nil, !board.isEnded {
            VStack(spacing: 8) {
                CameraBoardSyncBadge(board: board)
                if board.scoringElsewhere {
                    Button { board.takeOver() } label: { Label("Scoring on another device · Take over", systemImage: "hand.raised") }
                        .buttonStyle(OverlayButtonStyle())
                        .accessibilityIdentifier("live.takeOver")
                }
                MatchScore(board: board, onAir: day.stream.map { board.snapshot?.isOnAir(in: $0) == true } ?? false)
            }
        } else if let next = day.selected, next.status == .upcoming {
            VStack(spacing: 8) {
                if day.problemIsConnection {
                    SyncStatusBadge(connection: .offline, queued: 0, scrim: true, identifier: "live.connection")
                }
                NextMatch(match: next, streaming: day.stream?.state == .live || day.stream?.state == .starting, busy: day.busy) {
                    MatchQuestion.start(day, asking: $question)
                }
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
                Button { board.swapSides() } label: { Label("Switch sides", systemImage: "arrow.left.arrow.right") }
                    .accessibilityIdentifier("live.swap")
                Button { question = .endSet } label: { Label("End set", systemImage: "flag.checkered") }
                    .disabled(!board.canEndSet)
                    .accessibilityIdentifier("live.endSet")
                Button(role: .destructive) { question = .endMatch } label: { Label("End match", systemImage: "stop.circle") }
                    .accessibilityIdentifier("live.endMatch")
                Button { inviting = true } label: { Label("Invite scorer", systemImage: "person.badge.plus") }
                    .accessibilityIdentifier("live.invite")
            }
            if day.canEndStream {
                Button(role: .destructive) { confirmEndStream = true } label: {
                    Label("End team stream", systemImage: "dot.radiowaves.left.and.right")
                }
                .accessibilityIdentifier("live.endStream")
            }
            if team != nil {
                WatchLinkMenuItem { sharingLink = true }.accessibilityIdentifier("live.watchLink")
            }
            if camera.focusLocked {
                Button { camera.resetFocus() } label: { Label("Unlock focus", systemImage: "lock.open") }
            }
            Button { withAnimation { tutorial = true } } label: { Label("How it works", systemImage: "questionmark.circle") }
                .accessibilityIdentifier("live.help")
            #if DEBUG
            if OfflineDebugSwitch.enabled {
                Button { OfflineDebugSwitch.toggle() } label: {
                    Label(DebugOfflineSwitch.isOffline ? "Go online (Debug)" : "Go offline (Debug)",
                          systemImage: DebugOfflineSwitch.isOffline ? "wifi" : "wifi.slash")
                }
                .accessibilityIdentifier("debug.offlineSwitch")
            }
            #endif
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
            } else if message == live.recordingProblem {
                Button { live.dismissProblem() } label: {
                    Image(systemName: "xmark").font(.footnote.weight(.bold)).foregroundStyle(Theme.secondary)
                        .frame(width: 28, height: 28).contentShape(Rectangle())
                }
                .buttonStyle(.plain)
                .accessibilityLabel("Dismiss")
                .accessibilityIdentifier("live.banner.dismiss")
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
            VStack(spacing: 10) {
                if let summary = board.discardedSummary {
                    DiscardedNoticeCard(summary: summary, scrim: true, identifier: "live.discarded") {
                        board.acknowledgeDiscarded()
                    }
                    .frame(maxWidth: 470)
                }
                MatchOverCard(board: board, recap: matchOverRecap) { day.select(nil) }
            }
            .padding(.horizontal, 16)
        } else if let board, let prompt = board.flow.prompt {
            Theme.ground.opacity(0.6).ignoresSafeArea()
            SetPointCard(board: board, prompt: prompt)
        }
    }

    private var matchOverRecap: MatchOverRecap {
        let showCamera = recapSawCamera || live.isFilming
        let cameraRecap: MatchOverRecap.Camera? = showCamera ? .init(
            state: {
                if live.film.state == .stopping { return .stopping }
                if live.isRecording {
                    return .recording(matchSaved: live.film.isPostMatchRollover, saving: !live.film.savingIDs.isEmpty)
                }
                return .off(saving: !live.film.savingIDs.isEmpty)
            }(),
            stop: { Task { await live.stopRecording(discardPostMatchTail: true) } }
        ) : nil

        let streamState = day.stream?.state
        let streamActive = streamState == .live || streamState == .starting || streamState == .ending
        let showStream = recapSawStream || streamActive
        let streamRecap: MatchOverRecap.Stream? = showStream ? .init(
            state: {
                if endingStream && (streamState == .live || streamState == .starting) { return .ending }
                switch streamState {
                case .live:
                    return .live(cameraName: day.stream?.camera?.deviceName, isCameraHere: !live.isMoved)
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
        ) : nil

        return MatchOverRecap(
            nextMatch: day.nextUpcoming,
            camera: cameraRecap,
            stream: streamRecap,
            stopAll: {
                if day.canEndStream { endingStream = true }
                Task { await live.stopRecordingAndStream(); endingStream = false }
            },
            leave: filming ? nil : { leave() }
        )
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
}

// MARK: Pieces

/// Shows offline or syncing status above the camera's score strip, staying out of the way online.
private struct CameraBoardSyncBadge: View {
    @ObservedObject var board: ScoreboardModel
    var body: some View {
        if board.connection != .online || board.queued > 0 {
            SyncStatusBadge(connection: board.connection, queued: board.queued, scrim: true, identifier: "live.connection")
        }
    }
}

/// Sticky discard notice over the camera viewport when offline ops were rejected.
private struct CameraDiscardedNotice: View {
    @ObservedObject var board: ScoreboardModel
    var body: some View {
        if let summary = board.discardedSummary, !board.isEnded {
            DiscardedNoticeCard(summary: summary, scrim: true, identifier: "live.discarded") {
                board.acknowledgeDiscarded()
            }
            .frame(maxWidth: 460)
        }
    }
}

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
