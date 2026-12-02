import AVFoundation
import ScorebugCore
import SwiftUI
import UIKit

/// Filming and scoring, landscape. Opens on the camera; the shutter starts and stops. Once filming,
/// tapping the left or right half of the picture gives the team on that side a point.
struct LiveScreen: View {
    @ObservedObject var app: AppModel
    let session: MatchSession
    @ObservedObject var watch: PhoneWatchLink
    @StateObject private var live: LiveModel
    @StateObject private var watchLink = WatchLinkModel()
    @StateObject private var preview = PreviewHandle()
    @State private var confirmStop = false
    @State private var confirmLeave = false
    @State private var inviting = false
    @State private var choosingFormat = false
    @State private var tutorial = false
    @State private var pinchStart: Double?
    /// A pinch's fingers lift off like taps; they must not score.
    @State private var pinching = false

    init(app: AppModel, session: MatchSession, film: FilmModel, camera: CameraModel, streaming: CaptureStreamingModel,
         watch: PhoneWatchLink) {
        self.app = app
        self.session = session
        self.watch = watch
        let preferences = app.preferences
        _live = StateObject(wrappedValue: LiveModel(session: session, access: app.access(teamId: session.teamId), scoreboard: .make(session: session),
                                                    film: film, camera: camera, streaming: streaming, preferences: preferences))
    }

    private var board: ScoreboardModel { live.scoreboard }
    private var camera: CameraModel { live.camera }

    var body: some View {
        ZStack {
            CameraLayer(camera: camera, preview: preview)
            if camera.settings.grid { GridLines().ignoresSafeArea() }
            Group {
                if live.tapsScore { tapHalves }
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
        .confirmationDialog("Stop filming?", isPresented: $confirmStop, titleVisibility: .visible) {
            Button("End match", role: .destructive) { end(endMatch: true) }
            Button("Stop recording") { Task { await live.stopRecording() } }
            Button("Cancel", role: .cancel) {}
        }
        .confirmationDialog("Leave the camera?", isPresented: $confirmLeave, titleVisibility: .visible) {
            Button("End match", role: .destructive) { end(endMatch: true) }
            Button("Keep match open") { leave() }
            Button("Cancel", role: .cancel) {}
        }
        .sheet(isPresented: $inviting) { InviteSheet(session: session, access: app.access(teamId: session.teamId)) }
        .task {
            OrientationLock.set(.landscape, rotateTo: .landscapeRight)
            tutorial = !app.preferences.sawLiveTutorial
            board.feedback = { Haptics.play($0) }
            board.onLayoutChange = { app.saveLayout($0) }
            board.onChange = { [weak watch, weak board] in watch?.push(board?.watchState) }
            watch.attach(board)
            async let opened: Void = camera.open()
            await board.start()
            await opened
            while !Task.isCancelled {
                board.isLiveForWatch = live.isLive
                if live.isRecording { live.noteRecording() }
                await board.poll()
                if board.isEnded { end(endMatch: false) }
                try? await Task.sleep(for: .seconds(2))
            }
        }
        .task { if !session.recordOnly { await watchLink.watch(session) } }
        .onReceive(live.streaming.$youtube) { watchLink.found($0) }
        .onDisappear {
            watch.attach(nil)
            Task { [camera] in await camera.close() }
        }
    }

    private func teamColor(_ side: CourtSide) -> Color { Theme.teamColor(board.info(board.team(on: side))?.color) }

    // MARK: Tap to score

    private var tapHalves: some View {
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
                .overlay(alignment: .top) { CompactScore(board: board).padding(.horizontal, 150) }
                if let message = live.banner ?? board.problem { banner(message) }
                Spacer()
            }
            HStack(spacing: 14) {
                ZoomControl(camera: camera)
                ShutterButton(recording: live.isRecording, busy: live.film.state == .starting || live.film.state == .stopping, action: pressShutter)
                    .disabled(!live.canPressShutter)
                    .opacity(live.canPressShutter || live.film.state == .stopping ? 1 : 0.5)
            }
            .frame(maxWidth: .infinity, alignment: .trailing)
            if live.tapsScore {
                icon("arrow.uturn.backward", "Undo", id: "live.undo") { board.undo() }
                    .disabled(!board.canUndo)
                    .opacity(board.canUndo ? 1 : 0.4)
                    .frame(maxWidth: .infinity, maxHeight: .infinity, alignment: .bottomLeading)
            }
            if board.scoringElsewhere {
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

    private var pill: some View {
        let streams = !session.recordOnly
        let on = live.isRecording && (!streams || live.isLive)
        return Text(streams && !(live.isRecording && !live.isLive) ? "LIVE" : "REC")
            .font(.footnote.weight(.bold)).kerning(1)
            .foregroundStyle(on || live.isRecording ? Theme.text : Theme.secondary)
            .padding(.horizontal, 10).padding(.vertical, 5)
            .background(on ? Theme.live : Theme.scrim, in: RoundedRectangle(cornerRadius: 6))
            .overlay { if !on { RoundedRectangle(cornerRadius: 6).strokeBorder(live.isRecording ? Theme.live : Theme.secondary, lineWidth: 1) } }
            .accessibilityLabel(live.isRecording ? "Recording. \(live.streamLabel)" : streams ? "Will go live" : "Record only")
            .accessibilityIdentifier(live.isRecording && live.isLive ? "live.livePill" : "live.status")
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
            Button { board.swapSides() } label: { Label("Swap sides", systemImage: "arrow.left.arrow.right") }
                .accessibilityIdentifier("live.swap")
            if app.access(teamId: session.teamId) != nil {
                Button { inviting = true } label: { Label("Invite scorer", systemImage: "person.badge.plus") }
                    .accessibilityIdentifier("live.invite")
            }
            if let url = watchLink.url {
                // The match's one YouTube link: share it with the families watching.
                ShareLink(item: url, subject: Text("Watch our match live"),
                          message: Text(watchLink.shareText(teams: board.matchTitle) ?? "")) {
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
            } else if live.canRetryStream {
                Button("Go live again") { live.retryStream() }.font(.footnote.weight(.semibold))
                    .accessibilityIdentifier("live.retryStream")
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
        if board.isEnded || live.finishing {
            Theme.ground.opacity(0.6).ignoresSafeArea()
            MatchOverCard(board: board, savingVideo: !live.isSaved) {
                app.finish(lastSnapshot: board.snapshot)
            }
        } else if let prompt = board.flow.prompt {
            Theme.ground.opacity(0.6).ignoresSafeArea()
            SetPointCard(board: board, prompt: prompt)
        } else if board.flow.asksToSwap {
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

    private func end(endMatch: Bool) {
        if let closing = live.finish(endMatch: endMatch) { app.close(closing) }
    }

    private func leave() {
        guard let closing = live.leave() else { return }
        app.close(closing)
        app.finish(lastSnapshot: board.snapshot, leftOpen: true)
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
