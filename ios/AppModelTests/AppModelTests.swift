import Foundation
import ScorebugCore
import XCTest

/// Stands in for `ASWebAuthenticationSession`: the fake server plays Google and the Worker's callback.
@MainActor final class FakeSignInBrowser: SignInBrowser {
    let server: FakeScorebugServer
    /// Who signs in on Google's page; nil closes the sheet.
    var email: String? = "jd@example.com"
    var opened: [URL] = []
    init(server: FakeScorebugServer) { self.server = server }

    func open(_ url: URL, callbackScheme: String) async throws -> URL {
        XCTAssertEqual(callbackScheme, "scorebug")
        opened.append(url)
        guard let email else { throw SignInBrowserError.cancelled }
        if url.host == "accounts.google.test" { return await server.authorizeYouTube(url) }
        return await server.authorize(url, as: email)
    }
}

/// Stands in for `DCAppAttestService`.
@MainActor final class FakeAttester: DeviceAttester {
    var fails = false
    var challenges: [String] = []
    func attest(challenge: String) async throws -> (keyId: String, attestation: Data) {
        challenges.append(challenge)
        if fails { throw URLError(.notConnectedToInternet) }
        return (Data(repeating: UInt8(challenges.count), count: 32).base64EncodedString(), Data("attestation".utf8))
    }
}

/// Stands in for the Sign in with Apple sheet. Its identity token carries the hashed nonce,
/// which the fake server checks against the raw nonce the app sends.
@MainActor final class FakeAppleSheet: AppleSignInSheet {
    /// Who signs in; nil closes the sheet.
    var subject: String? = "001.sam"
    var email: String? = "sam@privaterelay.appleid.com"
    var givenName: String? = "Sam"
    var familyName: String? = "Lee"
    func signIn(nonce hashed: String) async throws -> AppleCredential {
        guard let subject else { throw SignInBrowserError.cancelled }
        return AppleCredential(identityToken: "apple|\(subject)|\(email ?? "")|\(hashed)", authorizationCode: "code",
                               givenName: givenName, familyName: familyName)
    }
}

/// An app talking to `server`, with fakes for Google, Apple and App Attest.
@MainActor func makeTestApp(server: FakeScorebugServer, store: SecureStore = MemorySecureStore(),
                            defaults: UserDefaults = UserDefaults(suiteName: UUID().uuidString)!,
                            browser: FakeSignInBrowser? = nil, attester: FakeAttester? = nil,
                            apple: FakeAppleSheet? = nil, newID: (() -> String)? = nil) -> AppModel {
    AppModel(store: store, preferences: AppPreferences(defaults: defaults), server: try! ScoringEndpoint("https://scorebug.live"),
             clientFactory: { MatchHTTPClient(endpoint: $0, transport: { try await server.respond($0) }) },
             browser: browser ?? FakeSignInBrowser(server: server), attester: attester ?? FakeAttester(), apple: apple ?? FakeAppleSheet(),
             deviceName: { "JD's iPhone" }, newID: newID ?? { UUID().uuidString.lowercased() })
}

@MainActor final class AppModelTests: XCTestCase {
    private var server: FakeScorebugServer!
    private var store: MemorySecureStore!
    private var defaults: UserDefaults!
    private var browser: FakeSignInBrowser!
    private var attester: FakeAttester!
    private var apple: FakeAppleSheet!
    private var ids: [String] = []

    override func setUp() async throws {
        server = FakeScorebugServer()
        store = MemorySecureStore()
        defaults = UserDefaults(suiteName: "scorebug.tests.\(UUID().uuidString)")!
        browser = FakeSignInBrowser(server: server)
        attester = FakeAttester()
        apple = FakeAppleSheet()
        ids = (1...20).map { "00000000-0000-4000-8000-\(String(format: "%012d", $0))" }
    }

    private func makeApp() -> AppModel {
        makeTestApp(server: server, store: store, defaults: defaults, browser: browser, attester: attester, apple: apple,
                    newID: { [unowned self] in ids.removeFirst() })
    }

    private func factory() -> AppModel.ClientFactory {
        let server = server!
        return { MatchHTTPClient(endpoint: $0, transport: { try await server.respond($0) }) }
    }

