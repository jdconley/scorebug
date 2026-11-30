import AVFoundation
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
        .frame(width: 74, height: 74)
        .contentShape(Circle())
    }
}

/// Lens buttons, longest on top. Drag up and down for anything in between.
struct ZoomControl: View {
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
                        .frame(width: 46, height: 44)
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
