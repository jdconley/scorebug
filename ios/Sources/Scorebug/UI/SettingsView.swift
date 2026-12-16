import ScorebugCore
import StoreKit
import SwiftUI

/// Settings, from the gear on Home or Account on Welcome: who you are and how the account is
/// kept, the team tools (camera, AI agent), then sign out and delete account.
struct SettingsView: View {
    @ObservedObject var app: AppModel
    @ObservedObject var store: StoreModel
    @ObservedObject var camera: CameraModel
    @Environment(\.dismiss) private var dismiss
    @State private var confirmSignOut = false
    @State private var confirmDelete = false
    @State private var deleteError: String?
    @State private var renaming = false
    @State private var draftName = ""
    @State private var developer = false
    @State private var adding: IdentityProvider?
    @State private var disconnectYouTube: YouTubeConnection?
    @State private var disconnectingYouTubeID: String?
    @State private var showingPaywall = false
    @State private var highlightPro = false
    @State private var managingSubscriptions = false

    var body: some View {
        NavigationStack {
            ScrollView {
                VStack(alignment: .leading, spacing: 28) {
                    VStack(alignment: .leading, spacing: 10) {
                        AccountHeader(app: app) { draftName = app.account?.person.name ?? ""; renaming = true }
                        if let error = app.error {
                            Text(error).font(.footnote).foregroundStyle(Theme.warn)
                                .fixedSize(horizontal: false, vertical: true)
                                .accessibilityIdentifier("settings.error")
                        }
                    }
                    if app.canSignOut { signInWith } else { keepTeams }
                    if !app.youtubeConnections.isEmpty { youtubeChannels }
                    if app.isAdult {
                        streamingPlan
                        teamTools
                        NavigationLink { GuardianApprovals(app: app) } label: {
                            SettingsRow(symbol: "person.2.badge.gearshape", title: "Parent permissions")
                        }
                        .buttonStyle(.plain).card().accessibilityIdentifier("settings.guardian")
                    } else {
                        footnote("Ages 13–17 · You can join teams and score. Only adults can manage teams, film or go live.")
                    }
                    about
                    if app.canSignOut { signOut }
                    deleteAccount
                    #if DEBUG
                    developerServer
                    #endif
                }
                .padding(.horizontal, 20).padding(.top, 8).padding(.bottom, 32)
                .frame(maxWidth: 560).frame(maxWidth: .infinity)
            }
            .screenBackground()
            .navigationTitle("Settings")
            .navigationBarTitleDisplayMode(.inline)
            .toolbar { ToolbarItem(placement: .confirmationAction) { Button("Done") { dismiss() } } }
            .onAppear {
                app.error = nil
                store.error = nil
                store.statusMessage = nil
            }
            .task { if app.isAdult { await app.refreshYouTubeConnections() } }
            .alert("Your name", isPresented: $renaming) {
                TextField("Name", text: $draftName).textInputAutocapitalization(.words)
                Button("Save") { Task { await app.rename(draftName) } }
                Button("Cancel", role: .cancel) {}
            } message: {
                Text("Your teammates see this name.")
            }
            .confirmationDialog("Sign out of Scorebug?", isPresented: $confirmSignOut, titleVisibility: .visible) {
                Button("Sign out", role: .destructive) { Task { dismiss(); await app.signOut() } }
            } message: {
                Text("This phone starts fresh, with no teams. Sign in again to get them back.")
            }
            .alert("Delete your Scorebug account?", isPresented: $confirmDelete) {
                Button("Delete account", role: .destructive) { Task { await delete() } }
                    .accessibilityIdentifier("settings.deleteAccount.confirm")
                Button("Cancel", role: .cancel) {}
            } message: {
                Text(Self.deleteMessage)
            }
            .alert("Disconnect \(disconnectYouTube?.channelTitle ?? "YouTube channel")?", isPresented: Binding(
                get: { disconnectYouTube != nil },
                set: { if !$0 { disconnectYouTube = nil } }
            )) {
                Button("Disconnect", role: .destructive) {
                    guard let connection = disconnectYouTube else { return }
                    disconnectYouTube = nil
                    Task {
                        disconnectingYouTubeID = connection.id
                        _ = await app.disconnectYouTubeConnection(connection.id)
                        disconnectingYouTubeID = nil
                    }
                }
                .accessibilityIdentifier("settings.youtube.disconnect.confirm")
                Button("Cancel", role: .cancel) { disconnectYouTube = nil }
            } message: {
                Text(Self.disconnectYouTubeMessage)
            }
            .sheet(isPresented: $developer) { DeveloperServerSheet(app: app) }
            .sheet(isPresented: Binding(get: { app.isAdult && showingPaywall }, set: { showingPaywall = $0 })) {
                PaywallView(app: app, store: store, highlightPro: highlightPro)
            }
            .manageSubscriptionsSheet(isPresented: Binding(
                get: { app.isAdult && managingSubscriptions },
                set: { managingSubscriptions = $0 }
            ))
            .onChange(of: managingSubscriptions) { _, open in
                if !open && app.isAdult { Task { await app.refreshMe() } }
            }
        }
    }

