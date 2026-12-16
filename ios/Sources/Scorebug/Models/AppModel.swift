import Combine
import Foundation
import ScorebugCore

/// App-wide state: the account and its teams, which screen is showing, and the
/// `scorebug.live/invite/…` and `/join/…` links.
///
/// A device account is created after the age and permission checks. Signing in with Apple or Google links that sign-in to it (or, if the sign-in already
/// has an account, moves this phone's teams there), so the same person can sign in on another
/// phone or after a reinstall.
@MainActor final class AppModel: ObservableObject {
    enum Route: Equatable {
        /// No team yet: create one, join one, or sign in to an account that has them.
        case welcome
        case home
        /// Scoring the team's matches, one after another.
        case scorer(TeamAccess)
        /// This phone is the team's camera.
        case camera(TeamAccess)
        /// Scoring one match joined with a match code (eligible account required).
        case guest(MatchSession)
    }

    /// A link waiting for the person to confirm, so a stray link can't join anything on its own.
    enum PendingLink: Equatable, Identifiable {
        case teamInvite(code: String)
        case matchJoin(code: String)
        var id: String {
            switch self {
            case .teamInvite(let code): "team|\(code)"
            case .matchJoin(let code): "match|\(code)"
            }
        }
    }

    typealias ClientFactory = (ScoringEndpoint) -> MatchHTTPClient

    @Published private(set) var account: Account?
    @Published private(set) var me: Me?
    @Published private(set) var youtubeConnections: [YouTubeConnection] = []
    @Published private(set) var route: Route = .welcome
    /// The route came back from storage at launch (not opened by a tap), so the camera resumes
    /// its claim rather than taking the camera back.
    private(set) var routeWasRestored = false
    @Published var pendingLink: PendingLink?
    /// A first team just made on Welcome: Home opens its page once.
    var teamToOpen: String?
    /// A match tapped on the Schedule: the scorer opens on it once, rather than following the stream.
    var matchToScore: String?
    @Published private(set) var busy = false
    @Published var error: String?
    /// The server everything goes to: scorebug.live, or the Debug override.
    @Published private(set) var server: ScoringEndpoint

    let preferences: AppPreferences
    let reviewPrompt: ReviewPromptController
    let deviceId: String
    private let store: SecureStore
    private let clientFactory: ClientFactory
    private let browser: SignInBrowser
    private let attester: DeviceAttester
    private let apple: AppleSignInSheet
    /// The phone's model ("iPhone"): the device's own name isn't available to apps.
    private let deviceModel: () -> String
    private let newID: () -> String
    var isAdult: Bool { account?.person.access == .adult }
    var eligible: Bool { isAdult || account?.person.access == .teen }

    init(store: SecureStore, preferences: AppPreferences, server: ScoringEndpoint,
         clientFactory: @escaping ClientFactory = { MatchHTTPClient(endpoint: $0) },
         browser: SignInBrowser, attester: DeviceAttester, apple: AppleSignInSheet,
         deviceModel: @escaping () -> String,
         newID: @escaping () -> String = { UUID().uuidString.lowercased() }) {
        self.store = store
        self.preferences = preferences
        self.reviewPrompt = ReviewPromptController(preferences: preferences)
        self.server = server
        self.clientFactory = clientFactory
        self.browser = browser
        self.attester = attester
        self.apple = apple
        self.deviceModel = deviceModel
        self.newID = newID
        if let saved = try? store.value(String.self, for: StoreKey.deviceId) { deviceId = saved }
        else { deviceId = newID(); try? store.setValue(deviceId, for: StoreKey.deviceId) }
        account = try? store.value(Account.self, for: StoreKey.account)
        if let saved = try? store.value(SavedRoute.self, for: StoreKey.route), let restored = restore(saved) {
            route = restored
            routeWasRestored = true
        } else {
            route = restingRoute
        }
    }

    /// Where the app rests outside a match: home once the account has a team. Until `/v1/me`
    /// answers, the last answer (kept in preferences) decides, so a relaunch doesn't flash.
    private var restingRoute: Route {
        guard account != nil else { return .welcome }
        let hasTeams = me.map { !$0.teams.isEmpty } ?? preferences.hasTeams
        return hasTeams ? .home : .welcome
    }

