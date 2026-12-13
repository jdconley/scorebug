import AuthenticationServices
import ScorebugCore
import SwiftUI
import UIKit

/// The first screen, and the one an account with no team comes back to. No sign-in wall:
/// create a team or join one straight away, on this phone's device account. Sign in is for
/// someone who already has teams, or wants to keep them.
struct WelcomeView: View {
    @ObservedObject var app: AppModel
    @ObservedObject var store: StoreModel
    let camera: CameraModel
    @StateObject private var home = HomeModel()
    @State private var sheet: Sheet?

    private enum Sheet: String, Identifiable {
        case create, join, signIn, settings, developer
        var id: String { rawValue }
    }

    var body: some View {
        GeometryReader { geometry in
            ScrollView {
                content.frame(minHeight: geometry.size.height)
            }
            .scrollBounceBehavior(.basedOnSize)
        }
        .sheet(item: $sheet) { sheet in
            switch sheet {
            case .create:
                CreateTeamSheet(home: home, app: app) { id in app.teamToOpen = id }
                    .presentationDetents([.medium, .large])
            case .join: JoinSheet(app: app)
            case .signIn: SignInSheet(app: app).presentationDetents([.medium, .large])
            case .settings: SettingsView(app: app, store: store, camera: camera)
            case .developer: DeveloperServerSheet(app: app)
            }
        }
        .onAppear { OrientationLock.set(.portrait, rotateTo: .portrait) }
    }

    private var content: some View {
        VStack(spacing: 0) {
            Spacer(minLength: 16)
            VStack(spacing: 16) {
                BrandMark()
                Text("SCOREBUG \(Text("LIVE").foregroundStyle(Theme.live))")
                    .font(Theme.score(52)).kerning(0.8)
                    .lineLimit(1).minimumScaleFactor(0.55)
                    .accessibilityLabel("Scorebug Live")
                    .accessibilityAddTraits(.isHeader)
                Text("Stream volleyball with the score on screen. Share one link for every match your team plays.")
                    .font(.body).foregroundStyle(Theme.muted).multilineTextAlignment(.center)
                    .fixedSize(horizontal: false, vertical: true)
            }
            Spacer(minLength: 16)
            VStack(spacing: 12) {
                if let error = app.error, sheet == nil {
                    Text(error).font(.callout).foregroundStyle(Theme.warn).multilineTextAlignment(.center)
                        .fixedSize(horizontal: false, vertical: true)
                        .accessibilityIdentifier("welcome.error")
                }
                if app.isAdult {
                    Button { open(.create) } label: { Label("Create a team", systemImage: "plus") }
                        .buttonStyle(BigButtonStyle())
                        .accessibilityIdentifier("welcome.createTeam")
                }
                Button { open(.join) } label: { Label("Join a team", systemImage: "person.2") }
                    .buttonStyle(BigButtonStyle(kind: .surface))
                    .accessibilityIdentifier("welcome.join")
                Text("No sign-in needed. Have a match code? Enter it under Join a team.")
                    .font(.footnote).foregroundStyle(Theme.secondary).multilineTextAlignment(.center)
                    .fixedSize(horizontal: false, vertical: true)
                    .padding(.top, 2)
                Rectangle().fill(Theme.line).frame(height: 1).padding(.top, 4)
                account
                if !app.canSignOut {
                    Button("Account settings") { open(.settings) }
                        .font(.subheadline).frame(minHeight: 44)
                }
                HStack(spacing: 24) {
                    Link("Privacy policy", destination: ScorebugService.url.appendingPathComponent("privacy"))
                        .frame(minHeight: 44)
                        .accessibilityIdentifier("welcome.privacy")
                    Link("Terms", destination: ScorebugService.url.appendingPathComponent("terms"))
                        .frame(minHeight: 44)
                }
                .font(.footnote).tint(Theme.muted)
                #if DEBUG
                Button { sheet = .developer } label: {
                    Label(app.server.url.host == ScorebugService.linkHost ? "Server: scorebug.live" : "Server: \(app.server.url.absoluteString)",
                          systemImage: "wrench.and.screwdriver")
                        .font(.footnote.weight(.medium))
                }
                .foregroundStyle(Theme.secondary).frame(minHeight: 44)
                .accessibilityIdentifier("welcome.developer")
                #endif
            }
        }
        .padding(.horizontal, 24).padding(.bottom, 16)
        .frame(maxWidth: 520).frame(maxWidth: .infinity)
    }