    /// A device account: sign in to keep its teams.
    private var keepTeams: some View {
        VStack(alignment: .leading, spacing: 10) {
            SectionLabel("Keep your teams")
            Text("Your teams are on this iPhone only. Sign in so you don't lose them with this phone, and to use them on another.")
                .font(.subheadline).foregroundStyle(Theme.muted).fixedSize(horizontal: false, vertical: true)
                .padding(.bottom, 4)
            SignInButtons(app: app, type: .continue)
        }
    }

    /// Linked sign-ins, and adding the other one.
    private var signInWith: some View {
        VStack(alignment: .leading, spacing: 10) {
            SectionLabel("Sign in with")
            VStack(spacing: 0) {
                ForEach(Array(providers.enumerated()), id: \.element) { index, provider in
                    if index > 0 { Divider().overlay(Theme.line).padding(.leading, 60) }
                    identityRow(provider)
                }
            }
            .card()
        }
    }

    /// Linked sign-ins first, then the ones to add.
    private var providers: [IdentityProvider] {
        IdentityProvider.allCases.filter { app.me?.identity($0) != nil } + IdentityProvider.allCases.filter { app.me?.identity($0) == nil }
    }

    @ViewBuilder private func identityRow(_ provider: IdentityProvider) -> some View {
        if let identity = app.me?.identity(provider) {
            HStack(spacing: 14) {
                ProviderMark(provider: provider)
                VStack(alignment: .leading, spacing: 2) {
                    Text(provider.title).font(.body.weight(.semibold))
                    Text(identity.email ?? "Email hidden").font(.subheadline).foregroundStyle(Theme.secondary)
                        .lineLimit(1).truncationMode(.middle)
                }
                Spacer(minLength: 8)
                Image(systemName: "checkmark").font(.footnote.weight(.bold)).foregroundStyle(Theme.ok)
                    .accessibilityHidden(true)
            }
            .padding(.horizontal, 16).frame(minHeight: 64)
            .accessibilityElement(children: .combine)
            .accessibilityIdentifier("settings.identity.\(provider.rawValue)")
        } else {
            Button {
                adding = provider
                Task {
                    provider == .apple ? await app.signInWithApple() : await app.signInWithGoogle()
                    adding = nil
                }
            } label: {
                HStack(spacing: 14) {
                    ProviderMark(provider: provider)
                    Text("Add \(provider.title)").font(.body.weight(.semibold))
                    Spacer(minLength: 8)
                    if app.busy, adding == provider { ProgressView() } else {
                        Image(systemName: "plus").font(.subheadline.weight(.bold)).foregroundStyle(Theme.secondary)
                    }
                }
                .padding(.horizontal, 16).frame(minHeight: 64)
                .contentShape(Rectangle())
            }
            .buttonStyle(.plain)
            .disabled(app.busy)
            .accessibilityIdentifier("settings.add.\(provider.rawValue)")
        }
    }