    private func settleRoute() {
        if !inMatchDay { route = restingRoute }
    }

    private func restore(_ saved: SavedRoute) -> Route? {
        switch saved {
        case .scorer(let teamId): access(teamId: teamId).map(Route.scorer)
        case .camera(let teamId): isAdult ? access(teamId: teamId).map(Route.camera) : nil
        case .guest(let session): .guest(session)
        }
    }

    var client: MatchHTTPClient { clientFactory(server).scoringSession(account?.token) }
    var linkHosts: Set<String> { ScorebugLink.hosts(for: server) }
    var teams: [TeamMembership] { me?.teams ?? [] }

    /// The session token and IDs for a team's match routes, when signed in.
    func access(teamId: String?) -> TeamAccess? {
        guard let account, let teamId else { return nil }
        return TeamAccess(endpoint: server.url.absoluteString, token: account.token, teamId: teamId, deviceId: deviceId)
    }

    /// What teammates see for this phone, like "JD's iPhone": on its sessions and as the camera.
    var phoneName: String { PhoneName.make(personName: me?.person.name ?? account?.person.name, model: deviceModel()) }

    /// On the scorer, camera or match-code screen.
    var inMatchDay: Bool {
        switch route {
        case .scorer, .camera, .guest: true
        case .welcome, .home: false
        }
    }

    // MARK: Account

    /// Signing out is only for an account someone can sign back in to; a device account
    /// signed out would lose its teams for good.
    var canSignOut: Bool { me.map { !$0.isDeviceOnly } ?? false }

    /// The first server request for a new device comes after age selection and acceptance.
    @discardableResult func enroll(_ enrollment: AgeEnrollment) async -> Bool {
        if eligible { return true }
        guard !busy else { return false }
        busy = true
        error = nil
        defer { busy = false }
        let client = client
        do {
            if let account {
                let person = try await client.confirmAccess(enrollment, token: account.token)
                guard self.account?.token == account.token else { return false }
                update(person)
                await refreshMe()
                return eligible
            }
            let challenge = try await client.deviceChallenge()
            let key = try await attester.attest(challenge: challenge)
            let signedIn = try await client.createDeviceAccount(challenge: challenge, keyId: key.keyId,
                attestation: key.attestation, deviceName: phoneName, enrollment: enrollment)
            try keep(signedIn)
            me = Me(person: signedIn.person, identities: [], teams: [])
            preferences.hasTeams = false
            settleRoute()
            return eligible
        } catch MatchClientError.http(409, "approval_required") {
            error = "Check the code or ask your guardian for a new one. If you already own a team or channel, contact Support."
        } catch {
            self.error = FriendlyError.message(error)
        }
        return false
    }

    /// The Sign in with Apple sheet, then the server. Links Apple to this phone's account.
    func signInWithApple() async {
        guard !busy else { return }
        busy = true; error = nil
        defer { busy = false }
        let nonce = AppleNonce.make()
        let credential: AppleCredential
        do {
            credential = try await apple.signIn(nonce: nonce.hashed)
        } catch SignInBrowserError.cancelled {
            return
        } catch {
            self.error = "Sign in with Apple didn't finish. Try again."
            return
        }
        await finishSignIn(provider: .apple) { client, token in
            try await client.signInWithApple(credential, nonce: nonce.raw, deviceName: self.phoneName, token: token)
        }
    }

    /// Google sign-in in a browser sheet, then the one-time ticket for a session token.
    /// Links Google to this phone's account.
    func signInWithGoogle() async {
        guard !busy else { return }
        busy = true; error = nil
        defer { busy = false }
        let pkce = PKCE.make()
        let callback: URL
        do {
            callback = try await browser.open(client.signInURL(challenge: pkce.challenge),
                                              callbackScheme: ScorebugService.callbackScheme)
        } catch SignInBrowserError.cancelled {
            return
        } catch {
            self.error = "Couldn't open Google sign-in. Try again."
            return
        }
        switch SignInCallback(url: callback) {
        case .ok(let ticket)?:
            await finishSignIn(provider: .google) { client, token in
                try await client.createSession(ticket: ticket, verifier: pkce.verifier, deviceName: self.phoneName, token: token)
            }
        case .cancelled?:
            return
        case .error?, nil:
            error = "Google sign-in didn't finish. Try again."
        }
    }

