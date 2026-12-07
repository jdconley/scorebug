import XCTest

/// Walks the hosted app's screens against a local Worker and saves a screenshot of each.
/// Simulator QA, run by hand (see ios/README.md):
///   SCOREBUG_TEST_TOUR=<dir>      where PNGs are written (also kept as test attachments)
///   SCOREBUG_TEST_API_URL=<url>   the local Worker, like http://localhost:8787, started with a
///                                 stand-in Google that signs in as whoever POST /dev/identity names
final class ScreenTourTests: XCTestCase {
    private var environment: [String: String] { ProcessInfo.processInfo.environment }
    private var directory: URL? {
        environment["SCOREBUG_TEST_TOUR"].flatMap { $0.isEmpty ? nil : URL(fileURLWithPath: $0, isDirectory: true) }
    }

    override func setUpWithError() throws {
        continueAfterFailure = false
        try XCTSkipIf(directory == nil, "Set SCOREBUG_TEST_TOUR to run the screenshot tour.")
    }

    private func shot(_ app: XCUIApplication, _ name: String) {
        Thread.sleep(forTimeInterval: 0.8)
        // The whole screen: app.screenshot() crops landscape apps on the Simulator.
        let screenshot = XCUIScreen.main.screenshot()
        let attachment = XCTAttachment(screenshot: screenshot)
        attachment.name = name
        attachment.lifetime = .keepAlways
        add(attachment)
        if let directory {
            try? FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
            try? screenshot.pngRepresentation.write(to: directory.appendingPathComponent("\(name).png"))
        }
    }

    private func launch(reset: Bool) -> XCUIApplication {
        let app = XCUIApplication()
        app.launchEnvironment["SCOREBUG_TEST_RESET"] = reset ? "1" : "0"
        app.launchEnvironment["SCOREBUG_TEST_API_URL"] = localWorker.absoluteString
        app.launch()
        return app
    }

    /// Answers the Photos access prompts (add on the first save, read on the first play).
    private func allowPhotos() {
        let springboard = XCUIApplication(bundleIdentifier: "com.apple.springboard")
        for label in ["Allow", "Allow Full Access", "Allow Access to All Photos"] {
            // iOS 26's read prompt can carry two buttons with the same label.
            let button = springboard.buttons[label].firstMatch
            if button.waitForExistence(timeout: 3) { button.tap(); return }
        }
    }

    /// Taps a button that opens Google and the system's "wants to use … to sign in" prompt.
    /// Without one, signs in with Google from Welcome.
    private func signIn(_ app: XCUIApplication, button: String? = nil) {
        if let button {
            app.buttons[button].tap()
        } else {
            app.buttons["welcome.signIn"].tap()
            XCTAssertTrue(app.buttons["signIn.google"].waitForExistence(timeout: 5))
            app.buttons["signIn.google"].tap()
        }
        let springboard = XCUIApplication(bundleIdentifier: "com.apple.springboard")
        let proceed = springboard.buttons["Continue"]
        if proceed.waitForExistence(timeout: 10) { proceed.tap() }
    }

