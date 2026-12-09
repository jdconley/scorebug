import Foundation
import ScorebugCore
import XCTest

@MainActor final class YouTubeModelTests: XCTestCase {
    private var server: FakeScorebugServer!
    private var app: AppModel!
    private var browser: FakeSignInBrowser!

    override func setUp() async throws {
        server = FakeScorebugServer()
        let server = server!
        await server.addTeam("t1", name: "Cascade 14 Black", member: "p-jd", role: .owner)
        browser = FakeSignInBrowser(server: server)
        app = makeTestApp(server: server, browser: browser)
        await app.signInWithGoogle()
    }

    private func factory() -> AppModel.ClientFactory {
        let server = server!
        return { MatchHTTPClient(endpoint: $0, transport: { try await server.respond($0) }) }
    }

    private func makeTeam(_ id: String = "t1") -> TeamModel { TeamModel(teamId: id, clientFactory: factory()) }

    // MARK: Connecting a channel

    func testConnectingAChannelClaimsItAndMakesItTheTeamChannel() async throws {
        let team = makeTeam()
        await team.load(app)
        XCTAssertNil(team.channel)
        await team.connectChannel(app: app)
        XCTAssertNil(team.error)
        XCTAssertEqual(team.channel?.channelTitle, "Wildcats Volleyball")
        XCTAssertEqual(team.channel?.status, .ready)
        XCTAssertTrue(team.ownsChannel(app))
        XCTAssertEqual(team.connections.map(\.channelTitle), ["Wildcats Volleyball"])
        let opened = try XCTUnwrap(browser.opened.last)
        XCTAssertEqual(opened.host, "accounts.google.test", "the app opens the URL the Worker returned")
        let claims = await server.requests.filter { $0.path == "/v1/youtube/connections" && $0.method == "POST" }
        XCTAssertEqual((claims.first?.body?["ticket"] as? String)?.count, 43)
    }

    func testReconnectKeepsTheSameConnection() async {
        await server.addChannel("c1", title: "Wildcats Volleyball", by: "jd@example.com", team: "t1", status: .needsReconnect)
        let team = makeTeam()
        await team.load(app)
        XCTAssertEqual(team.channel?.status, .needsReconnect)
        await team.connectChannel(app: app)
        XCTAssertEqual(team.channel?.connectionId, "c1")
        XCTAssertEqual(team.channel?.status, .ready)
    }

    func testCancelledOrRefusedConnectExplainsItself() async {
        browser.email = nil
        let team = makeTeam()
        await team.load(app)
        await team.connectChannel(app: app)
        XCTAssertNil(team.error, "closing the sheet is not an error")
        browser.email = "jd@example.com"
        await server.setNextChannel(nil)
        await team.connectChannel(app: app)
        XCTAssertEqual(team.error, "That Google account has no YouTube channel. Create one on YouTube, or pick another account.")
        XCTAssertNil(team.channel)
    }

    func testScopeDeniedCallback() async throws {
        XCTAssertEqual(YouTubeCallback(url: URL(string: "scorebug://auth?purpose=youtube&status=scope_denied")!), .scopeDenied)
    }

    func testOwnerPicksClearsAndRechecksTheChannel() async {
        await server.addChannel("c1", title: "Wildcats Volleyball", by: "jd@example.com", status: .liveDisabled)
        await server.addChannel("c2", title: "JD Conley", by: "jd@example.com")
        let team = makeTeam()
        await team.load(app)
        XCTAssertEqual(team.connections.map(\.id), ["c1", "c2"])
        await team.choose(team.connections[0], app: app)
        XCTAssertEqual(team.channel?.status, .liveDisabled)
        await team.checkChannel(app: app)
        XCTAssertEqual(team.channel?.status, .ready, "after YouTube's wait, Check again clears it")
        await team.choose(nil, app: app)
        XCTAssertNil(team.channel)
    }

    func testOwnerDisconnectsChannelAndUnbindsTeams() async {
        await server.addTeam("t2", name: "Cascade 15 Black", member: "p-jd", role: .owner)
        await server.addChannel("c1", title: "Wildcats Volleyball", by: "jd@example.com", team: "t1")
        await server.addChannel("c1", title: "Wildcats Volleyball", by: "jd@example.com", team: "t2")
        let team1 = makeTeam("t1")
        let team2 = makeTeam("t2")
        await team1.load(app)
        await app.refreshYouTubeConnections()
        XCTAssertEqual(app.youtubeConnections.map(\.id), ["c1"])

        let ok = await team1.disconnectChannel("c1", app: app)
        XCTAssertTrue(ok)
        XCTAssertNil(team1.channel)
        XCTAssertTrue(team1.connections.isEmpty)
        XCTAssertTrue(app.youtubeConnections.isEmpty)

        await team2.load(app)
        XCTAssertNil(team2.channel, "other teams using the disconnected channel are unbound too")
        let deletes = await server.requests.filter { $0.path == "/v1/youtube/connections/c1" && $0.method == "DELETE" }
        XCTAssertEqual(deletes.count, 1)
    }

    func testSettingsRefreshesAndDisconnectsYouTubeConnection() async {
        await server.addChannel("c1", title: "Wildcats Volleyball", by: "jd@example.com", team: "t1")
        await server.addChannel("c2", title: "Club Stream", by: "jd@example.com")
        await app.refreshYouTubeConnections()
        XCTAssertEqual(app.youtubeConnections.map(\.id), ["c1", "c2"])

        let ok = await app.disconnectYouTubeConnection("c1")
        XCTAssertTrue(ok)
        XCTAssertEqual(app.youtubeConnections.map(\.id), ["c2"])

        // Disconnecting an already-gone connection succeeds cleanly instead of getting stuck.
        let alreadyGone = await app.disconnectYouTubeConnection("c1")
        XCTAssertTrue(alreadyGone)
        XCTAssertNil(app.error)
    }

    func testAMemberSeesTheChannelButCannotChangeIt() async {
        await server.addTeam("t2", name: "Summit 14 Red", member: "p-coach", role: .owner)
        await server.addTeam("t2", name: "Summit 14 Red", member: "p-jd", role: .member)
        await server.addChannel("c9", title: "Summit Club", by: "coach@example.com", team: "t2", status: .needsReconnect)
        let team = makeTeam("t2")
        await team.load(app)
        XCTAssertEqual(team.channel?.channelTitle, "Summit Club")
        XCTAssertFalse(team.ownsChannel(app))
        XCTAssertTrue(team.connections.isEmpty, "members never load connections")
        await team.choose(nil, app: app)
        XCTAssertEqual(team.error, "Only a team owner can do that.")
    }

    // MARK: Home

    func testHomeShowsEachTeamsChannel() async throws {
        await server.addChannel("c1", title: "Wildcats Volleyball", by: "jd@example.com", team: "t1")
        await server.addTeam("t2", name: "Summit 14 Red", member: "p-jd", role: .member)
        let home = HomeModel(clientFactory: factory())
        await home.refresh(app)
        XCTAssertEqual(home.channels["t1"]??.channelTitle, "Wildcats Volleyball")
        XCTAssertEqual(home.channels.keys.sorted(), ["t1", "t2"])
        XCTAssertNil(home.channels["t2"]!, "read, and no channel set")
    }
}
