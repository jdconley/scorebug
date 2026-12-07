import AVFoundation
import ScorebugCore
import ScorebugMedia
import SwiftUI

/// A camera shutter: red disc to start, red square to stop.
struct ShutterButton: View {
    let recording: Bool
    let busy: Bool
    let action: () -> Void
    var body: some View {
        Button(action: action) { ShutterFace(recording: recording, busy: busy) }
            .buttonStyle(PressableStyle())
            .animation(.snappy(duration: 0.2), value: recording)
            .accessibilityLabel(recording ? "Stop" : "Start")
            .accessibilityIdentifier("live.shutter")
            .accessibilityValue(busy ? (recording ? "Starting" : "Saving") : recording ? "Recording" : "Ready")
    }
}

struct ShutterFace: View {
    static let size: CGFloat = 74
    var recording = false
    var busy = false
    var body: some View {
        ZStack {
            Circle().fill(Theme.scrim)
            Circle().strokeBorder(.white, lineWidth: 4)
            if busy { ProgressView().tint(.white) }
            else {
                RoundedRectangle(cornerRadius: recording ? 7 : 30, style: .continuous).fill(Theme.live)
                    .frame(width: recording ? 30 : 58, height: recording ? 30 : 58)
            }
        }
        .frame(width: Self.size, height: Self.size)
        .contentShape(Circle())
    }
}

/// Lens buttons, longest on top. Drag up and down for anything in between.
struct ZoomControl: View {
    static let width: CGFloat = 46
    @ObservedObject var camera: CameraModel
    @State private var dragStart: Double?

    var body: some View {
        VStack(spacing: 2) {
            ForEach(camera.lenses.reversed(), id: \.self) { lens in
                let active = lens == camera.activeLens
                Button { camera.setZoom(lens, smooth: true) } label: {
                    Text(active ? CameraModel.zoomLabel(camera.zoom) + "×" : CameraModel.zoomLabel(lens))
                        .font(.system(size: active ? 14 : 12, weight: .semibold)).monospacedDigit()
                        .foregroundStyle(active ? Theme.warn : Theme.text)
                        .frame(width: active ? 42 : 34, height: active ? 42 : 34)
                        .background(Theme.ground.opacity(0.6), in: Circle())
                        .frame(width: Self.width, height: 44)
                        .contentShape(Rectangle())
                }
                .buttonStyle(.plain)
                .accessibilityLabel("\(CameraModel.zoomLabel(lens)) times zoom")
                .accessibilityAddTraits(active ? .isSelected : [])
                .accessibilityIdentifier("camera.lens.\(CameraModel.zoomLabel(lens))")
            }
        }
        .padding(.vertical, 2)
        .background(Theme.scrim.opacity(0.5), in: Capsule())
        .animation(.snappy(duration: 0.15), value: camera.activeLens)
        .simultaneousGesture(DragGesture(minimumDistance: 8)
            .onChanged { drag in
                let start = dragStart ?? camera.zoom
                dragStart = start
                camera.setZoom(start * pow(2, -Double(drag.translation.height) / 70))
            }
            .onEnded { _ in dragStart = nil })
    }
}

/// Resolution, frame rate, stabilization and grid over the picture.
struct CameraPanel: View {
    @ObservedObject var camera: CameraModel
    var body: some View {
        VStack(alignment: .leading, spacing: 14) {
            SegmentedChoice(options: camera.resolutions, selection: binding(\.format.resolution)) { $0.label }
                .accessibilityIdentifier("camera.resolution")
            SegmentedChoice(options: camera.rates(camera.settings.format.resolution),
                            selection: binding(\.format.framesPerSecond)) { "\($0)" }
                .accessibilityElement(children: .contain)
                .accessibilityLabel("Frames per second")
                .accessibilityIdentifier("camera.fps")
            if camera.capabilities?.stabilization == true {
                Toggle("Stabilization", isOn: binding(\.stabilization)).accessibilityIdentifier("camera.stabilization")
            }
            Toggle("Grid", isOn: binding(\.grid)).accessibilityIdentifier("camera.grid")
        }
        .font(.subheadline.weight(.semibold))
        .tint(Theme.ok)
        .padding(16)
        .frame(width: 320)
        .background(Theme.surface, in: RoundedRectangle(cornerRadius: 18, style: .continuous))
        .accessibilityElement(children: .contain)
        .accessibilityIdentifier("camera.panel")
    }

    private func binding<Value>(_ path: WritableKeyPath<CameraSettings, Value>) -> Binding<Value> {
        Binding(get: { camera.settings[keyPath: path] }, set: { value in camera.update { $0[keyPath: path] = value } })
    }
}

/// Settings › Camera.
struct CameraSettingsView: View {
    @ObservedObject var camera: CameraModel
    var body: some View {
        List {
            Section {
                Picker("Resolution", selection: binding(\.format.resolution)) {
                    ForEach(camera.resolutions, id: \.self) { Text($0.label).tag($0) }
                }
                .accessibilityIdentifier("settings.camera.resolution")
                Picker("Frames per second", selection: binding(\.format.framesPerSecond)) {
                    ForEach(camera.rates(camera.settings.format.resolution), id: \.self) { Text("\($0)").tag($0) }
                }
                .accessibilityIdentifier("settings.camera.fps")
                if camera.capabilities?.stabilization == true {
                    Toggle("Stabilization", isOn: binding(\.stabilization)).tint(Theme.ok)
                }
            } footer: {
                Text("4K and high frame rates use more space and battery. The stream stays 1080p30 or lower.")
            }
            Section {
                Picker("Opens at", selection: binding(\.openingZoom)) {
                    ForEach(camera.lenses, id: \.self) { Text(CameraModel.zoomLabel($0) + "×").tag($0) }
                }
                .accessibilityIdentifier("settings.camera.lens")
                Toggle("Grid", isOn: binding(\.grid)).tint(Theme.ok)
            }
        }
        .tint(Theme.muted)
        .scrollContentBackground(.hidden)
        .screenBackground()
        .navigationTitle("Camera")
        .navigationBarTitleDisplayMode(.inline)
        .task { await camera.loadCapabilities() }
    }

