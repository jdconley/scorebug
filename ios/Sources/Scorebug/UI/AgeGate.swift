import DeclaredAgeRange
import ScorebugCore
import SwiftUI

/// Check regional requirements before showing cached routes, including deep links.
struct AgeBoundary<Content: View>: View {
    @ObservedObject var app: AppModel
    @ViewBuilder let content: () -> Content
    @State private var range: RangeCheck = .checking
    @Environment(\.scenePhase) private var phase

    var body: some View {
        Group {
            if range.allows(app.account?.person.access), app.eligible {
                content()
            } else {
                AgeGate(app: app, range: range, retry: { range = .checking })
            }
        }
        .task(id: range) {
            guard range == .checking else { return }
            #if DEBUG && targetEnvironment(simulator)
            range = .manual
            #else
            do {
                if #available(iOS 26.4, *) {
                    range = try await AgeRangeService.shared.requiredRegulatoryFeatures.contains(.declaredAgeRangeRequired) ? .request : .manual
                } else if #available(iOS 26.2, *) {
                    range = try await AgeRangeService.shared.isEligibleForAgeFeatures ? .request : .manual
                } else { range = .manual }
            } catch { range = .failed }
            #endif
        }
        .overlay {
            if #available(iOS 26, *), range == .request { SystemAgeRequest(range: $range) }
        }
        .onChange(of: range) { _, result in
            // A restored match must not prevent sign-out or deletion on a restricted device.
            guard result != .checking, result != .request, app.inMatchDay else { return }
            if !result.allows(app.account?.person.access) || !app.eligible { app.finish() }
        }
        .task(id: phase) {
            guard phase == .active else { return }
            // Withdrawal also closes an open scorer. The server checks every write.
            var first = true
            while !Task.isCancelled {
                if let person = app.account?.person, first || person.access == .teen {
                    await app.refreshMe()
                }
                first = false
                do { try await Task.sleep(for: .seconds(30)) } catch { return }
            }
        }
    }
}

private enum RangeCheck {
    case checking, request, failed, manual, child, teen, adult
    func allows(_ access: AccountAccess?) -> Bool {
        switch self {
        case .manual: true
        case .teen: access == .teen
        case .adult: access == .adult || access == .teen
        default: false
        }
    }
}

@available(iOS 26, *)
private struct SystemAgeRequest: View {
    @Environment(\.requestAgeRange) private var request
    @Binding var range: RangeCheck
    var body: some View {
        ProgressView().task {
            do {
                switch try await request(ageGates: 13, 18) {
                case .sharing(let band):
                    let minimum = band.lowerBound ?? 0
                    range = minimum >= 18 ? .adult : minimum >= 13 ? .teen : .child
                case .declinedSharing: range = .failed
                @unknown default: range = .failed
                }
            } catch { range = .failed }
        }
    }
}

private struct AgeGate: View {
    @ObservedObject var app: AppModel
    let range: RangeCheck
    let retry: () -> Void
    @State private var choice: RangeCheck?
    @State private var code = ""
    @State private var signingIn = false
    @State private var deleting = false
    @AppStorage("age.under13") private var under13 = false

    private var selection: RangeCheck {
        if range == .checking || range == .request || range == .failed || range == .child { return range }
        if under13 && range == .manual { return .child }
        if app.account?.person.access == .revoked { return .teen }
        return choice ?? range
    }