    // MARK: First run

    func testFirstLaunchMintsADeviceAccountAndShowsWelcome() async throws {
        let app = makeApp()
        XCTAssertEqual(app.route, .welcome)
        XCTAssertNil(app.account)
        let ready = await app.ensureAccount()
        XCTAssertTrue(ready, String(describing: app.error))
        XCTAssertEqual(app.route, .welcome, "no teams yet: create, join or sign in")
        let account = try XCTUnwrap(app.account)
        XCTAssertNil(account.person.email)
        XCTAssertEqual(try store.value(Account.self, for: StoreKey.account), account, "the token lives in the Keychain")
        XCTAssertEqual(attester.challenges, ["challenge-1"], "the key is attested against the server's challenge")
        let device = await server.requests.first { $0.path == "/v1/auth/device" }
        XCTAssertNil(device?.token)
        XCTAssertEqual(device?.body?["deviceName"] as? String, "JD's iPhone")
        XCTAssertFalse(app.canSignOut, "a device account has nothing to sign back in with")

        let again = await app.ensureAccount()
        XCTAssertTrue(again)
        XCTAssertEqual(app.account, account, "one device account per install")
        XCTAssertEqual(makeApp().account, account)
    }

    func testAttestationFailureLeavesWelcomeWithAnErrorAndSignInStillWorks() async throws {
        attester.fails = true
        let app = makeApp()
        let ready = await app.ensureAccount()
        XCTAssertFalse(ready)
        XCTAssertNotNil(app.error)
        XCTAssertNil(app.account)
        XCTAssertEqual(app.route, .welcome)

        await app.signInWithApple()
        XCTAssertNil(app.error)
        XCTAssertEqual(app.account?.person.email, "sam@privaterelay.appleid.com")
        let signIn = await server.requests.first { $0.path == "/v1/auth/apple" }
        XCTAssertNil(signIn?.token, "no device account, no bearer")
    }

    func testARefusedAttestationExplainsItself() async {
        await server.set(refuseAttestation: true)
        let app = makeApp()
        let ready = await app.ensureAccount()
        XCTAssertFalse(ready)
        XCTAssertNotNil(app.error)
        XCTAssertNil(app.account)
        let retried = await app.ensureAccount()
        XCTAssertTrue(retried, "a fresh challenge and key on the next try")
    }

    func testCreatingTheFirstTeamLandsOnHome() async {
        let app = makeApp()
        let home = HomeModel(clientFactory: factory())
        let id = await home.createTeam(name: "Cascade 14 Black", app: app)
        XCTAssertNotNil(id, String(describing: home.error))
        XCTAssertNotNil(app.account, "creating a team makes the device account first")
        XCTAssertEqual(app.route, .home)
        XCTAssertEqual(makeApp().route, .home, "a relaunch goes straight home")
    }

    // MARK: Sign in and linking

    func testAppleSignInSendsTheDeviceTokenAndKeepsTheNewOne() async throws {
        let app = makeApp()
        _ = await app.ensureAccount()
        let device = try XCTUnwrap(app.account)
        await app.signInWithApple()
        XCTAssertNil(app.error)
        let request = await server.requests.first { $0.path == "/v1/auth/apple" }
        XCTAssertEqual(request?.token, device.token, "the device account is the one Apple links to")
        XCTAssertEqual(request?.body?["givenName"] as? String, "Sam")
        XCTAssertNotEqual(request?.body?["nonce"] as? String, nil)
        let account = try XCTUnwrap(app.account)
        XCTAssertNotEqual(account.token, device.token)
        XCTAssertEqual(account.person.id, device.person.id)
        XCTAssertEqual(account.person.name, "Sam Lee")
        XCTAssertEqual(try store.value(Account.self, for: StoreKey.account), account)
        XCTAssertEqual(app.me?.identities.map(\.provider), [.apple])
        XCTAssertTrue(app.canSignOut)
    }