    private func binding<Value>(_ path: WritableKeyPath<CameraSettings, Value>) -> Binding<Value> {
        Binding(get: { camera.settings[keyPath: path] }, set: { value in camera.update { $0[keyPath: path] = value } })
    }
}

/// Tap to focus and expose, hold to lock, drag up or down to brighten or darken.
struct FocusLayer: View {
    @ObservedObject var camera: CameraModel
    /// Two fingers are zooming.
    let pinching: Bool
    /// View point to sensor point.
    let convert: (CGPoint) -> CGPoint
    @State private var spot: CGPoint?
    @State private var touch: CGPoint?
    @State private var biasStart: Float?
    @State private var handled = false
    @State private var shown = 0

    var body: some View {
        GeometryReader { _ in
            Color.clear.contentShape(Rectangle())
                .gesture(DragGesture(minimumDistance: 0)
                    .onChanged { drag in
                        if touch == nil { touch = drag.startLocation; handled = false }
                        guard !pinching, abs(drag.translation.height) > 14, spot != nil else { return }
                        handled = true
                        let start = biasStart ?? camera.exposureBias
                        biasStart = start
                        camera.setExposureBias(start - Float(drag.translation.height / 90))
                        shown += 1
                    }
                    .onEnded { drag in
                        if !handled, !pinching, hypot(drag.translation.width, drag.translation.height) < 14 {
                            focus(drag.startLocation, locked: false)
                        }
                        touch = nil; biasStart = nil
                    })
                .task(id: touch) {
                    guard let touch else { return }
                    try? await Task.sleep(for: .milliseconds(650))
                    guard !Task.isCancelled, !handled, !pinching else { return }
                    handled = true
                    focus(touch, locked: true)
                }
            if let spot {
                HStack(spacing: 6) {
                    RoundedRectangle(cornerRadius: 3).stroke(Theme.warn, lineWidth: 1.5).frame(width: 70, height: 70)
                    Image(systemName: "sun.max.fill").font(.footnote).foregroundStyle(Theme.warn)
                        .offset(y: CGFloat(-camera.exposureBias) * 11)
                }
                .overlay(alignment: .top) {
                    if camera.focusLocked {
                        Text("AE/AF LOCK").font(.caption2.weight(.bold)).foregroundStyle(Theme.ground)
                            .padding(.horizontal, 6).padding(.vertical, 2)
                            .background(Theme.warn, in: RoundedRectangle(cornerRadius: 4)).fixedSize().offset(y: -22)
                    }
                }
                .position(x: spot.x + 10, y: spot.y)
                .allowsHitTesting(false)
                .transition(.opacity)
            }
        }
        .accessibilityHidden(true)
        .task(id: shown) {
            guard spot != nil, !camera.focusLocked else { return }
            try? await Task.sleep(for: .seconds(3))
            if !Task.isCancelled { withAnimation { spot = nil } }
        }
    }

    private func focus(_ point: CGPoint, locked: Bool) {
        camera.focus(at: convert(point), locked: locked)
        withAnimation(.snappy(duration: 0.15)) { spot = point }
        shown += 1
    }
}

struct GridLines: View {
    var body: some View {
        GeometryReader { geo in
            Path { path in
                for third in [1.0 / 3, 2.0 / 3] {
                    path.move(to: CGPoint(x: geo.size.width * third, y: 0))
                    path.addLine(to: CGPoint(x: geo.size.width * third, y: geo.size.height))
                    path.move(to: CGPoint(x: 0, y: geo.size.height * third))
                    path.addLine(to: CGPoint(x: geo.size.width, y: geo.size.height * third))
                }
            }
            .stroke(.white.opacity(0.35), lineWidth: 0.5)
        }
        .allowsHitTesting(false)
        .accessibilityHidden(true)
    }
}

// MARK: Status

/// LIVE, REC or OFF, the time filmed, then the stream: its health while live ("● Good ·
/// 1080p"), else a word on it ("Stream off", "Reconnecting…").
struct StatusBar: View {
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
            detail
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

    /// After a hairline: the health while LIVE, else the stream note, if any.
    @ViewBuilder private var detail: some View {
        if live.light == .live {
            divider
            if let health = live.day.stream?.health { HealthLabel(health: health) } else { note("No signal", warning: true) }
        } else if let note = live.streamNote {
            divider
            self.note(note.text, warning: note.warning)
        }
    }

    private var divider: some View {
        Rectangle().fill(Theme.text.opacity(0.25)).frame(width: 1, height: 18).accessibilityHidden(true)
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
struct MovedNotice: View {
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
struct ToastView: View {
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
struct MatchScore: View {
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
struct NextMatch: View {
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