    var body: some View {
        ScrollView {
            VStack(spacing: 16) {
                BrandMark().padding(.top, 32)
                Text("SCOREBUG \(Text("LIVE").foregroundStyle(Theme.live))")
                    .font(Theme.score(42)).accessibilityLabel("Scorebug Live")
                if app.account?.person.access == .suspended {
                    Text("Account suspended").font(.title2.bold())
                    Text("Contact Support to request a review.")
                } else if app.isAdult && range == .teen {
                    Text("This device can only use a teen account. Sign out or contact Support.")
                } else { ageContent }
                if let error = app.error { Text(error).foregroundStyle(Theme.warn) }
                if app.account == nil && (selection == .manual || selection == .adult || selection == .teen) {
                    Button("Sign in to an existing account") { signingIn = true }
                        .frame(minHeight: 44).accessibilityIdentifier("age.signIn")
                }
                if app.canSignOut {
                    Button("Sign out") { Task { await app.signOut() } }.frame(minHeight: 44)
                }
                if app.account != nil {
                    Button("Delete account", role: .destructive) { deleting = true }.frame(minHeight: 44)
                }
                PolicyLinks()
            }
            .multilineTextAlignment(.center).padding(24)
            .frame(maxWidth: 510).frame(maxWidth: .infinity)
        }
        .screenBackground()
        .disabled(app.busy)
        .sheet(isPresented: $signingIn) { SignInSheet(app: app) }
        .alert("Delete your account and its data?", isPresented: $deleting) {
            Button("Delete account", role: .destructive) { Task { _ = await app.deleteAccount() } }
            Button("Cancel", role: .cancel) {}
        }
    }

    @ViewBuilder private var ageContent: some View {
        switch selection {
        case .checking, .request:
            Text("Checking age requirements…")
        case .failed:
            Text("This device needs to share an age range before you can continue.")
            Button("Try again", action: retry).buttonStyle(BigButtonStyle())
        case .manual:
            Text("What’s your age group?").font(.title2.bold())
            Text("We use your age group to set permissions. We don’t need your birthday.").foregroundStyle(Theme.muted)
            ForEach(["Under 13", "13–17", "18 or older"], id: \.self) { label in
                Button(label) {
                    if label == "Under 13" { under13 = true }
                    else { choice = label == "13–17" ? .teen : .adult }
                }
                .buttonStyle(BigButtonStyle(kind: .surface))
                .accessibilityIdentifier(label == "Under 13" ? "age.child" : label == "13–17" ? "age.teen" : "age.adult")
            }
        case .child:
            Text("The app is for ages 13 and up.").font(.title2.bold())
            Text("You can watch a match with a parent or guardian using the team’s link in a browser. No account is needed.")
        case .teen:
            Text("Parent permission").font(.title2.bold())
            if app.account?.person.access == .revoked {
                Text("Permission was withdrawn. Ask your parent or guardian for a new code to resume scoring.")
                    .foregroundStyle(Theme.warn)
            }
            Text("Ask a parent or legal guardian to sign in on their phone and open Settings → Parent permissions. Enter their 10-character code to join teams and score. Only adults can film and stream.")
            TextField("Permission code", text: $code)
                .textInputAutocapitalization(.characters).autocorrectionDisabled()
                .fieldStyle().accessibilityIdentifier("age.code")
            accept(.teen(code: cleanedCode)).disabled(cleanedCode.count != 10)
        case .adult:
            Text("Adult account").font(.title2.bold())
            Text("I’m 18 or older. Before filming, I’ll follow venue and league rules and get permission to record and share, including permission for minors. Anyone with the watch link can view a stream. Connected YouTube channels broadcast publicly.")
            accept(.adult)
        }
    }

    private var cleanedCode: String { code.uppercased().filter { !$0.isWhitespace && $0 != "-" } }

    private func accept(_ enrollment: AgeEnrollment) -> some View {
        VStack(spacing: 12) {
            Text("By continuing you agree to the Terms and acknowledge the Privacy policy.")
                .font(.footnote).foregroundStyle(Theme.muted)
            Button("Agree and continue") { Task { await app.enroll(enrollment) } }
                .buttonStyle(BigButtonStyle()).accessibilityIdentifier("age.accept")
            if range == .manual && app.account?.person.access != .revoked {
                Button("Back") { choice = nil; code = ""; app.error = nil }.frame(minHeight: 44)
            }
        }
    }
}

private struct PolicyLinks: View {
    var body: some View {
        HStack(spacing: 20) {
            Link("Terms", destination: ScorebugService.url.appendingPathComponent("terms"))
            Link("Privacy policy", destination: ScorebugService.url.appendingPathComponent("privacy"))
            Link("Support", destination: ScorebugService.url.appendingPathComponent("support"))
        }.font(.footnote).frame(minHeight: 44)
    }
}

