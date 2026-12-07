import ScorebugCore
import SwiftUI
import WatchKit

@main
struct ScorebugWatchApp: App {
    @StateObject private var link = WatchLink()
    @Environment(\.scenePhase) private var phase

    var body: some Scene {
        WindowGroup {
            WatchRootView(link: link)
                .onAppear { link.activate() }
                .task { await link.keepFresh() }
                .onChange(of: phase) { _, phase in if phase == .active { link.refresh() } }
        }
    }
}

struct WatchRootView: View {
    @ObservedObject var link: WatchLink

    var body: some View {
        if let state = link.state, !state.ended {
            if let prompt = state.prompt {
                WatchSetPointView(link: link, prompt: prompt)
            } else if state.asksToSwap {
                WatchSwapView(link: link, state: state)
            } else {
                WatchScoreView(link: link, state: state)
            }
        } else {
            WatchIdleView(link: link, ended: link.state?.ended == true)
        }
    }
}

/// Two big team-colored halves ordered by court side; tap to score, long-press to undo.
/// Everything else (end the set, swap, end the match) waits behind one button.
struct WatchScoreView: View {
    @ObservedObject var link: WatchLink
    let state: WatchRemote.State
    @State private var showsMore = false

    var body: some View {
        VStack(spacing: 4) {
            HStack {
                Text(state.header).font(.system(size: 13, weight: .semibold)).foregroundStyle(Color(hex: "#C9CED6"))
                Spacer()
                if state.isLive {
                    HStack(spacing: 4) {
                        Circle().fill(Color(hex: "#FF6B60")).frame(width: 6, height: 6)
                        Text("LIVE").font(.system(size: 12, weight: .bold))
                    }
                    .foregroundStyle(Color(hex: "#FF6B60"))
                    .accessibilityLabel("Live")
                }
            }
            .padding(.horizontal, 8)
            half(state.left)
            half(state.right)
            HStack(spacing: 6) {
                Button { link.send(.undo, haptic: .directionDown) } label: { Image(systemName: "arrow.uturn.backward") }
                    .disabled(!state.canUndo)
                    .accessibilityLabel("Undo")
                Button { showsMore = true } label: { Image(systemName: "ellipsis") }
                    .accessibilityLabel("More")
                    .accessibilityIdentifier("watch.more")
            }
            .font(.system(size: 15, weight: .semibold))
            .buttonStyle(.bordered)
            .frame(height: 34)
            if let note = state.note ?? (link.connection == .phoneAway ? "iPhone out of reach" : nil) {
                let warn = state.discarded != nil || (state.note != nil && state.connection != .online)
                Text(note).font(.system(size: 11, weight: warn ? .semibold : .regular))
                    .foregroundStyle(warn ? Color(hex: "#F5A524") : Color(hex: "#9AA3AE")).lineLimit(1)
            }
        }
        .ignoresSafeArea(edges: .bottom)
        .opacity(link.sending ? 0.85 : 1)
        .sheet(isPresented: $showsMore) { WatchMoreView(link: link) }
    }

    private func half(_ team: WatchRemote.Team) -> some View {
        let fill = Color(hex: team.color)
        let ink: Color = TeamPalette.prefersDarkText(on: team.color) ? Color(hex: "#0B0D10") : .white
        return Button { link.send(.point(team.slot)) } label: {
            HStack {
                Text(team.shortName).font(.custom("BarlowCondensed-Bold", size: 20)).lineLimit(1).minimumScaleFactor(0.6)
                Spacer(minLength: 4)
                Text("\(team.points)").font(.custom("BarlowCondensed-Bold", size: 44)).monospacedDigit()
            }
            .foregroundStyle(ink)
            .padding(.horizontal, 12)
            .frame(maxWidth: .infinity, maxHeight: .infinity)
            .background(fill, in: RoundedRectangle(cornerRadius: 18, style: .continuous))
        }
        .buttonStyle(.plain)
        .disabled(!state.canScore)
        .simultaneousGesture(LongPressGesture(minimumDuration: 0.6).onEnded { _ in
            if state.canUndo { link.send(.undo, haptic: .directionDown) }
        })
        .accessibilityLabel("Point to \(team.shortName)")
        .accessibilityValue("\(team.points)")
        .accessibilityHint("Long-press to undo the last point")
    }
}

/// End set · Swap sides · Camera · End match.
struct WatchMoreView: View {
    @ObservedObject var link: WatchLink
    @State private var confirmsEnd = false
    @State private var showsCamera = false
    @Environment(\.dismiss) private var dismiss