    func testAppleSignInToAnAccountWithTeamsMovesOverAndGoesHome() async throws {
        await server.addTeam("t1", name: "Cascade 14 Black", member: "p-coach", role: .owner)
        await server.addAppleAccount(subject: "001.sam", email: "sam@privaterelay.appleid.com", team: "t1")
        let app = makeApp()
        _ = await app.ensureAccount()
        await app.signInWithApple()
        XCTAssertNil(app.error)
        XCTAssertEqual(app.account?.person.id, "p-apple-001.sam")
        XCTAssertEqual(app.route, .home)
        XCTAssertEqual(app.teams.map(\.id), ["t1"])
    }

    func testClosingTheAppleSheetIsNotAnError() async {
        apple.subject = nil
        let app = makeApp()
        _ = await app.ensureAccount()
        let device = app.account
        await app.signInWithApple()
        XCTAssertNil(app.error)
        XCTAssertEqual(app.account, device)
    }

    func testGoogleSignInExchangesTheTicketWithThePKCEVerifierAndTheDeviceToken() async throws {
        await server.signedIn("jd@example.com", token: "other-phone", team: "t1")
        let app = makeApp()
        _ = await app.ensureAccount()
        let device = try XCTUnwrap(app.account)
        await app.signInWithGoogle()
        XCTAssertNil(app.error)
        XCTAssertEqual(app.route, .home)
        XCTAssertEqual(app.account?.person.email, "jd@example.com")
        XCTAssertEqual(app.teams.map(\.name), ["Cascade 14 Black"])

        let start = try XCTUnwrap(browser.opened.first)
        XCTAssertEqual(start.host, "scorebug.live")
        XCTAssertEqual(start.path, "/v1/auth/google/start")
        let challenge = URLComponents(url: start, resolvingAgainstBaseURL: false)?.queryItems?.first { $0.name == "challenge" }?.value
        XCTAssertEqual(challenge?.count, 43, "only the S256 challenge goes through the browser")
        let exchange = await server.requests.first { $0.path == "/v1/auth/session" }
        let verifier = try XCTUnwrap(exchange?.body?["verifier"] as? String)
        XCTAssertEqual(PKCE.challenge(for: verifier), challenge)
        XCTAssertEqual(exchange?.body?["deviceName"] as? String, "JD's iPhone")
        XCTAssertEqual(exchange?.token, device.token)

        let relaunched = makeApp()
        XCTAssertEqual(relaunched.route, .home)
        XCTAssertEqual(relaunched.account, app.account)
        XCTAssertEqual(relaunched.deviceId, app.deviceId, "one device ID per install")
    }

    func testClosingTheGoogleSheetIsNotAnError() async {
        browser.email = nil
        let app = makeApp()
        await app.signInWithGoogle()
        XCTAssertNil(app.error)
        XCTAssertNil(app.account)
    }

    func testAReplayedTicketOrWrongVerifierIsRefused() async throws {
        let app = makeApp()
        // The ticket from someone else's sign-in, without their verifier.
        let stolen = await server.authorize(URL(string: "https://scorebug.live/v1/auth/google/start?challenge=\(PKCE.make().challenge)")!,
                                            as: "jd@example.com")
        guard case .ok(let ticket)? = SignInCallback(url: stolen) else { return XCTFail() }
        do {
            _ = try await app.client.createSession(ticket: ticket, verifier: PKCE.make().verifier, deviceName: "x", token: nil)
            XCTFail("a ticket is useless without its verifier")
        } catch let error as MatchClientError { XCTAssertEqual(error, .unauthorized) }
    }

    func testAnAppleIDOnAnotherAccountExplainsItself() async throws {
        await server.addAppleAccount(subject: "001.sam", email: nil)
        let app = makeApp()
        await app.signInWithGoogle()
        let google = try XCTUnwrap(app.account)
        await app.signInWithApple()
        XCTAssertEqual(app.error, "That Apple ID is already used by another Scorebug account. Sign out, then sign in with Apple to use it.")
        XCTAssertEqual(app.account, google, "still signed in as before")
    }