    private var youtubeChannels: some View {
        VStack(alignment: .leading, spacing: 10) {
            SectionLabel("YouTube")
            VStack(spacing: 0) {
                ForEach(Array(app.youtubeConnections.enumerated()), id: \.element.id) { index, connection in
                    if index > 0 { Divider().overlay(Theme.line).padding(.leading, 64) }
                    HStack(spacing: 12) {
                        ChannelThumbnail(url: connection.channelThumbnail, size: 36)
                        VStack(alignment: .leading, spacing: 2) {
                            Text(connection.channelTitle).font(.body.weight(.semibold)).lineLimit(1)
                            Text(Self.youtubeStatus(connection.status))
                                .font(.footnote)
                                .foregroundStyle(connection.status == .ready ? Theme.secondary : Theme.warn)
                                .lineLimit(1)
                        }
                        Spacer(minLength: 8)
                        if disconnectingYouTubeID == connection.id {
                            ProgressView()
                                .frame(minWidth: 44, minHeight: 44)
                        } else {
                            Button(role: .destructive) { disconnectYouTube = connection } label: {
                                Text("Disconnect").font(.subheadline.weight(.semibold)).foregroundStyle(Theme.live)
                                    .fixedSize()
                                    .padding(.horizontal, 10).frame(minHeight: 44)
                            }
                            .buttonStyle(.plain)
                            .disabled(app.busy || disconnectingYouTubeID != nil)
                            .accessibilityIdentifier("settings.youtube.disconnect.\(connection.id)")
                        }
                    }
                    .padding(.leading, 16).padding(.trailing, 8).frame(minHeight: 64)
                }
            }
            .card()
            footnote("Disconnecting stops any live broadcast on that channel, revokes Scorebug's YouTube access, and deletes its stored connection right away.")
        }
    }

    private static func youtubeStatus(_ status: YouTubeStatus) -> String {
        switch status {
        case .ready: "Connected"
        case .liveDisabled: "Waiting for YouTube live"
        case .needsReconnect: "Needs reconnecting"
        }
    }

    static let disconnectYouTubeMessage = """
        Scorebug stops any live broadcast on this channel, revokes its access to YouTube, and \
        deletes the stored connection. Teams can still stream to their watch links without YouTube.
        """