    var body: some View {
        ScrollView {
            VStack(spacing: 8) {
                if let state = link.state {
                    let leader = state.left.points == state.right.points ? nil
                        : state.left.points > state.right.points ? state.left : state.right
                    choice("End set \(state.set)",
                           detail: leader.map { "\($0.shortName) \(max(state.left.points, state.right.points))–\(min(state.left.points, state.right.points))" } ?? "Tied",
                           icon: "checkmark") { link.send(.endSet, haptic: .success) }
                        .disabled(leader == nil || !state.canScore)
                    choice("Swap sides", icon: "arrow.left.arrow.right") { link.send(.swapSides) }
                    choice("Camera", icon: "video", closes: false) { showsCamera = true }
                    choice("End match", icon: "flag.checkered", tint: Color(hex: "#FF6B60"), closes: false) { confirmsEnd = true }
                }
            }
        }
        .sheet(isPresented: $showsCamera) { WatchCameraView(link: link) }
        .confirmationDialog("End the match?", isPresented: $confirmsEnd, titleVisibility: .visible) {
            Button("End match", role: .destructive) { link.send(.endMatch, haptic: .success); dismiss() }
            Button("Cancel", role: .cancel) {}
        }
    }

    private func choice(_ title: String, detail: String? = nil, icon: String, tint: Color = .white,
                        closes: Bool = true, action: @escaping () -> Void) -> some View {
        Button { action(); if closes { dismiss() } } label: {
            HStack(spacing: 10) {
                Image(systemName: icon).font(.system(size: 17, weight: .semibold)).frame(width: 22)
                VStack(alignment: .leading, spacing: 1) {
                    Text(title).font(.system(size: 16, weight: .semibold))
                    if let detail { Text(detail).font(.system(size: 13)).foregroundStyle(Color(hex: "#9AA3AE")).lineLimit(1) }
                }
                Spacer(minLength: 0)
            }
            .foregroundStyle(tint)
        }
    }
}

/// The team camera's latest frame, relayed by the phone, fit to 16:9 with its age under it.
struct WatchCameraView: View {
    @ObservedObject var link: WatchLink

    var body: some View {
        VStack(spacing: 6) {
            Group {
                if let frame = link.frame, let image = UIImage(data: frame.jpeg) {
                    Image(uiImage: image).resizable().scaledToFit()
                } else {
                    Color(hex: "#15191F").overlay { Text("No picture yet").font(.footnote).foregroundStyle(Color(hex: "#9AA3AE")) }
                }
            }
            .aspectRatio(16.0 / 9.0, contentMode: .fit)
            .clipShape(RoundedRectangle(cornerRadius: 8, style: .continuous))
            if let at = link.frame?.capturedAt {
                TimelineView(.periodic(from: .now, by: 1)) { context in
                    Text("\(max(0, Int(context.date.timeIntervalSince(at)))) s ago")
                        .font(.system(size: 13)).monospacedDigit().foregroundStyle(Color(hex: "#9AA3AE"))
                }
            }
        }
        .padding(.horizontal, 4)
        .task { await link.watchCamera() }
    }
}

struct WatchSetPointView: View {
    @ObservedObject var link: WatchLink
    let prompt: WatchRemote.Prompt
    var body: some View {
        ScrollView {
            VStack(spacing: 8) {
                Text("SET POINT").font(.system(size: 12, weight: .semibold)).foregroundStyle(Color(hex: "#9AA3AE"))
                Text(prompt.title).font(.system(size: 17, weight: .bold)).multilineTextAlignment(.center)
                Text(prompt.scoreLine).font(.custom("BarlowCondensed-Bold", size: 34))
                Button(prompt.confirmLabel) { link.send(.confirmSetEnd, haptic: .success) }
                    .buttonStyle(.borderedProminent).tint(.white).foregroundStyle(.black)
                Button("Undo point") { link.send(.undo, haptic: .directionDown) }
                Button("Keep playing") { link.send(.declineSetEnd) }.font(.footnote)
            }
        }
    }
}

struct WatchSwapView: View {
    @ObservedObject var link: WatchLink
    let state: WatchRemote.State
    var body: some View {
        ScrollView {
            VStack(spacing: 10) {
                Text("Switching sides?").font(.system(size: 17, weight: .bold))
                Text("\(state.right.shortName) ⇄ \(state.left.shortName)").font(.custom("BarlowCondensed-Bold", size: 22))
                Button("Yes, switch") { link.send(.answerSwap(true)) }
                    .buttonStyle(.borderedProminent).tint(.white).foregroundStyle(.black)
                Button("Keep sides") { link.send(.answerSwap(false)) }
            }
        }
    }
}

struct WatchIdleView: View {
    @ObservedObject var link: WatchLink
    let ended: Bool
    var body: some View {
        VStack(spacing: 8) {
            Image(systemName: ended ? "flag.checkered" : "iphone")
                .font(.system(size: 30)).foregroundStyle(Color(hex: "#9AA3AE"))
            Text(ended ? "Match over" : "No match yet").font(.headline)
            Text(link.connection == .phoneAway
                 ? "Keep your iPhone nearby with Scorebug open."
                 : "Start or join a match in Scorebug on your iPhone. It shows up here.")
                .font(.footnote).foregroundStyle(Color(hex: "#9AA3AE")).multilineTextAlignment(.center)
        }
        .padding()
        .onTapGesture { link.refresh() }
    }
}

extension Color {
    init(hex: String) {
        let (r, g, b) = TeamPalette.components(hex) ?? (0.6, 0.64, 0.68)
        self.init(.sRGB, red: r, green: g, blue: b, opacity: 1)
    }
}