    func testHostedTour() throws {
        // JD: a new account, no team yet.
        try identity("jd@example.com", name: "JD Conley")
        let app = launch(reset: true)
        XCTAssertTrue(app.buttons["welcome.signIn"].waitForExistence(timeout: 15))
        shot(app, "01-welcome")
        app.buttons["welcome.signIn"].tap()
        XCTAssertTrue(app.buttons["signIn.google"].waitForExistence(timeout: 5))
        shot(app, "02-sign-in")
        signIn(app, button: "signIn.google")
        XCTAssertTrue(app.buttons["welcome.account"].waitForExistence(timeout: 20))
        shot(app, "03-welcome-signed-in")
        app.buttons["welcome.createTeam"].tap()
        let name = app.textFields["createTeam.name"]
        XCTAssertTrue(name.waitForExistence(timeout: 5))
        name.tap(); name.typeText("Cascade 14 Black")
        shot(app, "04-create-team")
        // The keyboard moves the button as it slides in.
        _ = app.keyboards.firstMatch.waitForExistence(timeout: 2)
        Thread.sleep(forTimeInterval: 1)
        app.buttons["createTeam.submit"].tap()
        XCTAssertTrue(app.buttons["team.invite"].waitForExistence(timeout: 15))
        shot(app, "05-team-new")

        // Connect the team's YouTube channel (the local Worker's stand-in YouTube).
        if app.buttons["team.channel.connect"].waitForExistence(timeout: 5) {
            signIn(app, button: "team.channel.connect")
            XCTAssertTrue(app.staticTexts["team.channel.title"].waitForExistence(timeout: 20))
            shot(app, "05b-team-channel")
        }

        // Invite with a link; a coach with an account accepts it.
        app.buttons["team.invite"].tap()
        XCTAssertTrue(app.buttons["invite.createLink"].waitForExistence(timeout: 5))
        shot(app, "06-invite-sheet")
        app.buttons["invite.createLink"].tap()
        let code = app.staticTexts["invite.teamCode"]
        XCTAssertTrue(code.waitForExistence(timeout: 10))
        shot(app, "07-invite-ready")
        let cascadeCode = code.label.replacingOccurrences(of: "Code ", with: "").replacingOccurrences(of: " ", with: "")
        app.buttons["Done"].tap()

        let coach = try apiSignIn("coach@example.com", name: "Riley Coach")
        _ = try call("POST", "/v1/team-invites/accept", token: coach, body: ["code": cascadeCode])
        _ = try apiSignIn("mom@example.com", name: "Dana Parent", invite: cascadeCode)
        // The coach's own team, with a match in progress, and an invite JD will type in.
        let summit = try call("POST", "/v1/teams", token: coach, body: ["name": "Summit 14 Red"])
        let summitId = try XCTUnwrap((summit["team"] as? [String: Any])?["id"] as? String)
        _ = try call("PATCH", "/v1/teams/\(summitId)", token: coach, body: ["color": "#DC2626"])
        let summitInvite = try call("POST", "/v1/teams/\(summitId)/invites", token: coach, body: [:])
        let summitCode = try XCTUnwrap(summitInvite["code"] as? String)
        _ = try call("POST", "/v1/teams/\(summitId)/matches", token: coach, body: [
            "id": "tour-\(Int(Date().timeIntervalSince1970))", "deviceId": "coach-phone",
            "teams": ["home": ["name": "Summit 14 Red", "shortName": "SUMMIT", "color": "#dc2626"],
                      "away": ["name": "Cascade 14 Black", "shortName": "CASCADE", "color": "#2563eb"]],
            "rules": ["bestOf": 3, "pointsToWin": 25, "decidingPointsToWin": 15, "winBy": 2, "pointCap": NSNull()],
            "recordOnly": true,
        ])

        app.navigationBars.buttons.element(boundBy: 0).tap()

        // Join the coach's team with its code.
        XCTAssertTrue(app.buttons["home.join"].waitForExistence(timeout: 10))
        app.buttons["home.join"].tap()
        let field = app.textFields["join.code"]
        XCTAssertTrue(field.waitForExistence(timeout: 5))
        field.typeText(summitCode)
        shot(app, "08-join-team-code")
        app.buttons["join.submit"].tap()
        XCTAssertTrue(app.buttons["home.match.score"].waitForExistence(timeout: 20))
        Thread.sleep(forTimeInterval: 1)
        shot(app, "09-home-two-teams")

        // JD's own team now has members.
        app.buttons.matching(NSPredicate(format: "identifier BEGINSWITH 'home.team.'")).firstMatch.tap()
        XCTAssertTrue(app.staticTexts["Riley Coach"].waitForExistence(timeout: 10))
        shot(app, "10-team-owner-members")
        app.navigationBars.buttons.element(boundBy: 0).tap()

        // A member's view of the coach's team.
        app.buttons.matching(NSPredicate(format: "identifier == %@", "home.team.\(summitId)")).firstMatch.tap()
        XCTAssertTrue(app.buttons["team.leave"].waitForExistence(timeout: 10))
        Thread.sleep(forTimeInterval: 1)
        shot(app, "11-team-member-view")
        app.navigationBars.buttons.element(boundBy: 0).tap()

        // Score the coach's match.
        XCTAssertTrue(app.buttons["home.match.score"].waitForExistence(timeout: 10))
        app.buttons["home.match.score"].tap()
        XCTAssertTrue(app.buttons["score.left"].waitForExistence(timeout: 20))
        Thread.sleep(forTimeInterval: 3)
        app.buttons["score.left"].tap()
        Thread.sleep(forTimeInterval: 2)
        shot(app, "12-scoring-team-match")
    }

