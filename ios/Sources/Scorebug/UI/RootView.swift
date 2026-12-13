import ScorebugCore
import SwiftUI
import UIKit

struct RootView: View {
    @ObservedObject var app: AppModel
    @ObservedObject var store: StoreModel
    @ObservedObject var film: FilmModel
    let camera: CameraModel
    @ObservedObject var streaming: CameraStreamModel
    @ObservedObject var watch: PhoneWatchLink

    var body: some View {
        AgeBoundary(app: app) {
            if app.isAdult {
                withLinks.modifier(EngineMonitors(app: app, store: store, film: film, camera: camera, streaming: streaming))
            } else {
                withLinks
            }
        }
        .onOpenURL { url in app.open(url.absoluteString) }
    }

    private var withLinks: some View {
        content
            .screenBackground()
            .sheet(item: $app.pendingLink) { link in
                LinkConfirmSheet(link: link, app: app).presentationDetents([.medium, .large])
            }
    }

    @ViewBuilder private var content: some View {
        switch app.route {
        case .welcome:
            WelcomeView(app: app, store: store, camera: camera)
        case .home:
            HomeView(app: app, store: store, film: film, camera: camera)
        case .scorer(let access):
            ScorerScreen(app: app, source: .team(access, teamName: teamName(access), role: role(access)), watch: watch)
                .id("scorer|\(access.teamId)")
        case .camera(let access):
            CameraScreen(app: app, access: access, teamName: teamName(access), role: role(access),
                         film: film, camera: camera, streaming: streaming, watch: watch)
                .id("camera|\(access.teamId)")
        case .guest(let session):
            ScorerScreen(app: app, source: .guest(session), watch: watch)
                .id("guest|\(session.credential.gameId)")
        }
    }

    /// Until `/v1/me` answers after a relaunch, a team's name and role aren't known; the screens
    /// update them when it does.
    private func teamName(_ access: TeamAccess) -> String { app.teams.first { $0.id == access.teamId }?.name ?? "" }
    private func role(_ access: TeamAccess) -> TeamRole { app.teams.first { $0.id == access.teamId }?.role ?? .member }
}

/// Recording health, stream control, stream health polling and adult StoreKit updates while active.
private struct EngineMonitors: ViewModifier {
    @ObservedObject var app: AppModel
    @ObservedObject var store: StoreModel
    @ObservedObject var film: FilmModel
    @ObservedObject var camera: CameraModel
    @ObservedObject var streaming: CameraStreamModel
    @Environment(\.scenePhase) private var scenePhase

    func body(content: Content) -> some View {
        content
            .task(id: app.account?.token) { store.startObserving(app: app) }
            .onDisappear { store.stopObserving() }
            .task(id: scenePhase) { await monitorRecording() }
            .task(id: scenePhase) { await monitorStreamingControl() }
            .task(id: scenePhase) { await monitorStreamingHealth() }
            .onChange(of: film.state) { _, _ in updateIdleTimer() }
            .onChange(of: camera.state) { _, _ in updateIdleTimer() }
            .onChange(of: scenePhase) { _, phase in stopIfBackgrounded(phase) }
    }

    /// The screen stays on while the camera is.
    @MainActor private func updateIdleTimer() {
        UIApplication.shared.isIdleTimerDisabled = camera.state == .opening || camera.state == .ready ||
            film.canStop || film.state == .stopping
    }

    /// Recording needs the app open; leaving it saves what was filmed, named like the shutter's.
    @MainActor private func stopIfBackgrounded(_ phase: ScenePhase) {
        if phase == .background, film.canStop { Task { await film.stop(namedBy: streaming) } }
    }

    @MainActor private func monitorRecording() async {
        guard scenePhase == .active else { return }
        await film.refreshRecordings()
        while !Task.isCancelled {
            await film.pollHealth()
            do { try await Task.sleep(for: .milliseconds(500)) } catch { return }
        }
    }

    /// The camera claim's heartbeat; it does nothing while this phone isn't the camera.
    @MainActor private func monitorStreamingControl() async {
        guard scenePhase == .active else { return }
        await ControlPollSchedule.run(interval: { CameraStreamModel.heartbeatInterval }, poll: { await streaming.poll() })
    }