struct GuardianApprovals: View {
    @ObservedObject var app: AppModel
    @State private var teens: [TeenApproval] = []
    @State private var code: String?
    @State private var consent = false
    @State private var withdrawing: TeenApproval?
    @State private var busy = false
    @State private var error: String?

    var body: some View {
        ScrollView {
            VStack(alignment: .leading, spacing: 18) {
                if !app.canSignOut {
                    Text("Sign in with Apple or Google in Settings to manage your teen’s permissions.")
                } else {
                    Text("For parents and legal guardians").font(.title2.bold())
                    Text("Your teen can join teams, see video, and score from a phone or Watch. Teammates can see their name. Scores and match details can appear on the team’s watch page and YouTube. Teens can’t broadcast or manage a team.")
                    Text("I’m the parent or legal guardian of a teen aged 13–17. I accept the Terms for them, consent to the data use in the Privacy policy and agree to supervise them.")
                    PolicyLinks()
                    if let code {
                        Text(code).font(.title.monospaced().bold()).textSelection(.enabled)
                        Text("Share only with your teen. This code works once for 15 minutes.").foregroundStyle(Theme.muted)
                        Button("Cancel code") { Task { await withdraw(nil) } }.frame(minHeight: 44)
                    } else {
                        Button("Approve and get a code") { consent = true }
                            .buttonStyle(BigButtonStyle()).accessibilityIdentifier("guardian.create")
                    }
                    SectionLabel("Approved teens")
                    if teens.isEmpty { Text("No active permissions.").foregroundStyle(Theme.muted) }
                    ForEach(teens) { teen in
                        VStack(alignment: .leading) {
                            Text(teen.name ?? "Teen account").font(.headline)
                            Text(Date(timeIntervalSince1970: teen.approvedAt / 1000).formatted())
                            Button("Withdraw permission", role: .destructive) { withdrawing = teen }.frame(minHeight: 44)
                        }
                    }
                    Button("Refresh permissions") { Task { await load() } }.frame(minHeight: 44)
                }
                if let error { Text(error).foregroundStyle(Theme.warn) }
            }.padding(22).frame(maxWidth: 560)
        }
        .screenBackground().navigationTitle("Parent permissions").navigationBarTitleDisplayMode(.inline)
        .disabled(busy)
        .task { if app.canSignOut { await load() } }
        .alert("Approve one teen account?", isPresented: $consent) {
            Button("Approve") { Task { await issue() } }
            Button("Cancel", role: .cancel) {}
        } message: { Text("This replaces any unused code. You can withdraw permission here at any time.") }
        .alert("Withdraw permission?", isPresented: Binding(get: { withdrawing != nil }, set: { if !$0 { withdrawing = nil } }), presenting: withdrawing) { teen in
            Button("Withdraw", role: .destructive) { Task { await withdraw(teen.id) } }
            Button("Cancel", role: .cancel) {}
        } message: { _ in Text("This stops access to scoring and teams. It does not delete the account.") }
    }

    private func issue() async {
        guard let token = app.account?.token else { return }
        busy = true; error = nil
        defer { busy = false }
        do { code = try await app.client.guardianCode(token: token) }
        catch { self.error = FriendlyError.message(error) }
    }

    private func load() async {
        guard let token = app.account?.token else { return }
        do {
            let list = try await app.client.approvals(token: token)
            if list.contains(where: { teen in !teens.contains(where: { $0.id == teen.id }) }) { code = nil }
            teens = list
            error = nil
        } catch { self.error = FriendlyError.message(error) }
    }

    private func withdraw(_ id: String?) async {
        guard let token = app.account?.token else { return }
        busy = true; error = nil
        defer { busy = false }
        do {
            try await app.client.withdrawApproval(teen: id, token: token)
            if id == nil { code = nil }
            await load()
        } catch { self.error = FriendlyError.message(error) }
    }
}