    private var streamingPlan: some View {
        let entitlement = app.me?.entitlement
        let active = entitlement?.active == true
        let isStripe = active && entitlement?.source == .stripe
        return VStack(alignment: .leading, spacing: 10) {
            SectionLabel("Streaming plan")
            VStack(spacing: 0) {
                if isStripe {
                    SettingsRow(
                        symbol: "dot.radiowaves.left.and.right",
                        title: "Streaming plan",
                        value: entitlement?.shortLabel ?? "Free",
                        showsChevron: false
                    )
                    .accessibilityElement(children: .combine)
                    .accessibilityIdentifier("settings.streamingPlan")
                } else {
                    Button {
                        store.error = nil
                        store.statusMessage = nil
                        if active {
                            if entitlement?.isAppleManaged == true {
                                managingSubscriptions = true
                            } else if entitlement?.source == .comp, entitlement?.tier != .pro {
                                highlightPro = true
                                showingPaywall = true
                            }
                        } else {
                            highlightPro = false
                            showingPaywall = true
                        }
                    } label: {
                        SettingsRow(symbol: "dot.radiowaves.left.and.right", title: "Streaming plan", value: entitlement?.shortLabel ?? "Free")
                    }
                    .accessibilityIdentifier("settings.streamingPlan")
                }

                if active, entitlement?.tier == .hd, !isStripe {
                    Divider().overlay(Theme.line).padding(.leading, 58)
                    Button {
                        highlightPro = true
                        showingPaywall = true
                    } label: {
                        SettingsRow(symbol: "arrow.up.circle", title: "Upgrade to Team Pro", value: "1080p")
                    }
                    .accessibilityIdentifier("settings.upgradePro")
                }

                Divider().overlay(Theme.line).padding(.leading, 58)
                Button { Task { _ = await store.restore(app: app) } } label: {
                    HStack(spacing: 14) {
                        Image(systemName: "arrow.clockwise").font(.system(size: 17, weight: .semibold)).foregroundStyle(Theme.muted)
                            .frame(width: 28).accessibilityHidden(true)
                        Text("Restore purchases").font(.body.weight(.semibold))
                        Spacer(minLength: 8)
                        if store.restoring { ProgressView().controlSize(.small) }
                    }
                    .padding(.horizontal, 16).frame(minHeight: 56)
                    .contentShape(Rectangle())
                }
                .disabled(store.busy)
                .accessibilityIdentifier("settings.restorePurchases")
            }
            .buttonStyle(.plain)
            .card()

            if let error = store.error {
                Text(error).font(.footnote).foregroundStyle(Theme.warn).padding(.horizontal, 4)
                    .fixedSize(horizontal: false, vertical: true)
                    .accessibilityIdentifier("settings.storeError")
            } else if let status = store.statusMessage {
                footnote(status)
            } else {
                footnote(streamingPlanFootnote(entitlement))
            }
        }
    }

    private func streamingPlanFootnote(_ entitlement: EntitlementView?) -> String {
        guard let entitlement, entitlement.active else {
            return "One subscription covers up to 3 teams you own. Parents and families always watch free."
        }
        if entitlement.source == .stripe {
            if let expiresAt = entitlement.expiresAt {
                let formatted = expiresAt.formatted(date: .abbreviated, time: .omitted)
                return entitlement.willRenew
                    ? "Renews \(formatted) · Managed on scorebug.live"
                    : "Ends \(formatted) · Managed on scorebug.live"
            }
            return "Managed on scorebug.live"
        }
        if entitlement.source == .comp {
            if let expiresAt = entitlement.expiresAt {
                return "Complimentary access through \(expiresAt.formatted(date: .abbreviated, time: .omitted))."
            }
            return "Complimentary team streaming access."
        }
        if entitlement.isAppleManaged {
            if let expiresAt = entitlement.expiresAt {
                let formatted = expiresAt.formatted(date: .abbreviated, time: .omitted)
                return entitlement.willRenew
                    ? "Renews \(formatted). Tap Streaming plan to manage or cancel in the App Store."
                    : "Ends \(formatted). Tap Streaming plan to manage in the App Store."
            }
            return "Tap Streaming plan to manage or cancel in the App Store."
        }
        return "Streaming access is active on your account."
    }

    private var teamTools: some View {
        VStack(alignment: .leading, spacing: 10) {
            SectionLabel("Team tools")
            VStack(spacing: 0) {
                NavigationLink { CameraSettingsView(camera: camera) } label: {
                    SettingsRow(symbol: "camera.fill", title: "Camera", value: camera.settings.label)
                }
                .accessibilityIdentifier("settings.camera")
                Divider().overlay(Theme.line).padding(.leading, 58)
                NavigationLink { AgentConnectView(app: app) } label: {
                    SettingsRow(symbol: "sparkles", title: "AI agent", value: "Claude, Muse")
                }
                .accessibilityIdentifier("settings.agent")
            }
            .buttonStyle(.plain)
            .card()
        }
    }