    func testRenameUpdatesTheName() async {
        let app = makeApp()
        _ = await app.ensureAccount()
        let renamed = await app.rename("  Sam ")
        XCTAssertTrue(renamed)
        XCTAssertEqual(app.account?.person.name, "Sam")
        XCTAssertEqual(app.me?.person.name, "Sam")
        let empty = await app.rename("   ")
        XCTAssertFalse(empty)
    }

    // MARK: Sign out and deletion

    func testSignOutMintsAFreshDeviceAccount() async throws {
        let app = makeApp()
        await app.signInWithGoogle()
        let token = try XCTUnwrap(app.account?.token)
        let person = try XCTUnwrap(app.account?.person.id)
        await app.signOut()
        XCTAssertEqual(app.route, .welcome)
        let fresh = try XCTUnwrap(app.account)
        XCTAssertNil(fresh.person.email)
        XCTAssertNotEqual(fresh.person.id, person)
        XCTAssertEqual(try store.value(Account.self, for: StoreKey.account), fresh)
        let revoked = await server.revokedSessions
        XCTAssertTrue(revoked.contains(token))
    }

    func testSignOutIsNotOfferedToADeviceOnlyAccount() async throws {
        let app = makeApp()
        _ = await app.ensureAccount()
        let device = try XCTUnwrap(app.account)
        XCTAssertFalse(app.canSignOut)
        await app.signOut()
        XCTAssertEqual(app.account, device, "signing out would lose a device account's teams for good")
        let revoked = await server.revokedSessions
        XCTAssertEqual(revoked, [])
    }

    func testDeleteAccountDeletesOnTheServerAndMintsAFreshOne() async throws {
        await server.addTeam("t1", name: "Cascade 14 Black", member: "p-jd", role: .owner)
        let app = makeApp()
        await app.signInWithGoogle()
        let token = try XCTUnwrap(app.account?.token)
        let deleted = await app.deleteAccount()
        XCTAssertTrue(deleted)
        XCTAssertNil(app.error)
        XCTAssertEqual(app.route, .welcome)
        XCTAssertNil(app.account?.person.email, "a fresh device account")
        XCTAssertEqual(app.teams, [])
        let request = await server.requests.first { $0.method == "DELETE" }
        XCTAssertEqual(request?.path, "/v1/me")
        let stillSignedIn = await server.sessions[token]
        XCTAssertNil(stillSignedIn)
        let team = await server.teams["t1"]
        XCTAssertNil(team, "a team only they were on is gone")
    }

    func testADeviceAccountCanBeDeleted() async throws {
        let app = makeApp()
        _ = await app.ensureAccount()
        let device = try XCTUnwrap(app.account)
        let deleted = await app.deleteAccount()
        XCTAssertTrue(deleted)
        XCTAssertNotEqual(app.account?.person.id, device.person.id)
    }

    func testDeleteAccountKeepsTheAccountWhenTheServerFails() async throws {
        let app = makeApp()
        await app.signInWithGoogle()
        let account = app.account
        await server.set(failNextWith: .notConnectedToInternet)
        let deleted = await app.deleteAccount()
        XCTAssertFalse(deleted)
        XCTAssertNotNil(app.error)
        XCTAssertEqual(app.account, account)
        XCTAssertEqual(try store.value(Account.self, for: StoreKey.account), account)
    }

    func testDeleteAccountIsRefusedMidMatch() async {
        let app = makeApp()
        await app.signInWithGoogle()
        app.begin(MatchSession(kind: .scoring, endpoint: "https://scorebug.live",
                               credential: MatchCredential(gameId: "m1", deviceId: "d", role: .score, token: "t"),
                               recordOnly: true, layout: CourtLayout(), startedAt: Date(), teamId: "t1"))
        let deleted = await app.deleteAccount()
        XCTAssertFalse(deleted)
        XCTAssertNotNil(app.account)
        let requests = await server.requests
        XCTAssertFalse(requests.contains { $0.method == "DELETE" && $0.path == "/v1/me" })
    }

    func testARevokedTokenSignsOutOnTheNextRefresh() async throws {
        let app = makeApp()
        await app.signInWithGoogle()
        let person = app.account?.person.id
        await server.revoke(token: try XCTUnwrap(app.account?.token))
        await app.refreshMe()
        XCTAssertEqual(app.route, .welcome)
        XCTAssertNotEqual(app.account?.person.id, person, "a fresh device account")
        XCTAssertEqual(app.error, "You've been signed out. Sign in again.")
    }