    func testSettingsAndNewMatch() throws {
        try identity("jd@example.com", name: "JD Conley")
        let app = launch(reset: true)
        XCTAssertTrue(app.buttons["welcome.signIn"].waitForExistence(timeout: 15))
        signIn(app)
        XCTAssertTrue(app.buttons["home.settings"].waitForExistence(timeout: 20))
        Thread.sleep(forTimeInterval: 2)
        shot(app, "13b-home")
        app.buttons["home.settings"].tap()
        XCTAssertTrue(app.buttons["settings.signOut"].waitForExistence(timeout: 5))
        shot(app, "14-settings")
        app.buttons["settings.camera"].tap()
        XCTAssertTrue(app.buttons["settings.camera.fps"].waitForExistence(timeout: 5))
        shot(app, "14c-settings-camera")
        app.navigationBars.buttons.element(boundBy: 0).tap()
        app.buttons["settings.deleteAccount"].tap()
        let confirm = app.alerts.buttons["settings.deleteAccount.confirm"]
        XCTAssertTrue(confirm.waitForExistence(timeout: 5))
        shot(app, "14b-delete-account")
        app.alerts.buttons["Cancel"].tap()
        app.buttons["Done"].tap()
        let newMatch = app.buttons["home.newMatch"].firstMatch
        XCTAssertTrue(newMatch.waitForExistence(timeout: 10))
        newMatch.tap()
        let team2 = app.textFields["newMatch.team2.name"]
        XCTAssertTrue(team2.waitForExistence(timeout: 5))
        team2.tap(); team2.typeText("Summit 14 Red\n")
        shot(app, "15-new-match")
        app.swipeUp()
        shot(app, "16-new-match-go-live")
        let start = app.buttons["newMatch.start"]
        if start.exists, start.isEnabled {
            start.tap()
            // The camera, with the first-time tutorial over it and nothing recording.
            let tutorial = app.buttons["live.tutorial"]
            XCTAssertTrue(tutorial.waitForExistence(timeout: 15))
            shot(app, "17-tutorial")
            tutorial.tap()
            let shutter = app.buttons["live.shutter"]
            XCTAssertTrue(shutter.waitForExistence(timeout: 5))
            XCTAssertEqual(shutter.value as? String, "Ready")
            XCTAssertFalse(app.buttons["live.tap.left"].exists, "taps focus until filming starts")
            shot(app, "17b-camera")
            app.buttons["camera.lens..5"].tap()
            app.buttons["live.format"].tap()
            XCTAssertTrue(app.buttons["60"].waitForExistence(timeout: 5))
            app.buttons["60"].tap()
            shot(app, "17c-camera-options")
            app.buttons["30"].tap() // the Simulator's camera has one frame rate
            app.buttons["camera.panel.close"].firstMatch.coordinate(withNormalizedOffset: CGVector(dx: 0.3, dy: 0.5)).tap()
            shutter.tap()
            XCTAssertTrue(app.buttons["live.tap.left"].waitForExistence(timeout: 10))
            app.buttons["live.tap.left"].tap()
            Thread.sleep(forTimeInterval: 8)
            shot(app, "17d-live")
            app.buttons["live.menu"].tap()
            let watchLink = app.buttons["Share watch link"]
            XCTAssertTrue(watchLink.waitForExistence(timeout: 20))
            shot(app, "17e-menu")
            watchLink.tap()
            Thread.sleep(forTimeInterval: 2)
            shot(app, "18-share-watch-link")
            // Close the share sheet, then end the match.
            XCUIApplication().swipeDown(velocity: .fast)
            Thread.sleep(forTimeInterval: 1)
            if app.buttons["Close"].exists { app.buttons["Close"].tap() }
            shutter.tap()
            app.buttons["End match"].firstMatch.tap()
            XCTAssertTrue(app.buttons["matchOver.done"].waitForExistence(timeout: 30))
            let enabled = XCTNSPredicateExpectation(predicate: NSPredicate(format: "isEnabled == true"), object: app.buttons["matchOver.done"])
            wait(for: [enabled], timeout: 60)
            app.buttons["matchOver.done"].tap()

            // The video just filmed is in Photos and plays from there, in any orientation.
            let recordings = app.buttons["home.recordings"]
            XCTAssertTrue(recordings.waitForExistence(timeout: 10))
            recordings.tap()
            allowPhotos()
            XCTAssertTrue(app.staticTexts["In Photos"].firstMatch.waitForExistence(timeout: 20))
            let play = app.buttons["recordings.play"].firstMatch
            XCTAssertTrue(play.waitForExistence(timeout: 3))
            shot(app, "19-recordings")
            play.tap()
            allowPhotos()
            let close = app.buttons["recordings.closePlayer"]
            XCTAssertTrue(close.waitForExistence(timeout: 5))
            XCUIDevice.shared.orientation = .landscapeLeft
            Thread.sleep(forTimeInterval: 2)
            XCTAssertGreaterThan(app.frame.width, app.frame.height, "The player turns with the phone")
            shot(app, "20-player-landscape")
            XCUIDevice.shared.orientation = .portrait
            Thread.sleep(forTimeInterval: 1)
            close.tap()
            XCTAssertTrue(play.waitForExistence(timeout: 5))
            // Share hands over the file Photos keeps.
            app.buttons["recordings.share"].firstMatch.tap()
            XCTAssertTrue(app.otherElements["ActivityListView"].waitForExistence(timeout: 10))
            shot(app, "20b-share")
            if app.buttons["Close"].exists { app.buttons["Close"].tap() } else { app.swipeDown(velocity: .fast) }
            XCTAssertTrue(play.waitForExistence(timeout: 5))
            app.navigationBars.buttons.element(boundBy: 0).tap()
        } else {
            app.buttons["Cancel"].tap()
        }
        XCTAssertTrue(app.buttons["home.settings"].waitForExistence(timeout: 15))
        app.buttons["home.settings"].tap()
        app.buttons["settings.signOut"].tap()
        app.sheets.buttons["Sign out"].firstMatch.tap()
        XCTAssertTrue(app.buttons["welcome.signIn"].waitForExistence(timeout: 10))
    }
}