    private var about: some View {
        VStack(alignment: .leading, spacing: 10) {
            SectionLabel("Scorebug Live")
            VStack(spacing: 0) {
                Link(destination: ReviewPromptController.writeReviewURL) {
                    SettingsRow(symbol: "star", title: "Rate Scorebug Live")
                }
                .buttonStyle(.plain)
                .accessibilityIdentifier("settings.rate")
                Divider().overlay(Theme.line).padding(.leading, 58)
                serviceLink("Support", path: "support", symbol: "questionmark.circle")
                Divider().overlay(Theme.line).padding(.leading, 58)
                serviceLink("Privacy policy", path: "privacy", symbol: "hand.raised")
                Divider().overlay(Theme.line).padding(.leading, 58)
                serviceLink("Terms of service", path: "terms", symbol: "doc.text")
            }
            .card()
            if let version = Bundle.main.object(forInfoDictionaryKey: "CFBundleShortVersionString") as? String,
               let build = Bundle.main.object(forInfoDictionaryKey: "CFBundleVersion") as? String {
                footnote("Version \(version) (\(build))")
            }
        }
    }

    private func serviceLink(_ title: String, path: String, symbol: String) -> some View {
        Link(destination: ScorebugService.url.appendingPathComponent(path)) {
            SettingsRow(symbol: symbol, title: title)
        }
        .buttonStyle(.plain)
        .accessibilityIdentifier("settings.\(path)")
    }

    private var signOut: some View {
        VStack(alignment: .leading, spacing: 8) {
            Button { confirmSignOut = true } label: { actionLabel("Sign out", color: Theme.text) }
                .buttonStyle(.plain)
                .accessibilityIdentifier("settings.signOut")
            footnote("Recordings stay on this phone. Sign in again any time to get your teams back.")
        }
    }

    private var deleteAccount: some View {
        VStack(alignment: .leading, spacing: 8) {
            Button(role: .destructive) { confirmDelete = true } label: {
                if app.busy { actionLabel(nil, color: Theme.live) } else { actionLabel("Delete account", color: Theme.live) }
            }
            .buttonStyle(.plain)
            .disabled(app.busy)
            .accessibilityIdentifier("settings.deleteAccount")
            if let deleteError {
                Text(deleteError).font(.footnote).foregroundStyle(Theme.warn).padding(.horizontal, 4)
                    .fixedSize(horizontal: false, vertical: true)
                    .accessibilityIdentifier("settings.deleteAccount.error")
            } else {
                footnote("Deletes your Scorebug account and its data for good.")
            }
        }
    }

    #if DEBUG
    private var developerServer: some View {
        VStack(alignment: .leading, spacing: 10) {
            SectionLabel("Developer")
            Button { developer = true } label: {
                SettingsRow(symbol: "server.rack", title: "Server", value: app.server.url.absoluteString).card()
            }
            .buttonStyle(.plain)
            .accessibilityIdentifier("settings.developer")
        }
    }
    #endif

    /// A full-width action in its own card: Sign out, Delete account. Nil shows progress.
    private func actionLabel(_ title: String?, color: Color) -> some View {
        Group {
            if let title { Text(title).font(.body.weight(.semibold)).foregroundStyle(color) } else { ProgressView() }
        }
        .frame(maxWidth: .infinity, minHeight: 54)
        .card()
        .contentShape(Rectangle())
    }

    private func footnote(_ text: String) -> some View {
        Text(text).font(.footnote).foregroundStyle(Theme.secondary).padding(.horizontal, 4)
            .fixedSize(horizontal: false, vertical: true)
    }

    /// Exactly what DELETE /v1/me removes (apps/control-plane/src/worker/account.ts).
    static let deleteMessage = """
        This can't be undone. Scorebug deletes your account, signs you out on every device, \
        stops Sign in with Apple for Scorebug, disconnects any AI agents, and removes your YouTube \
        channel connections and Scorebug's access to them. A match streaming to your channel stops.

        Teams only you are on are deleted with their matches. You leave teams with other people; \
        if you're the only owner, the longest-standing eligible adult becomes owner. Teams without a successor are paused. Deleting a parent account withdraws its permissions.

        Deleting your account does not cancel an active App Store subscription. Manage or cancel subscriptions in your Apple Account settings.

        Recordings stay on this iPhone.
        """