    /// Sign in, or (signed in with no team yet) who's signed in.
    @ViewBuilder private var account: some View {
        if app.canSignOut, let person = app.account?.person {
            Button { open(.settings) } label: {
                HStack(spacing: 6) {
                    Text("Signed in as \(person.displayName ?? "you")").foregroundStyle(Theme.secondary).lineLimit(1)
                    Text("Account").fontWeight(.semibold).foregroundStyle(Theme.text)
                }
                .font(.subheadline).frame(minHeight: 44)
            }
            .accessibilityIdentifier("welcome.account")
        } else {
            Button { open(.signIn) } label: {
                (Text("Already use Scorebug? ").foregroundStyle(Theme.secondary) + Text("Sign in").fontWeight(.semibold).foregroundStyle(Theme.text))
                    .font(.subheadline).frame(minHeight: 44)
            }
            .accessibilityIdentifier("welcome.signIn")
        }
    }

    private func open(_ next: Sheet) {
        app.error = nil; home.error = nil
        sheet = next
    }
}

/// The app icon, for Welcome.
struct BrandMark: View {
    var body: some View {
        Image("BrandIcon").resizable().interpolation(.high)
            .frame(width: 96, height: 96)
            .clipShape(RoundedRectangle(cornerRadius: 22, style: .continuous))
            .accessibilityHidden(true)
    }
}

/// A plain "G" in Google's blue, sized for the sign-in button.
struct GoogleMark: View {
    var body: some View {
        Text("G").font(.system(size: 20, weight: .bold, design: .rounded))
            .foregroundStyle(Color(hex: "#4285F4"))
            .frame(width: 28, height: 28)
            .background(.white, in: Circle())
            .overlay(Circle().stroke(Theme.line, lineWidth: 1))
            .accessibilityHidden(true)
    }
}

/// Debug builds: use a local server (`pnpm --filter @scorebug/control-plane dev:worker`).
struct DeveloperServerSheet: View {
    @ObservedObject var app: AppModel
    @State private var address = ""
    @Environment(\.dismiss) private var dismiss

    var body: some View {
        NavigationStack {
            VStack(alignment: .leading, spacing: 16) {
                SectionLabel("Server")
                TextField("https://scorebug.live", text: $address)
                    .keyboardType(.URL).textContentType(.URL)
                    .textInputAutocapitalization(.never).autocorrectionDisabled()
                    .fieldStyle()
                    .accessibilityIdentifier("developer.server")
                Text("Leave empty for scorebug.live. Changing the server starts this phone fresh on it.")
                    .font(.footnote).foregroundStyle(Theme.secondary)
                HStack(spacing: 10) {
                    ForEach(["http://localhost:8787", "http://127.0.0.1:8787"], id: \.self) { preset in
                        Button(preset.replacingOccurrences(of: "http://", with: "")) { address = preset }
                            .font(.footnote.weight(.semibold))
                            .padding(.horizontal, 10).frame(minHeight: 36)
                            .background(Theme.surface, in: Capsule())
                    }
                }
                if let error = app.error {
                    Text(error).font(.callout).foregroundStyle(Theme.warn)
                }
                Spacer()
                Button("Use this server") { if app.useServer(address) { dismiss() } }
                    .buttonStyle(BigButtonStyle())
                    .accessibilityIdentifier("developer.use")
            }
            .padding(20)
            .screenBackground()
            .navigationTitle("Developer")
            .navigationBarTitleDisplayMode(.inline)
            .toolbar { ToolbarItem(placement: .cancellationAction) { Button("Cancel") { dismiss() } } }
            .onAppear {
                address = app.server.url.host == ScorebugService.linkHost ? "" : app.server.url.absoluteString
            }
        }
    }
}

/// `ASWebAuthenticationSession`: Google's page in a system sheet that shares Safari's
/// sign-ins, finishing on `scorebug://auth`.
@MainActor final class WebAuthenticationBrowser: NSObject, SignInBrowser, ASWebAuthenticationPresentationContextProviding {
    private var session: ASWebAuthenticationSession?

    func open(_ url: URL, callbackScheme: String) async throws -> URL {
        try await withCheckedThrowingContinuation { continuation in
            let session = ASWebAuthenticationSession(url: url, callbackURLScheme: callbackScheme) { [weak self] callback, error in
                Task { @MainActor in self?.session = nil }
                if let callback { return continuation.resume(returning: callback) }
                if let error = error as? ASWebAuthenticationSessionError, error.code == .canceledLogin {
                    return continuation.resume(throwing: SignInBrowserError.cancelled)
                }
                continuation.resume(throwing: error ?? SignInBrowserError.unavailable)
            }
            session.presentationContextProvider = self
            self.session = session
            if !session.start() {
                self.session = nil
                continuation.resume(throwing: SignInBrowserError.unavailable)
            }
        }
    }

    nonisolated func presentationAnchor(for session: ASWebAuthenticationSession) -> ASPresentationAnchor {
        MainActor.assumeIsolated { KeyWindow.anchor }
    }
}