    func testDebugServerOverrideForgetsTheAccount() async throws {
        let app = makeApp()
        await app.signInWithGoogle()
        XCTAssertFalse(app.useServer("http://public.example.com"))
        XCTAssertNotNil(app.account, "an invalid address changes nothing")
        XCTAssertTrue(app.useServer("http://localhost:8787"))
        XCTAssertNil(app.account)
        XCTAssertEqual(app.route, .welcome)
        XCTAssertEqual(app.server.url.absoluteString, "http://localhost:8787")
        XCTAssertEqual(app.preferences.serverOverride, "http://localhost:8787")
        XCTAssertEqual(app.client.signInURL(challenge: "c").host, "localhost")
        XCTAssertTrue(app.open("http://localhost:8787/join/K7P4QX"), "links on the debug server are trusted")
        XCTAssertTrue(app.useServer(""))
        XCTAssertEqual(app.server.url.absoluteString, "https://scorebug.live")
        XCTAssertNil(app.preferences.serverOverride)
    }

    // MARK: Team invites

    func testTeamInviteLinkJoinsWithTheDeviceAccount() async throws {
        await server.addTeam("t1", name: "Cascade 14 Black", member: "p-jd", role: .owner)
        await server.addTeamInvite(code: "ABCD2345", teamId: "t1")
        let app = makeApp()
        XCTAssertTrue(app.open("https://scorebug.live/invite/ABCD-2345"))
        XCTAssertEqual(app.pendingLink, .teamInvite(code: "ABCD2345"), "a link never joins without a tap")
        XCTAssertNil(app.account)
        await app.confirmPendingLink(name: "Mom")
        XCTAssertEqual(app.route, .home, String(describing: app.error))
        XCTAssertEqual(app.teams.map(\.id), ["t1"])
        XCTAssertEqual(app.teams.first?.role, .member)
        XCTAssertNil(app.account?.person.email, "no sign-in needed to join")
        XCTAssertEqual(app.account?.person.name, "Mom", "teammates see the name")
        XCTAssertTrue(browser.opened.isEmpty)
    }

    func testTeamInviteWhenSignedInAcceptsIt() async {
        await server.addTeam("t2", name: "Summit 14 Red", member: "p-coach", role: .owner)
        await server.addTeamInvite(code: "WXYZ2345", teamId: "t2")
        let app = makeApp()
        await app.signInWithGoogle()
        XCTAssertTrue(app.open("https://scorebug.live/invite/wxyz2345"))
        await app.confirmPendingLink()
        XCTAssertEqual(app.teams.map(\.name), ["Summit 14 Red"])
        let accepts = await server.requests.filter { $0.path == "/v1/team-invites/accept" }
        XCTAssertEqual(accepts.first?.body?["code"] as? String, "WXYZ2345")
    }

    func testTeamInviteForAnotherEmailExplainsItself() async {
        await server.addTeam("t2", name: "Summit 14 Red", member: "p-coach", role: .owner)
        await server.addTeamInvite(code: "WXYZ2345", teamId: "t2", email: "dad@example.com")
        let app = makeApp()
        let joined = await app.join(text: "WXYZ-2345")
        XCTAssertFalse(joined)
        XCTAssertEqual(app.error, "That invite was sent to a different email. Sign in with that account, then open the invite again.")
        let unknown = await app.acceptTeamInvite(code: "ZZZZ2345")
        XCTAssertFalse(unknown)
        XCTAssertEqual(app.error, "That team invite didn't work. Ask the team owner for a new link.")
    }

    func testNonScorebugTextIsNotALink() {
        let app = makeApp()
        XCTAssertFalse(app.open("https://example.com/join/K7P4QX"))
        XCTAssertNil(app.pendingLink)
    }

    // MARK: Joining a match with a code