    private func delete() async {
        deleteError = nil
        if await app.deleteAccount() { dismiss() } else { deleteError = app.error ?? "Couldn't delete your account. Try again." }
    }
}

/// A row in a settings card that opens another screen (or displays status): symbol, title, value, optional chevron.
private struct SettingsRow: View {
    let symbol: String
    let title: String
    var value: String? = nil
    var showsChevron = true

    var body: some View {
        HStack(spacing: 14) {
            Image(systemName: symbol).font(.system(size: 17, weight: .semibold)).foregroundStyle(Theme.muted)
                .frame(width: 28).accessibilityHidden(true)
            Text(title).font(.body.weight(.semibold)).layoutPriority(1)
            Spacer(minLength: 8)
            if let value {
                Text(value).font(.subheadline.weight(.medium)).foregroundStyle(Theme.secondary)
                    .lineLimit(1).truncationMode(.middle)
            }
            if showsChevron {
                Image(systemName: "chevron.right").font(.footnote.weight(.semibold)).foregroundStyle(Theme.secondary)
                    .accessibilityHidden(true)
            }
        }
        .padding(.horizontal, 16).frame(minHeight: 56)
        .contentShape(Rectangle())
    }
}

/// Apple's logo or Google's G, at one size, for the sign-in rows.
private struct ProviderMark: View {
    let provider: IdentityProvider
    var body: some View {
        Group {
            if provider == .apple {
                Image(systemName: "apple.logo").font(.system(size: 15, weight: .semibold)).foregroundStyle(Theme.ground)
                    .frame(width: 30, height: 30).background(.white, in: Circle())
            } else {
                GoogleMark().scaleEffect(30 / 28).frame(width: 30, height: 30)
            }
        }
        .accessibilityHidden(true)
    }
}

/// Who this phone is: an initial, the name teammates see (tap to change), and how it's kept.
private struct AccountHeader: View {
    @ObservedObject var app: AppModel
    let rename: () -> Void

    var body: some View {
        Button(action: rename) {
            HStack(spacing: 14) {
                ZStack {
                    Circle().fill(Theme.line)
                    if let initial {
                        Text(initial).font(Theme.score(28)).foregroundStyle(Theme.text)
                    } else {
                        Image(systemName: "person.fill").font(.system(size: 22)).foregroundStyle(Theme.secondary)
                    }
                }
                .frame(width: 56, height: 56)
                .accessibilityHidden(true)
                VStack(alignment: .leading, spacing: 3) {
                    Text(name ?? "Add your name").font(.title3.weight(.bold))
                        .foregroundStyle(name == nil ? Theme.secondary : Theme.text).lineLimit(1)
                    Text(status).font(.subheadline).foregroundStyle(Theme.secondary).lineLimit(1)
                }
                Spacer(minLength: 8)
                Image(systemName: "pencil").font(.subheadline.weight(.semibold)).foregroundStyle(Theme.secondary)
            }
            .padding(16)
            .card()
            .contentShape(Rectangle())
        }
        .buttonStyle(.plain)
        .accessibilityLabel(name.map { "Name, \($0). \(status)" } ?? "Add your name. \(status)")
        .accessibilityHint("Changes the name your teammates see")
        .accessibilityIdentifier("settings.name")
    }

    private var name: String? { app.account?.person.name.flatMap { $0.isEmpty ? nil : $0 } }
    private var initial: String? { name?.first.map { String($0).uppercased() } }
    private var status: String {
        let linked = app.me?.identities.map(\.provider) ?? []
        switch (linked.contains(.apple), linked.contains(.google)) {
        case (true, true): return "Signed in with Apple and Google"
        case (true, false): return "Signed in with Apple"
        case (false, true): return "Signed in with Google"
        case (false, false): return "On this iPhone only"
        }
    }
}

extension IdentityProvider {
    var title: String { self == .apple ? "Apple" : "Google" }
}