    /// Sends the current token with the sign-in, so the server links it to this phone's
    /// account, then keeps the session it answers with.
    private func finishSignIn(provider: IdentityProvider,
                              _ exchange: (MatchHTTPClient, String?) async throws -> SignedIn) async {
        let name = provider == .apple ? "Apple ID" : "Google account"
        do {
            let signedIn = try await exchange(client, account?.token)
            try keep(signedIn)
            me = nil
            await refreshMe()
        } catch MatchClientError.unauthorized {
            error = provider == .apple ? "Sign in with Apple didn't finish. Try again." : "Sign-in took too long. Try again."
        } catch MatchClientError.http(409, "identity_in_use") {
            error = "That \(name) is already used by another Scorebug account. Sign out, then sign in with \(provider == .apple ? "Apple" : "Google") to use it."
        } catch MatchClientError.http(409, "provider_linked") {
            error = "Your account already uses a different \(name)."
        } catch {
            self.error = FriendlyError.message(error)
        }
    }

    /// Sets the name teammates see. False (with `error`) when it's empty or didn't save.
    @discardableResult func rename(_ name: String) async -> Bool {
        let trimmed = String(name.trimmingCharacters(in: .whitespacesAndNewlines).prefix(64))
        guard !trimmed.isEmpty, let account else { return false }
        do {
            let person = try await client.renameMe(trimmed, token: account.token)
            update(person)
            return true
        } catch {
            self.error = FriendlyError.message(error)
            return false
        }
    }

    /// Revokes the session token and returns to age selection.
    /// Recordings stay.
    func signOut() async {
        guard !inMatchDay, canSignOut, let account else { return }
        try? await client.deleteSession(token: account.token)
        forgetAccount()
    }

    /// Deletes the account on the server, then starts over like sign-out. Recordings stay.
    /// False (with `error` set) when the server didn't confirm; the account is kept.
    func deleteAccount() async -> Bool {
        guard !inMatchDay, let account, !busy else { return false }
        busy = true; error = nil
        defer { busy = false }
        do {
            try await client.deleteAccount(token: account.token)
        } catch MatchClientError.unauthorized {
            // The token is already gone; nothing more this phone can delete.
        } catch {
            self.error = FriendlyError.message(error)
            return false
        }
        forgetAccount()
        busy = false
        return true
    }

    private func keep(_ signedIn: SignedIn) throws {
        let value = Account(token: signedIn.token, person: signedIn.person)
        try store.setValue(value, for: StoreKey.account)
        MatchOutbox.standard.releaseSession()
        account = value
    }

    private func update(_ person: Person) {
        guard var value = account, value.person != person else { me?.person = person; return }
        value.person = person
        account = value
        me?.person = person
        try? store.setValue(value, for: StoreKey.account)
    }

    private func forgetAccount() {
        try? store.setValue(Account?.none, for: StoreKey.account)
        MatchOutbox.standard.releaseSession()
        account = nil; me = nil; youtubeConnections = []
        preferences.hasTeams = false
        settleRoute()
    }

    /// The person and their teams. A revoked token returns to age selection.
    func refreshMe() async {
        guard let account else { return }
        do {
            let value = try await client.me(token: account.token)
            // An older request may complete after enrollment or withdrawal on the same session.
            guard self.account?.token == account.token,
                  self.account?.person.access == account.person.access else { return }
            me = value
            preferences.hasTeams = !value.teams.isEmpty
            update(value.person)
            if !eligible && inMatchDay { finish() }
            settleRoute()
        } catch MatchClientError.unauthorized {
            guard self.account?.token == account.token else { return }
            if inMatchDay { finish() }
            forgetAccount()
            error = "You've been signed out. Sign in again."
        } catch {
            self.error = FriendlyError.message(error)
        }
    }

    // MARK: YouTube

