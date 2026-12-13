import ScorebugCore
import SwiftUI
import WatchKit

/// Main scoring screen: NavigationStack toolbar (Undo top-leading, ••• match menu top-trailing,
/// plain "Set N" title centered beside the clock), two full-height team targets with dynamically
/// scaled points and set pips, and a single colored bottom status line that opens the Stream page.
///
/// No ScrollView, List, or Digital Crown binding: turning the Crown mid-rally can never score.
struct WatchScoreView: View {
    @ObservedObject var link: WatchLink
    let state: WatchRemote.State
    let onOpenStream: () -> Void
    @State private var showsMenu = false
    @State private var showsDiscarded = false

    var body: some View {
        NavigationStack {
            VStack(spacing: 5) {
                target(state.left)
                target(state.right)
                statusLine
            }
            .padding(.horizontal, 2)
            .ignoresSafeArea(edges: .bottom)
            .opacity(link.sending ? 0.88 : 1)
            .navigationTitle("Set \(state.set)")
            .navigationBarTitleDisplayMode(.inline)
            .toolbar {
                ToolbarItem(placement: .topBarLeading) {
                    Button { link.send(.undo, haptic: .directionDown) } label: {
                        Image(systemName: "arrow.uturn.backward")
                    }
                    .disabled(!state.canUndo)
                    .accessibilityLabel("Undo")
                    .accessibilityIdentifier("watch.undo")
                }
                ToolbarItem(placement: .topBarTrailing) {
                    Button { showsMenu = true } label: {
                        Image(systemName: "ellipsis")
                    }
                    .accessibilityLabel("Match menu")
                    .accessibilityIdentifier("watch.more")
                }
            }
            .sheet(isPresented: $showsMenu) {
                WatchMatchMenuView(link: link)
            }
            .sheet(isPresented: $showsDiscarded) {
                if let discarded = state.discarded {
                    WatchDiscardedSheet(discarded: discarded) {
                        link.send(.acknowledgeDiscarded, haptic: .click)
                        showsDiscarded = false
                    }
                }
            }
            .onChange(of: state.discarded) { old, new in
                if old == nil, new != nil {
                    WKInterfaceDevice.current().play(.notification)
                    showsDiscarded = true
                } else if new == nil {
                    showsDiscarded = false
                }
            }
            #if DEBUG && targetEnvironment(simulator)
            .onAppear {
                if link.demoScreen == "menu" { showsMenu = true }
            }
            #endif
        }
    }

    private func target(_ team: WatchRemote.Team) -> some View {
        let fill = Color(hex: team.color)
        let ink = WatchTheme.inkOn(team.color)
        let pipCount = max(1, state.setsToWin)

        return Button { link.send(.point(team.slot), haptic: .click) } label: {
            GeometryReader { geo in
                let h = geo.size.height
                let scoreSize = min(64, max(34, floor(h * 0.78)))
                let nameSize = min(22, max(16, floor(h * 0.30)))
                HStack(alignment: .center, spacing: 4) {
                    VStack(alignment: .leading, spacing: 3) {
                        Text(team.shortName)
                            .font(.custom("BarlowCondensed-Bold", size: nameSize))
                            .lineLimit(1)
                            .minimumScaleFactor(0.55)
                        HStack(spacing: 4) {
                            ForEach(0..<pipCount, id: \.self) { index in
                                Circle()
                                    .fill(index < team.sets ? ink : ink.opacity(0.3))
                                    .frame(width: 6, height: 6)
                            }
                        }
                    }
                    Spacer(minLength: 2)
                    Text("\(team.points)")
                        .font(.custom("BarlowCondensed-Bold", size: scoreSize))
                        .monospacedDigit()
                        .minimumScaleFactor(0.5)
                        .lineLimit(1)
                }
                .foregroundStyle(ink)
                .padding(.horizontal, 12)
                .frame(width: geo.size.width, height: h)
                .background(fill, in: RoundedRectangle(cornerRadius: 20, style: .continuous))
            }
        }
        .buttonStyle(.plain)
        .disabled(!state.canScore)
        .opacity(state.canScore ? 1 : 0.65)
        .accessibilityLabel("Point to \(team.shortName)")
        .accessibilityValue("\(team.points), \(team.sets) of \(pipCount) sets")
    }

    private var statusLine: some View {
        let (dot, text, textColor) = statusPresentation
        return Button {
            if state.discarded != nil { showsDiscarded = true } else { onOpenStream() }
        } label: {
            HStack(spacing: 5) {
                Circle().fill(dot).frame(width: 7, height: 7)
                Text(text)
                    .font(.system(size: 13, weight: .semibold))
                    .foregroundStyle(textColor)
                    .lineLimit(1)
                    .minimumScaleFactor(0.75)
            }
            .frame(maxWidth: .infinity)
            .frame(height: 20)
            .padding(.bottom, 2)
            .contentShape(Rectangle())
        }
        .buttonStyle(.plain)
        .accessibilityLabel(text)
        .accessibilityHint("Opens stream status")
        .accessibilityIdentifier("watch.status")
    }

    private var statusPresentation: (dot: Color, text: String, textColor: Color) {
        if link.showsPhoneAway {
            return (WatchTheme.poor, "iPhone away", WatchTheme.poor)
        }
        if let discarded = state.discarded {
            return (WatchTheme.fair, discarded.scoredElsewhere ? "Scored elsewhere" : discarded.title, WatchTheme.fair)
        }
        if link.showsLinkIssues, state.connection != .online {
            let label = state.queuedCount > 0 ? "Offline · \(state.queuedCount) waiting" : "Offline"
            return (WatchTheme.fair, label, WatchTheme.fair)
        }
        if link.showsLinkIssues, state.queuedCount > 0 {
            return (WatchTheme.fair, "Syncing · \(state.queuedCount)", WatchTheme.fair)
        }
        if !state.canScore {
            return (WatchTheme.fair, "Other device scoring", WatchTheme.fair)
        }
        let streamState = link.stream?.state ?? (state.isLive ? .live : .off)
        switch streamState {
        case .live:
            let health = link.stream?.health ?? state.streamHealth
            let dot = WatchTheme.healthColor(health)
            let word = WatchTheme.healthWord(health)
            return (dot, "Live · \(word)", WatchTheme.statusText)
        case .starting:
            return (WatchTheme.fair, "Stream starting", WatchTheme.statusText)
        case .ending:
            return (WatchTheme.muted, "Stream ending", WatchTheme.muted)
        case .off, .unknown:
            return (WatchTheme.muted, "Stream off", WatchTheme.muted)
        }
    }
}

/// Sticky notice when offline taps were discarded after another device scored.
struct WatchDiscardedSheet: View {
    let discarded: WatchRemote.DiscardedSummary
    let acknowledge: () -> Void

    var body: some View {
        ScrollView {
            VStack(alignment: .leading, spacing: 8) {
                Label(discarded.title, systemImage: "exclamationmark.triangle.fill")
                    .font(.system(size: 15, weight: .bold))
                    .foregroundStyle(WatchTheme.fair)
                Text(discarded.detail)
                    .font(.system(size: 13))
                    .foregroundStyle(WatchTheme.statusText)
                    .fixedSize(horizontal: false, vertical: true)
                Button("OK", action: acknowledge)
                    .buttonStyle(.borderedProminent)
                    .tint(.white)
                    .foregroundStyle(.black)
                    .padding(.top, 4)
            }
            .padding(.horizontal, 4)
        }
    }
}