    func testJoinLinkOnASignedOutPhoneOpensTheScorer() async throws {
        await server.addMatch(makeSnapshot(scorer: "filming-phone"), team: "t1")
        await server.addInvite(code: "K7P4QX", gameId: "m1")
        let app = makeApp()
        XCTAssertTrue(app.open("https://scorebug.live/join/k7p-4qx"))
        await app.confirmPendingLink()
        guard case .scoring(let session) = app.route else { return XCTFail("\(app.route) \(String(describing: app.error))") }
        XCTAssertEqual(session.credential.role, .score)
        XCTAssertEqual(session.credential.gameId, "m1")
        XCTAssertEqual(session.credential.deviceId, app.deviceId)
        XCTAssertEqual(session.endpoint, "https://scorebug.live")
        XCTAssertNil(session.teamId)
        XCTAssertNil(app.account, "a match code never signs anyone in")

        app.finish(lastSnapshot: nil)
        XCTAssertEqual(app.route, .welcome, "a phone with no team goes back to welcome")
    }

    func testBareCodeAndBadInput() async {
        await server.addMatch(makeSnapshot(scorer: "filming-phone"), team: "t1")
        await server.addInvite(code: "K7P4QX", gameId: "m1")
        let app = makeApp()
        let nonsense = await app.join(text: "hello")
        XCTAssertFalse(nonsense)
        XCTAssertTrue(app.error?.hasPrefix("Enter the code") == true)
        let joined = await app.join(text: "k7p 4qx")
        XCTAssertTrue(joined, String(describing: app.error))
    }

    func testEndedMatchInviteExplainsItself() async {
        await server.addMatch(makeSnapshot(status: .ended))
        await server.addInvite(code: "K7P4QX", gameId: "m1")
        let app = makeApp()
        _ = await app.join(text: "https://scorebug.live/join/K7P4QX")
        XCTAssertEqual(app.error, "That match has ended.")
    }

    func testUnknownMatchCodeSaysSo() async {
        let app = makeApp()
        _ = await app.join(text: "https://scorebug.live/join/ZZZZZZ")
        XCTAssertEqual(app.error, "That invite code didn't work. Check it and try again.")
    }

    // MARK: Sessions

    func testSessionSurvivesRelaunchAndLayoutIsSaved() async {
        await server.addTeam("t1", name: "Cascade 14 Black", member: "p-jd", role: .owner)
        let app = makeApp()
        await app.signInWithGoogle()
        let credential = MatchCredential(gameId: "m1", deviceId: "d", role: .score, token: "t")
        app.begin(MatchSession(kind: .filming, endpoint: "https://scorebug.live", credential: credential,
                               recordOnly: false, layout: CourtLayout(), startedAt: Date(), teamId: "t1"))
        var swapped = CourtLayout(); swapped.swap()
        app.saveLayout(swapped)
        let relaunched = makeApp()
        guard case .filming(let session) = relaunched.route else { return XCTFail() }
        XCTAssertEqual(session.layout.leftTeam, .team2)
        XCTAssertEqual(session.teamId, "t1")

        relaunched.finish(lastSnapshot: makeSnapshot(home: 15, away: 12, set: 3, homeSets: 2, awaySets: 1, status: .ended))
        XCTAssertEqual(relaunched.route, .home)
        XCTAssertEqual(relaunched.preferences.lastMatch?.title, "CASCADE 2–1 SUMMIT")
        XCTAssertEqual(relaunched.preferences.lastMatch?.final, true)
        XCTAssertFalse(MatchRecap(snapshot: makeSnapshot(home: 5, homeSets: 1, status: .ended), date: Date()).final,
                       "ended early is not a final")
        let early = MatchRecap(snapshot: makeSnapshot(home: 7, away: 4, status: .ended), date: Date())
        XCTAssertEqual(early.title, "CASCADE 7–4 SUMMIT", "a match ended early shows the set's points, not 0–0 sets")
        XCTAssertEqual(early.status, "Ended early in set 1")
        XCTAssertNil(try store.value(MatchSession.self, for: StoreKey.session))
    }

