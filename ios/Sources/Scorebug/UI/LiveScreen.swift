import AVFoundation
import ScorebugCore
import SwiftUI
import UIKit

/// The team's camera, landscape. Opens on the camera; the shutter starts and stops recording, and
/// the team stream takes the picture whenever it runs. Once filming, tapping the left or right
/// half of the picture gives the team on that side a point in the selected match.
///
/// Interim layout until the camera screen is redesigned.
struct LiveScreen: View {
    @ObservedObject var app: AppModel
    @ObservedObject var watch: PhoneWatchLink
    @StateObject private var day: MatchDayModel
    @StateObject private var live: LiveModel
    @StateObject private var preview = PreviewHandle()
    @State private var confirmStop = false
    @State private var confirmLeave = false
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
            Text("The video goes to Photos. The stream and the match carry on.")
        }
        .confirmationDialog("Leave the camera?", isPresented: $confirmLeave, titleVisibility: .visible) {
            Button("Leave", role: .destructive) { leave() }
            Button("Cancel", role: .cancel) {}
        } message: {
            Text("This phone stops being the team's camera.")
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

    // MARK: Controls

    private var controls: some View {
        ZStack {
            VStack(spacing: 10) {
                HStack(alignment: .top) {
                    status
                    Spacer(minLength: 12)
                    HStack(spacing: 8) {
                        formatChip
                        menu
                    }
                }
                .overlay(alignment: .top) { if let board { CompactScore(board: board).padding(.horizontal, 150) } }
                if let message = live.banner ?? board?.problem ?? day.problem { banner(message) }
                Spacer()
            }
            HStack(spacing: 14) {
                ZoomControl(camera: camera)
                ShutterButton(recording: live.isRecording, busy: live.film.state == .starting || live.film.state == .stopping, action: pressShutter)
                    .disabled(!live.canPressShutter)
                    .opacity(live.canPressShutter || live.film.state == .stopping ? 1 : 0.5)
            }
            .frame(maxWidth: .infinity, alignment: .trailing)
            if live.tapsScore, let board {
                icon("arrow.uturn.backward", "Undo", id: "live.undo") { board.undo() }
                    .disabled(!board.canUndo)
                    .opacity(board.canUndo ? 1 : 0.4)
                    .frame(maxWidth: .infinity, maxHeight: .infinity, alignment: .bottomLeading)
            }
            if let board, board.scoringElsewhere {
                Button { board.takeOver() } label: { Label("Take over scoring", systemImage: "hand.raised") }
                    .buttonStyle(OverlayButtonStyle())
                    .accessibilityIdentifier("live.takeOver")
                    .frame(maxHeight: .infinity, alignment: .bottom)
            }
        }
        .padding(.horizontal, 20).padding(.vertical, 12)
    }

    private func icon(_ name: String, _ label: String, id: String, action: @escaping () -> Void) -> some View {
        Button(action: action) { IconFace(name: name) }
            .buttonStyle(.plain)
            .accessibilityLabel(label)
            .accessibilityIdentifier(id)
    }

    /// Before filming: leave, and whether the shutter goes live. Filming: LIVE or REC, and the time.
    private var status: some View {
        HStack(spacing: 8) {
            if live.isRecording || live.film.state == .stopping {
                pill
                TimelineView(.periodic(from: .now, by: 1)) { _ in
                    Text(Duration.seconds(live.film.elapsedSeconds)
                        .formatted(live.film.elapsedSeconds >= 3600 ? .time(pattern: .hourMinuteSecond) : .time(pattern: .minuteSecond)))
                        .font(.footnote.weight(.semibold)).monospacedDigit()
                }
                .padding(.horizontal, 8).padding(.vertical, 5)
                .background(Theme.scrim, in: RoundedRectangle(cornerRadius: 6))
                if live.streamIsWeak {
                    Image(systemName: "wifi.exclamationmark").font(.footnote.weight(.semibold)).foregroundStyle(Theme.warn)
                        .accessibilityLabel("Weak connection")
                }
            } else {
                icon("xmark", "Leave the camera", id: "live.leave") { confirmLeave = true }
                pill
            }
        }
        .lineLimit(1)
        .fixedSize()
        .frame(minHeight: 44)
    }

    /// LIVE while this phone streams, else REC while it records, else OFF.
    private var pill: some View {
        let text = live.isLive ? "LIVE" : live.isRecording ? "REC" : "OFF"
        return Text(text)
            .font(.footnote.weight(.bold)).kerning(1)
            .foregroundStyle(live.isLive || live.isRecording ? Theme.text : Theme.secondary)
            .padding(.horizontal, 10).padding(.vertical, 5)
            .background(live.isLive ? Theme.live : Theme.scrim, in: RoundedRectangle(cornerRadius: 6))
            .overlay {
                if !live.isLive {
                    RoundedRectangle(cornerRadius: 6).strokeBorder(live.isRecording ? Theme.live : Theme.secondary, lineWidth: 1)
                }
            }
            .accessibilityLabel(live.isRecording ? "Recording. \(live.streamLabel)" : live.streamLabel)
            .accessibilityIdentifier(live.isLive ? "live.livePill" : "live.status")
    }

    private var formatChip: some View {
        Button { withAnimation(.snappy(duration: 0.2)) { choosingFormat.toggle() } } label: {
            Text(camera.settings.label).font(.footnote.weight(.semibold)).monospacedDigit()
                .padding(.horizontal, 10).frame(minHeight: 34)
                .background(Theme.scrim, in: Capsule())
                .frame(minHeight: 44).contentShape(Rectangle())
        }
        .buttonStyle(.plain)
        .disabled(live.isRecording || live.film.state == .stopping)
        .accessibilityLabel("Camera: \(camera.settings.label) frames per second")
        .accessibilityIdentifier("live.format")
    }

    private var menu: some View {
        Menu {
            if let board {
                Button { board.swapSides() } label: { Label("Swap sides", systemImage: "arrow.left.arrow.right") }
                    .accessibilityIdentifier("live.swap")
                Button { inviting = true } label: { Label("Invite scorer", systemImage: "person.badge.plus") }
                    .accessibilityIdentifier("live.invite")
            }
            if live.isMoved {
                Button { Task { await live.claimCamera(deviceName: UIDevice.current.name, resume: false) } } label: {
                    Label("Take over the camera", systemImage: "video.badge.checkmark")
                }
                .accessibilityIdentifier("live.takeOverCamera")
            }
            if let url = day.stream?.youtube?.url {
                // The team stream's one YouTube link: share it with the families watching.
                ShareLink(item: url, subject: Text("Watch our match live"),
                          message: Text("Watch \(day.teamName ?? "our volleyball team") live on YouTube: \(url.absoluteString)")) {
                    Label("Share watch link", systemImage: "play.rectangle.fill")
                }
                .accessibilityIdentifier("live.watchLink")
            }
            if camera.focusLocked {
                Button { camera.resetFocus() } label: { Label("Unlock focus", systemImage: "lock.open") }
            }
            Button { withAnimation { tutorial = true } } label: { Label("How it works", systemImage: "questionmark.circle") }
                .accessibilityIdentifier("live.help")
        } label: { IconFace(name: "ellipsis") }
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
            } else if live.isMoved {
                Button("Take over") { Task { await live.claimCamera(deviceName: UIDevice.current.name, resume: false) } }
                    .font(.footnote.weight(.semibold))
                    .accessibilityIdentifier("live.takeOver.camera")
            }
        }
        .padding(.horizontal, 12).padding(.vertical, 8)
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
}

private struct IconFace: View {
    let name: String
    var body: some View {
        Image(systemName: name).font(.system(size: 17, weight: .semibold)).foregroundStyle(Theme.text)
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
