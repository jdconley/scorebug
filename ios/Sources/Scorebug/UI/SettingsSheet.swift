import ScorebugCore
import SwiftUI

struct CreateTeamSheet: View {
    @ObservedObject var home: HomeModel
    @ObservedObject var app: AppModel
    let created: (String) -> Void
    @State private var name = ""
    @Environment(\.dismiss) private var dismiss

    var body: some View {
        NavigationStack {
            VStack(alignment: .leading, spacing: 16) {
                SectionLabel("Team name")
                TextField("Cascade 14 Black", text: $name)
                    .textInputAutocapitalization(.words)
                    .fieldStyle()
                    .accessibilityIdentifier("createTeam.name")
                Text("The name shows on your matches. You can change it later.")
                    .font(.footnote).foregroundStyle(Theme.secondary)
                if let error = home.error { Text(error).font(.callout).foregroundStyle(Theme.warn) }
                Spacer()
                Button {
                    Task {
                        guard let id = await home.createTeam(name: name, app: app) else { return }
                        dismiss()
                        created(id)
                    }
                } label: {
                    if home.busy { ProgressView().tint(Theme.ground) } else { Text("Create team") }
                }
                .buttonStyle(BigButtonStyle())
                .disabled(name.trimmingCharacters(in: .whitespaces).isEmpty || home.busy)
                .accessibilityIdentifier("createTeam.submit")
            }
            .padding(20)
            .background(Color(hex: "#111418").ignoresSafeArea())
            .navigationTitle("New team")
            .navigationBarTitleDisplayMode(.inline)
            .toolbar { ToolbarItem(placement: .cancellationAction) { Button("Cancel") { home.error = nil; dismiss() } } }
        }
    }
}

struct SettingsSheet: View {
    @ObservedObject var app: AppModel
    @ObservedObject var camera: CameraModel
    @Environment(\.dismiss) private var dismiss
    @State private var confirmSignOut = false
    @State private var confirmDelete = false
    @State private var deleteError: String?
    @State private var renaming = false
    @State private var draftName = ""
    @State private var developer = false

    var body: some View {
        NavigationStack {
            List {
                Section {
                    AccountHeader(app: app) { draftName = app.account?.person.name ?? ""; renaming = true }
                } footer: {
                    if let error = app.error { Text(error).foregroundStyle(Theme.warn).accessibilityIdentifier("settings.error") }
                }
                if app.canSignOut { signedIn } else { deviceOnly }
                Section {
                    NavigationLink { CameraSettingsView(camera: camera) } label: {
                        LabeledContent("Camera", value: camera.settings.label)
                    }
                    .accessibilityIdentifier("settings.camera")
                }
                Section {
                    Button(role: .destructive) { confirmDelete = true } label: {
                        if app.busy { ProgressView() } else { Text("Delete account") }
                    }
                    .disabled(app.busy)
                    .accessibilityIdentifier("settings.deleteAccount")
                } footer: {
                    if let error = deleteError {
                        Text(error).foregroundStyle(Theme.warn).accessibilityIdentifier("settings.deleteAccount.error")
                    } else {
                        Text("Deletes your Scorebug account and its data for good.")
                    }
                }
                #if DEBUG
                Section("Developer") {
                    Button { developer = true } label: {
                        LabeledContent("Server", value: app.server.url.absoluteString)
                    }
                    .accessibilityIdentifier("settings.developer")
                }
                #endif
            }
            .scrollContentBackground(.hidden)
            .screenBackground()
            .navigationTitle("Settings")
            .navigationBarTitleDisplayMode(.inline)
            .toolbar { ToolbarItem(placement: .confirmationAction) { Button("Done") { dismiss() } } }
            .onAppear { app.error = nil }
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
                Button("Delete account", role: .destructive) { Task { await deleteAccount() } }
                    .accessibilityIdentifier("settings.deleteAccount.confirm")
                Button("Cancel", role: .cancel) {}
            } message: {
                Text(Self.deleteMessage)
            }
            .sheet(isPresented: $developer) { DeveloperServerSheet(app: app) }
        }
    }

    /// A device account: sign in to keep its teams.
    private var deviceOnly: some View {
        Section {
            ForEach(IdentityProvider.allCases, id: \.self) { provider in
                SignInButtons(app: app, type: .continue, providers: [provider])
                    .listRowInsets(EdgeInsets(top: 4, leading: 0, bottom: 4, trailing: 0))
                    .listRowBackground(Color.clear)
                    .listRowSeparator(.hidden)
            }
        } header: {
            Text("Keep your teams")
        } footer: {
            Text("Your teams are on this iPhone only. Sign in so you don't lose them with this phone, and to use them on another.")
        }
    }

    /// Linked sign-ins, adding the other one, and sign out.
    @ViewBuilder private var signedIn: some View {
        Section("Sign in with") {
            ForEach(IdentityProvider.allCases, id: \.self) { provider in
                if let identity = app.me?.identity(provider) {
                    LabeledContent {
                        Text(identity.email ?? "Email hidden").lineLimit(1).truncationMode(.middle)
                    } label: {
                        Label(provider.title, systemImage: provider.symbol)
                    }
                    .accessibilityIdentifier("settings.identity.\(provider.rawValue)")
                } else {
                    Button {
                        Task { provider == .apple ? await app.signInWithApple() : await app.signInWithGoogle() }
                    } label: {
                        Label("Add \(provider.title)", systemImage: "plus")
                    }
                    .disabled(app.busy)
                    .accessibilityIdentifier("settings.add.\(provider.rawValue)")
                }
            }
        }
        Section {
            Button("Sign out", role: .destructive) { confirmSignOut = true }
                .accessibilityIdentifier("settings.signOut")
        } footer: {
            Text("Recordings stay on this phone. Sign in again any time to get your teams back.")
        }
    }

    /// Exactly what DELETE /v1/me removes (apps/control-plane/src/worker/account.ts).
    static let deleteMessage = """
        This can't be undone. Scorebug deletes your account, signs you out on every device, \
        stops Sign in with Apple for Scorebug, and removes your YouTube channel connections and \
        Scorebug's access to them. A match streaming to your channel stops.

        Teams only you are on are deleted with their matches. You leave teams with other people; \
        if you're the only owner, the longest-standing member becomes owner.

        Recordings stay on this iPhone.
        """

    private func deleteAccount() async {
        deleteError = nil
        if await app.deleteAccount() { dismiss() } else { deleteError = app.error ?? "Couldn't delete your account. Try again." }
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
                    Circle().fill(Theme.raised)
                    if let initial {
                        Text(initial).font(Theme.score(26)).foregroundStyle(Theme.text)
                    } else {
                        Image(systemName: "person.fill").font(.system(size: 22)).foregroundStyle(Theme.secondary)
                    }
                }
                .frame(width: 52, height: 52)
                .accessibilityHidden(true)
                VStack(alignment: .leading, spacing: 3) {
                    Text(name ?? "Add your name").font(.headline)
                        .foregroundStyle(name == nil ? Theme.secondary : Theme.text).lineLimit(1)
                    Text(status).font(.subheadline).foregroundStyle(Theme.secondary).lineLimit(1)
                }
                Spacer(minLength: 8)
                Image(systemName: "pencil").font(.subheadline.weight(.semibold)).foregroundStyle(Theme.secondary)
            }
            .padding(.vertical, 6)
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
    var symbol: String { self == .apple ? "apple.logo" : "g.circle.fill" }
}