    func testSignOutIsRefusedMidMatch() async {
        let app = makeApp()
        await app.signInWithGoogle()
        app.begin(MatchSession(kind: .scoring, endpoint: "https://scorebug.live",
                               credential: MatchCredential(gameId: "m1", deviceId: "d", role: .score, token: "t"),
                               recordOnly: true, layout: CourtLayout(), startedAt: Date(), teamId: "t1"))
        await app.signOut()
        XCTAssertNotNil(app.account)
    }
}

// MARK: Home

@MainActor final class HomeModelTests: XCTestCase {
    private var server: FakeScorebugServer!
    private var app: AppModel!

    override func setUp() async throws {
        server = FakeScorebugServer()
        let server = server!
        await server.addTeam("t1", name: "Cascade 14 Black", member: "p-jd", role: .owner)
        await server.addTeam("t2", name: "Summit 14 Red", member: "p-jd", role: .member)
        app = makeTestApp(server: server)
        await app.signInWithGoogle()
    }

    private func makeHome() -> HomeModel {
        let server = server!
        return HomeModel(clientFactory: { MatchHTTPClient(endpoint: $0, transport: { try await server.respond($0) }) })
    }

    func testEachTeamShowsItsOwnActiveMatch() async {
        await server.addMatch(makeSnapshot(id: "m1", scorer: "other-phone"), team: "t1")
        await server.addMatch(makeSnapshot(id: "m2", status: .ended), team: "t2")
        let home = makeHome()
        await home.refresh(app)
        XCTAssertEqual(app.teams.map(\.role), [.owner, .member])
        XCTAssertEqual(home.activeMatches.keys.sorted(), ["t1"])
        XCTAssertEqual(home.activeMatches["t1"]?.id, "m1")
        let paths = await server.requests.map(\.path)
        XCTAssertTrue(paths.contains("/v1/teams/t1/matches/active"))
        XCTAssertTrue(paths.contains("/v1/teams/t2/matches/active"))
    }

    func testOpeningATeamMatchJoinsWithTheSessionToken() async throws {
        await server.addMatch(makeSnapshot(id: "m1", scorer: "other-phone"), team: "t1")
        let home = makeHome()
        await home.refresh(app)
        let snapshot = try XCTUnwrap(home.activeMatches["t1"])
        let sessionValue = await home.open(snapshot, team: app.teams[0], kind: .scoring, app: app)
        let session = try XCTUnwrap(sessionValue)
        XCTAssertEqual(session.kind, .scoring)
        XCTAssertEqual(session.teamId, "t1")
        XCTAssertEqual(session.credential.role, .score)
        XCTAssertEqual(session.credential.deviceId, app.deviceId)
        XCTAssertTrue(session.recordOnly, "a scorer phone never streams")
        let filmValue = await home.open(snapshot, team: app.teams[0], kind: .filming, app: app)
        XCTAssertEqual(filmValue?.recordOnly, false)
    }

    func testCreateTeamTrimsTheNameAndMakesYouTheOwner() async {
        let home = makeHome()
        let id = await home.createTeam(name: "  Cascade 15 Blue ", app: app)
        XCTAssertNotNil(id)
        XCTAssertTrue(app.teams.contains { $0.name == "Cascade 15 Blue" && $0.role == .owner })
        let another = await home.createTeam(name: "Cascade 16 Red", app: app)
        XCTAssertNotNil(another, "anyone can create another team")
        XCTAssertNil(home.error)
    }
}

// MARK: Team screen

@MainActor final class TeamModelTests: XCTestCase {
    private var server: FakeScorebugServer!
    private var app: AppModel!

    override func setUp() async throws {
        server = FakeScorebugServer()
        let server = server!
        await server.addTeam("t1", name: "Cascade 14 Black", member: "p-jd", role: .owner)
        await server.signedIn("mom@example.com", token: "mom-token", team: "t1", role: .member)
        app = makeTestApp(server: server)
        await app.signInWithGoogle()
    }

    private func makeTeam() -> TeamModel {
        let server = server!
        return TeamModel(teamId: "t1", clientFactory: { MatchHTTPClient(endpoint: $0, transport: { try await server.respond($0) }) })
    }