    /// Connects a YouTube channel: Google asks for the account, the channel and the `youtube`
    /// permission, then the app claims the result with its own session. Nil when it didn't finish;
    /// `error` says why, except when the person closed the sheet.
    func connectYouTube() async -> YouTubeConnection? {
        guard let account else { return nil }
        error = nil
        do {
            let start = try await client.youtubeConnectURL(token: account.token)
            let callback: URL
            do {
                callback = try await browser.open(start, callbackScheme: ScorebugService.callbackScheme)
            } catch SignInBrowserError.cancelled {
                return nil
            }
            switch YouTubeCallback(url: callback) {
            case .ok(let ticket)?:
                let connection = try await client.claimYouTubeConnection(ticket: ticket, token: account.token)
                youtubeConnections.removeAll { $0.id == connection.id }
                youtubeConnections.append(connection)
                return connection
            case .cancelled?:
                return nil
            case .scopeDenied?:
                error = "Scorebug needs permission to manage your YouTube live streams. Try again and tick the YouTube box."
            case .error?, nil:
                error = "Connecting YouTube didn't finish. Try again."
            }
        } catch MatchClientError.http(409, "youtube_no_channel") {
            error = "That Google account has no YouTube channel. Create one on YouTube, or pick another account."
        } catch MatchClientError.http(_, let code?) where code == "youtube_unavailable" || code == "youtube_quota" {
            error = "YouTube isn't answering right now. Try again in a few minutes."
        } catch MatchClientError.unauthorized {
            await refreshMe()
        } catch {
            self.error = FriendlyError.message(error)
        }
        return nil
    }

    /// Loads this person's connected YouTube channels for Settings.
    func refreshYouTubeConnections() async {
        guard let account else { youtubeConnections = []; return }
        if let connections = try? await client.youtubeConnections(token: account.token) {
            youtubeConnections = connections
        }
    }

    /// Disconnects a YouTube channel from Scorebug: stops any live broadcast on it, revokes the
    /// Google OAuth token on the server, and deletes the stored connection.
    @discardableResult func disconnectYouTubeConnection(_ id: String) async -> Bool {
        guard let account else { return false }
        error = nil
        do {
            try await client.deleteYouTubeConnection(id, token: account.token)
            youtubeConnections.removeAll { $0.id == id }
            return true
        } catch MatchClientError.http(404, "connection_not_found") {
            youtubeConnections.removeAll { $0.id == id }
            return true
        } catch MatchClientError.unauthorized {
            await refreshMe()
            return false
        } catch {
            self.error = FriendlyError.message(error)
            return false
        }
    }

    /// Keeps Settings' cached YouTube list aligned when TeamModel disconnects a channel.
    func removeCachedYouTubeConnection(_ id: String) {
        youtubeConnections.removeAll { $0.id == id }
    }

    // MARK: Debug server

    /// Debug builds: point the app at another server. Signs out, since tokens belong to one server.
    @discardableResult func useServer(_ address: String?) -> Bool {
        let trimmed = address?.trimmingCharacters(in: .whitespacesAndNewlines) ?? ""
        let endpoint: ScoringEndpoint
        if trimmed.isEmpty {
            endpoint = try! ScoringEndpoint(ScorebugService.url.absoluteString)
        } else {
            guard let custom = try? ScoringEndpoint(trimmed.contains("://") ? trimmed : "https://\(trimmed)") else {
                error = FriendlyError.message(ScoringEndpoint.ValidationError.invalidAddress)
                return false
            }
            endpoint = custom
        }
        guard !inMatchDay else { return false }
        if endpoint.canonicalAddress != server.canonicalAddress { forgetAccount() }
        preferences.serverOverride = trimmed.isEmpty ? nil : endpoint.url.absoluteString
        server = endpoint
        error = nil
        return true
    }

    // MARK: Links

    /// A universal link, or one pasted. Returns false when it isn't a Scorebug link.
    @discardableResult func open(_ text: String) -> Bool {
        switch ScorebugLink(string: text, hosts: linkHosts) {
        case .teamInvite(let code)?: pendingLink = .teamInvite(code: code)
        case .matchJoin(let code)?: pendingLink = .matchJoin(code: code)
        case nil: return false
        }
        return true
    }

