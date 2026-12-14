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
                .onChange(of: phase, initial: true) { _, phase in link.setActive(phase == .active) }
                .alert("Check iPhone", isPresented: Binding(
                    get: { link.actionProblem != nil },
                    set: { if !$0 { link.actionProblem = nil } }
                )) {
                    Button("OK") { link.actionProblem = nil }
                } message: {
                    Text(link.actionProblem ?? "")
                }
        }
    }
}

/// Shared visual tokens for the dark-only watchOS UI.
enum WatchTheme {
    static let ink0 = Color(hex: "#0B0D10")
    static let surface = Color(hex: "#15191F")
    static let muted = Color(hex: "#9AA3AE")
    static let statusText = Color(hex: "#C9CED6")
    static let good = Color(hex: "#34C759")
    static let fair = Color(hex: "#FFCC00")
    static let poor = Color(hex: "#FF6B60")

    static func inkOn(_ hex: String) -> Color {
        TeamPalette.prefersDarkText(on: hex) ? ink0 : .white
    }

    static func healthColor(_ status: StreamHealth.Status?) -> Color {
        switch status {
        case .good: good
        case .fair: fair
        case .poor, .offline, nil: poor
        case .unknown: muted
        }
    }

    static func healthWord(_ status: StreamHealth.Status?) -> String {
        switch status {
        case .good: "Good"
        case .fair: "Fair"
        case .poor: "Poor"
        case .offline, nil: "No signal"
        case .unknown: "Unknown"
        }
    }
}

enum WatchPage: Hashable { case score, stream }

struct WatchRootView: View {
    @ObservedObject var link: WatchLink
    #if DEBUG && targetEnvironment(simulator)
    @State private var page: WatchPage = ProcessInfo.processInfo.environment["SCOREBUG_WATCH_DEMO_SCREEN"] == "stream" ? .stream : .score
    #else
    @State private var page: WatchPage = .score
    #endif

    var body: some View {
        Group {
            #if DEBUG && targetEnvironment(simulator)
            if link.demoScreen == "picker" {
                WatchMatchPickerView(link: link, isSheet: false)
            } else {
                liveContent
            }
            #else
            liveContent
            #endif
        }
        .onChange(of: link.state?.matchId) { old, new in
            if old != nil, old != new { page = .score }
        }
        #if DEBUG && targetEnvironment(simulator)
        .onChange(of: link.demoScreen) { _, screen in
            if screen == "stream" { page = .stream }
        }
        #endif
    }

    @ViewBuilder private var liveContent: some View {
        if !link.hasKnownState && !link.showsPhoneAway {
            WatchLoadingView(link: link)
        } else if let state = link.state, !state.ended, let prompt = state.prompt {
            WatchSetPointView(link: link, state: state, prompt: prompt)
        } else if hasActiveDay {
            // Horizontal page TabView (verticalPage + NavigationStack crashes on watchOS 27.0).
            // No page dots: the bottom status line on Score is the affordance to Stream.
            TabView(selection: $page) {
                primaryPage
                    .tag(WatchPage.score)
                WatchStreamView(link: link, isVisible: page == .stream)
                    .tag(WatchPage.stream)
            }
            .tabViewStyle(.page(indexDisplayMode: .never))
        } else {
            WatchIdleView(link: link, ended: link.state?.ended == true)
        }
    }

    private var hasActiveDay: Bool {
        (link.state != nil && link.state?.ended == false)
            || !link.matches.isEmpty
            || link.stream != nil
            || link.hasDay
    }

    @ViewBuilder private var primaryPage: some View {
        if let state = link.state, !state.ended {
            WatchScoreView(link: link, state: state, onOpenStream: {
                withAnimation { page = .stream }
            })
        } else if !link.matches.isEmpty {
            WatchMatchPickerView(link: link, isSheet: false)
        } else {
            WatchIdleView(link: link, ended: link.state?.ended == true || link.hasDay)
        }
    }
}

struct WatchLoadingView: View {
    @ObservedObject var link: WatchLink

    var body: some View {
        VStack(spacing: 8) {
            ProgressView()
                .tint(WatchTheme.statusText)
            Text("Updating…")
                .font(.system(size: 16, weight: .bold))
                .multilineTextAlignment(.center)
            Text("Checking score with iPhone.")
                .font(.system(size: 13))
                .foregroundStyle(WatchTheme.muted)
                .multilineTextAlignment(.center)
                .fixedSize(horizontal: false, vertical: true)
        }
        .padding(.horizontal, 10)
        .frame(maxWidth: .infinity, maxHeight: .infinity)
        .contentShape(Rectangle())
        .onTapGesture { link.refresh() }
    }
}

struct WatchIdleView: View {
    @ObservedObject var link: WatchLink
    let ended: Bool

    var body: some View {
        VStack(spacing: 8) {
            Image(systemName: icon)
                .font(.system(size: 28, weight: .semibold))
                .foregroundStyle(WatchTheme.muted)
            Text(heading)
                .font(.system(size: 16, weight: .bold))
                .multilineTextAlignment(.center)
            Text(detail)
                .font(.system(size: 13))
                .foregroundStyle(WatchTheme.muted)
                .multilineTextAlignment(.center)
                .fixedSize(horizontal: false, vertical: true)
            if link.isUpdating {
                HStack(spacing: 4) {
                    Image(systemName: "arrow.triangle.2.circlepath")
                        .font(.system(size: 11, weight: .semibold))
                        .symbolEffect(.pulse)
                    Text("Updating…")
                        .font(.system(size: 12, weight: .semibold))
                }
                .foregroundStyle(WatchTheme.statusText)
                .padding(.top, 2)
            }
        }
        .padding(.horizontal, 10)
        .frame(maxWidth: .infinity, maxHeight: .infinity)
        .contentShape(Rectangle())
        .onTapGesture { link.refresh() }
    }

    private var icon: String {
        if link.showsPhoneAway { return "iphone.slash" }
        return ended ? "flag.checkered" : "iphone"
    }

    private var heading: String {
        if link.showsPhoneAway { return "iPhone away" }
        if link.state?.ended == true { return "Match over" }
        if link.hasDay { return "No matches left" }
        return "No match open"
    }

    private var detail: String {
        if link.showsPhoneAway {
            return "Keep your iPhone nearby with Scorebug open."
        }
        if link.hasDay {
            return "Add the next match on your iPhone."
        }
        return "Open Scorer or Camera on your iPhone."
    }
}

extension Color {
    init(hex: String) {
        let (r, g, b) = TeamPalette.components(hex) ?? (0.6, 0.64, 0.68)
        self.init(.sRGB, red: r, green: g, blue: b, opacity: 1)
    }
}