    func testOwnerInvitesRenamesRevokesAndRemoves() async throws {
        let team = makeTeam()
        await team.load(app)
        XCTAssertTrue(team.isOwner)
        XCTAssertEqual(team.members.map(\.email), ["jd@example.com", "mom@example.com"])

        let bad = await team.invite(email: "not an email", app: app)
        XCTAssertNil(bad)
        XCTAssertEqual(team.error, "Enter an email address, like coach@example.com.")
        let byEmail = try await XCTUnwrapAsync(await team.invite(email: " dad@example.com ", app: app))
        XCTAssertEqual(byEmail.invite.email, "dad@example.com")
        let link = try await XCTUnwrapAsync(await team.invite(email: nil, app: app))
        XCTAssertNil(link.invite.email)
        XCTAssertEqual(ScorebugLink(string: link.link), .teamInvite(code: link.code.replacingOccurrences(of: "-", with: "")))
        XCTAssertEqual(team.issued, link)
        XCTAssertTrue(team.shareText(link).contains(link.link))
        XCTAssertEqual(team.invites.count, 2)

        await team.revoke(team.invites[0], app: app)
        XCTAssertEqual(team.invites.count, 1)

        let renamed = await team.rename("Cascade 14 Black Elite", app: app)
        XCTAssertTrue(renamed)
        XCTAssertEqual(team.detail?.team.name, "Cascade 14 Black Elite")
        XCTAssertEqual(app.teams.first?.name, "Cascade 14 Black Elite", "Home sees the new name")

        await team.remove(team.members[1], app: app)
        XCTAssertEqual(team.members.map(\.email), ["jd@example.com"])
    }

    func testTheOnlyOwnerCannotLeave() async {
        let team = makeTeam()
        await team.load(app)
        let left = await team.leave(app: app)
        XCTAssertFalse(left)
        XCTAssertEqual(team.error, "A team needs an owner, so its only owner can't leave or be removed.")
    }

    func testAMemberSeesNoInvitesAndCanLeave() async throws {
        await server.addTeam("t2", name: "Summit 14 Red", member: "p-coach", role: .owner)
        await server.addTeam("t2", name: "Summit 14 Red", member: "p-jd", role: .member)
        await app.refreshMe()
        let server = server!
        let team = TeamModel(teamId: "t2", clientFactory: { MatchHTTPClient(endpoint: $0, transport: { try await server.respond($0) }) })
        await team.load(app)
        XCTAssertFalse(team.isOwner)
        XCTAssertNil(team.detail?.invites)
        let left = await team.leave(app: app)
        XCTAssertTrue(left)
        XCTAssertFalse(app.teams.contains { $0.id == "t2" })
    }
}

@MainActor final class InviteModelTests: XCTestCase {
    func testInviteGivesCodeLinkAndShareTextForTeamMembersOnly() async throws {
        let server = FakeScorebugServer()
        await server.signedIn("jd@example.com", token: "session", team: "t1")
        await server.addMatch(makeSnapshot(), team: "t1")
        let model = InviteModel(clientFactory: { MatchHTTPClient(endpoint: $0, transport: { try await server.respond($0) }) })
        let session = MatchSession(kind: .filming, endpoint: "https://scorebug.live",
                                   credential: MatchCredential(gameId: "m1", deviceId: "d", role: .score, token: "t"),
                                   recordOnly: false, layout: CourtLayout(), startedAt: Date(), teamId: "t1")
        await model.create(session: session, access: nil)
        XCTAssertEqual(model.error, "Only a team member's phone can invite scorers.")
        await model.create(session: session, access: TeamAccess(endpoint: "https://scorebug.live", token: "session", teamId: "t1", deviceId: "d"))
        XCTAssertEqual(model.invite?.code, "K7P-4QX")
        XCTAssertTrue(model.shareText?.contains("https://scorebug.live/join/K7P4QX") == true)
        XCTAssertTrue(model.shareText?.contains("K7P-4QX") == true)
        let path = await server.requests.last?.path
        XCTAssertEqual(path, "/v1/teams/t1/matches/m1/invites")
    }
}

func XCTUnwrapAsync<T>(_ value: T?, file: StaticString = #filePath, line: UInt = #line) async throws -> T {
    try XCTUnwrap(value, file: file, line: line)
}