    @MainActor private func monitorStreamingHealth() async {
        guard scenePhase == .active else { return }
        while !Task.isCancelled {
            streaming.pollLocalHealth()
            do { try await Task.sleep(for: CameraStreamModel.localHealthInterval) } catch { return }
        }
    }
}

/// A link never joins a team or a match without a tap. Joining a team asks for the name
/// teammates will see, if this phone's account has none yet.
private struct LinkConfirmSheet: View {
    let link: AppModel.PendingLink
    @ObservedObject var app: AppModel
    @State private var name = ""

    var body: some View {
        VStack(spacing: 20) {
            Capsule().fill(Theme.line).frame(width: 40, height: 5).padding(.top, 10)
            Image(systemName: icon).font(.system(size: 34, weight: .semibold)).foregroundStyle(Theme.text)
            Text(title).font(.title2.weight(.bold)).multilineTextAlignment(.center)
            Text(detail).font(.body).foregroundStyle(Theme.muted).multilineTextAlignment(.center)
                .fixedSize(horizontal: false, vertical: true)
            if asksName {
                TextField("Your name", text: $name)
                    .textContentType(.name).textInputAutocapitalization(.words)
                    .fieldStyle()
                    .accessibilityIdentifier("link.name")
            }
            Spacer(minLength: 0)
            Button(confirm) { Task { await app.confirmPendingLink(name: asksName ? name : nil) } }
                .buttonStyle(BigButtonStyle())
                .disabled(app.busy || (asksName && name.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty))
                .accessibilityIdentifier("link.confirm")
            Button("Not now") { app.pendingLink = nil }
                .foregroundStyle(Theme.muted).frame(minHeight: 44)
        }
        .padding(24)
        .frame(maxWidth: .infinity)
        .background(Color(hex: "#111418").ignoresSafeArea())
    }

    private var asksName: Bool { if case .teamInvite = link { app.needsName } else { false } }
    private var icon: String { if case .teamInvite = link { "person.3.fill" } else { "person.2.fill" } }
    private var title: String { if case .teamInvite = link { "Join a team on Scorebug?" } else { "Help score a match?" } }
    private var detail: String {
        switch link {
        case .teamInvite:
            return asksName
                ? "You'll see the team's matches and can score them from this phone. Tell your teammates who you are."
                : "You'll see the team's matches and can score them from this phone."
        case .matchJoin:
            return "You'll score the match from this phone. No camera needed."
        }
    }
    private var confirm: String {
        switch link {
        case .teamInvite: "Join team"
        case .matchJoin: "Join and score"
        }
    }
}

enum OrientationLock {
    @MainActor static func set(_ mask: UIInterfaceOrientationMask, rotateTo target: UIInterfaceOrientationMask) {
        allow(mask)
        scene?.requestGeometryUpdate(.iOS(interfaceOrientations: target)) { _ in }
    }

    /// Follows how the phone is held, within `mask`, without turning the screen now.
    @MainActor static func allow(_ mask: UIInterfaceOrientationMask) {
        AppDelegate.orientations = mask
        for window in scene?.windows ?? [] {
            var controller = window.rootViewController
            while let current = controller {
                current.setNeedsUpdateOfSupportedInterfaceOrientations()
                controller = current.presentedViewController
            }
        }
    }

    @MainActor private static var scene: UIWindowScene? {
        UIApplication.shared.connectedScenes.compactMap { $0 as? UIWindowScene }.first
    }
}

enum Haptics {
    @MainActor static func play(_ feedback: ScoreboardModel.Feedback) {
        switch feedback {
        case .point: UIImpactFeedbackGenerator(style: .medium).impactOccurred()
        case .undo: UIImpactFeedbackGenerator(style: .light).impactOccurred()
        case .setEnded: UINotificationFeedbackGenerator().notificationOccurred(.success)
        case .problem: UINotificationFeedbackGenerator().notificationOccurred(.warning)
        }
    }
}