    /// `name` is the name teammates will see, asked for when the account has none.
    func confirmPendingLink(name: String? = nil) async {
        guard let link = pendingLink else { return }
        pendingLink = nil
        switch link {
        case .teamInvite(let code): await acceptTeamInvite(code: code, name: name)
        case .matchJoin(let code): await join(code: code)
        }
    }

    /// Whether to ask "Your name" before joining a team: teammates would see "Unnamed".
    var needsName: Bool { account?.person.name?.isEmpty != false }

    /// Joins the team with this phone's approved account.
    /// `name` sets the name teammates see. True once the person is on the team.
    @discardableResult func acceptTeamInvite(code: String, name: String? = nil) async -> Bool {
        guard !busy else { return false }
        busy = true; error = nil
        defer { busy = false }
        guard eligible, let account else { return false }
        if let name, !name.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty, needsName { await rename(name) }
        do {
            _ = try await client.acceptTeamInvite(code: code, token: account.token)
        } catch MatchClientError.forbidden {
            error = "That invite was sent to a different email. Sign in with that account, then open the invite again."
            return false
        } catch MatchClientError.unauthorized {
            await refreshMe()
            error = "You've been signed out. Open the invite again."
            return false
        } catch MatchClientError.http(404, _) {
            error = "That team invite didn't work. Ask the team owner for a new link."
            return false
        } catch {
            self.error = FriendlyError.message(error)
            return false
        }
        busy = false
        await refreshMe()
        return true
    }

    // MARK: Joining with a code

    /// A typed or pasted code or link: six characters score one match (eligible account required);
    /// eight characters are a team invite.
    @discardableResult func join(text: String, name: String? = nil) async -> Bool {
        if case .teamInvite(let code)? = ScorebugLink(string: text, hosts: linkHosts) { return await acceptTeamInvite(code: code, name: name) }
        if let code = ScorebugLink.matchCode(from: text, hosts: linkHosts) { return await join(code: code) }
        if let code = TeamInviteCode.normalize(text) { return await acceptTeamInvite(code: code, name: name) }
        error = "Enter the code, like K7P-4QX for a match or ABCD-EFGH for a team, or paste the invite link."
        return false
    }

    @discardableResult func join(code: String) async -> Bool {
        guard !busy else { return false }
        busy = true; error = nil
        defer { busy = false }
        do {
            guard eligible else { return false }
            let redeemed = try await client.redeemInvite(code: code, deviceId: deviceId)
            guard redeemed.credential.role == .score, redeemed.credential.deviceId == deviceId,
                  redeemed.snapshot.id == redeemed.credential.gameId else { throw MatchClientError.invalidResponse }
            begin(.guest(MatchSession(endpoint: server.url.absoluteString, credential: redeemed.credential,
                                      layout: CourtLayout(), startedAt: Date())))
            return true
        } catch MatchClientError.unauthorized {
            error = FriendlyError.message(code: "invite_invalid", status: 401)
            return false
        } catch {
            self.error = FriendlyError.message(error)
            return false
        }
    }

    // MARK: Routes

    /// Opens the scorer, camera or match-code screen (kept for a relaunch), or Home.
    func begin(_ route: Route) {
        if case .camera = route, !isAdult { return }
        let saved: SavedRoute?
        switch route {
        case .scorer(let access): saved = .scorer(teamId: access.teamId)
        case .camera(let access): saved = .camera(teamId: access.teamId)
        case .guest(let session): saved = .guest(session)
        case .welcome, .home: saved = nil
        }
        do { try store.setValue(saved, for: StoreKey.route) }
        catch { self.error = FriendlyError.message(error) }
        routeWasRestored = false
        self.route = route
    }

    /// A match-code scorer's court sides, kept with its route.
    func saveLayout(_ layout: CourtLayout) {
        guard case .guest(var session) = route, session.layout != layout else { return }
        session.layout = layout
        try? store.setValue(SavedRoute.guest(session), for: StoreKey.route)
        route = .guest(session)
    }

    /// Back to Home (or Welcome).
    func finish() {
        try? store.setValue(SavedRoute?.none, for: StoreKey.route)
        routeWasRestored = false
        route = restingRoute
    }
}
