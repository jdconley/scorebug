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

    override func tearDown() {
        XCUIDevice.shared.orientation = .portrait
        super.tearDown()
    }

    /// `camera`: the Simulator camera reads the clip staged in the app's container (see
    /// ios/AppStore/capture.sh), else it shows a drawn court.
    private func launch(reset: Bool, camera: Bool = false) -> XCUIApplication {
        let app = XCUIApplication()
        app.launchEnvironment["SCOREBUG_TEST_RESET"] = reset ? "1" : "0"
        app.launchEnvironment["SCOREBUG_TEST_API_URL"] = localWorker.absoluteString
        if camera { app.launchEnvironment["SCOREBUG_TEST_FILE_CAPTURE"] = "1" }
        app.launch()
        if reset { acceptAdultTerms(app) }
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

    /// Signs in from Welcome, makes a team there and lands on its page.
    private func createTeam(_ app: XCUIApplication, _ name: String) {
        XCTAssertTrue(app.buttons["welcome.signIn"].waitForExistence(timeout: 15))
        signIn(app)
        XCTAssertTrue(app.buttons["welcome.account"].waitForExistence(timeout: 20))
        Thread.sleep(forTimeInterval: 1) // the sign-in sheet is still closing
        app.buttons["welcome.createTeam"].tap()
        let field = app.textFields["createTeam.name"]
        XCTAssertTrue(field.waitForExistence(timeout: 5))
        field.tap(); field.typeText(name)
        // The keyboard moves the button as it slides in.
        _ = app.keyboards.firstMatch.waitForExistence(timeout: 2)
        Thread.sleep(forTimeInterval: 1)
        app.buttons["createTeam.submit"].tap()
        XCTAssertTrue(app.buttons["team.invite"].waitForExistence(timeout: 15))
    }

    /// The Schedule's team menu: switch team, join with a code, new team.
    private func teamMenu(_ app: XCUIApplication, _ item: String) {
        app.buttons["schedule.teamMenu"].tap()
        let button = app.buttons[item].firstMatch
        XCTAssertTrue(button.waitForExistence(timeout: 5), "no \(item) in the team menu")
        button.tap()
    }

    // MARK: Tours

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
        Thread.sleep(forTimeInterval: 1)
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
        let match = try createMatch(team: summitId, token: coach, home: ("Summit 14 Red", "SUMMIT", "#dc2626"),
                                    away: ("Cascade 14 Black", "CASCADE", "#2563eb"), start: true)

        app.navigationBars.buttons.element(boundBy: 0).tap()
        let cascadeId = try shownTeamId(app)

        // Join the coach's team with its code; Home shows its day.
        teamMenu(app, "home.join")
        let field = app.textFields["join.code"]
        XCTAssertTrue(field.waitForExistence(timeout: 5))
        field.typeText(summitCode)
        shot(app, "08-join-team-code")
        app.buttons["join.submit"].tap()
        let row = app.buttons["schedule.match.\(match.id)"]
        XCTAssertTrue(row.waitForExistence(timeout: 20))
        Thread.sleep(forTimeInterval: 1)
        shot(app, "09-schedule-joined-team")

        // A member's view of the coach's team.
        app.buttons["home.team.\(summitId)"].tap()
        XCTAssertTrue(app.buttons["team.leave"].waitForExistence(timeout: 10))
        Thread.sleep(forTimeInterval: 1)
        shot(app, "11-team-member-view")
        app.navigationBars.buttons.element(boundBy: 0).tap()

        // JD's own team now has members.
        teamMenu(app, "Cascade 14 Black")
        XCTAssertTrue(app.buttons["home.team.\(cascadeId)"].waitForExistence(timeout: 10))
        app.buttons["home.team.\(cascadeId)"].tap()
        XCTAssertTrue(app.staticTexts["Riley Coach"].waitForExistence(timeout: 10))
        shot(app, "10-team-owner-members")
        app.navigationBars.buttons.element(boundBy: 0).tap()

        // Score the coach's match from its row.
        teamMenu(app, "Summit 14 Red")
        XCTAssertTrue(row.waitForExistence(timeout: 10))
        row.tap()
        XCTAssertTrue(app.buttons["score.left"].waitForExistence(timeout: 20))
        Thread.sleep(forTimeInterval: 3)
        if app.buttons["scorer.takeOver"].exists { app.buttons["scorer.takeOver"].tap(); Thread.sleep(forTimeInterval: 2) }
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

        // JD's own team: start the day's stream, then a match now.
        teamMenu(app, "Cascade 14 Black")
        let startStream = app.buttons["schedule.startStream"]
        XCTAssertTrue(startStream.waitForExistence(timeout: 10))
        startStream.tap()
        let running = app.descendants(matching: .any).matching(NSPredicate(format: "label == 'Stream starting' OR label == 'Stream live'")).firstMatch
        XCTAssertTrue(running.waitForExistence(timeout: 30), "the stream starts")
        app.buttons["schedule.addMatch"].firstMatch.tap()
        let team2 = app.textFields["newMatch.team2.name"]
        XCTAssertTrue(team2.waitForExistence(timeout: 5))
        team2.tap(); team2.typeText("Summit 14 Red\n")
        shot(app, "15-new-match")
        app.swipeUp()
        shot(app, "16-new-match-actions")
        app.buttons["newMatch.start"].tap()
        XCTAssertTrue(app.buttons["score.left"].waitForExistence(timeout: 20), "Start now opens the scorer")
        shot(app, "16b-scorer-new-match")
        app.buttons["scorer.leave"].tap()
        app.buttons["Stop scoring"].firstMatch.tap()

        // The camera, with the first-time tutorial over it and nothing recording.
        XCTAssertTrue(app.buttons["schedule.camera"].waitForExistence(timeout: 10))
        app.buttons["schedule.camera"].tap()
        let tutorial = app.buttons["live.tutorial"]
        XCTAssertTrue(tutorial.waitForExistence(timeout: 15))
        shot(app, "17-tutorial")
        tutorial.tap()
        let shutter = app.buttons["live.shutter"]
        XCTAssertTrue(shutter.waitForExistence(timeout: 5))
        XCTAssertEqual(shutter.value as? String, "Ready")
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
        XCTAssertTrue(app.buttons["watchLink.done"].waitForExistence(timeout: 5))
        shot(app, "18-share-watch-link")
        // Close the link sheet, then stop recording and leave the camera.
        app.buttons["watchLink.done"].tap()
        shutter.tap()
        app.buttons["Stop recording"].firstMatch.tap()
        let leave = app.buttons["live.leave"]
        XCTAssertTrue(leave.waitForExistence(timeout: 30))
        leave.tap()
        app.buttons["Leave"].firstMatch.tap()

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

        // An owner ends the day's stream, from the stream's details.
        openStreamDetails(app)
        app.buttons["schedule.endStream"].tap()
        app.buttons["schedule.endStream.confirm"].firstMatch.tap()
        XCTAssertTrue(app.buttons["schedule.startStream"].waitForExistence(timeout: 30))
        app.buttons["home.settings"].tap()
        app.buttons["settings.signOut"].tap()
        app.sheets.buttons["Sign out"].firstMatch.tap()
        XCTAssertTrue(app.buttons["age.adult"].waitForExistence(timeout: 10))
    }

    /// The Schedule on its own, for design review: an empty day, the match editor, and a live
    /// day with a match on air, the next one, two more and one ended, with a healthy stream.
    /// Each run uses new accounts, so it can repeat against one Worker (light, dark, each phone).
    func testScheduleTour() throws {
        let stamp = Int(Date().timeIntervalSince1970 * 1000)
        try identity("jd+\(stamp)@example.com", name: "JD Conley")
        let app = launch(reset: true)
        createTeam(app, "Cascade 14 Black")
        if app.buttons["team.channel.connect"].waitForExistence(timeout: 5) {
            signIn(app, button: "team.channel.connect")
            XCTAssertTrue(app.staticTexts["team.channel.title"].waitForExistence(timeout: 20))
        }
        let code = inviteCode(app)
        let coach = try apiSignIn("riley+\(stamp)@example.com", name: "Riley Martinez", invite: code)
        XCTAssertTrue(app.staticTexts["team.watchLink.link"].waitForExistence(timeout: 10))
        Thread.sleep(forTimeInterval: 1)
        shot(app, "team")

        // The watch link: the big QR code, then a new link (a reserved word is taken).
        app.buttons["team.watchLink.qr"].tap()
        let sheetLink = app.staticTexts["watchLink.link"]
        XCTAssertTrue(sheetLink.waitForExistence(timeout: 5))
        Thread.sleep(forTimeInterval: 1)
        shot(app, "watch-link")
        app.buttons["watchLink.change"].tap()
        let slugField = app.textFields["watchLink.field"]
        XCTAssertTrue(slugField.waitForExistence(timeout: 5))
        app.buttons["watchLink.clear"].tap()
        slugField.tap()
        slugField.typeText("watch")
        app.buttons["watchLink.save"].tap()
        let message = app.staticTexts["watchLink.message"]
        XCTAssertTrue(message.waitForExistence(timeout: 5))
        XCTAssertEqual(message.label, "That link is taken")
        Thread.sleep(forTimeInterval: 1)
        shot(app, "watch-link-taken")
        let slug = "cascade-black-\(stamp % 100_000)"
        app.buttons["watchLink.clear"].tap()
        slugField.tap()
        slugField.typeText(slug)
        app.buttons["watchLink.save"].tap()
        let changed = app.staticTexts.matching(NSPredicate(format: "identifier == 'watchLink.link' AND label ENDSWITH %@", "/\(slug)")).firstMatch
        XCTAssertTrue(changed.waitForExistence(timeout: 10), "the new link shows")
        app.buttons["watchLink.done"].tap()
        XCTAssertTrue(app.staticTexts.matching(NSPredicate(format: "identifier == 'team.watchLink.link' AND label ENDSWITH %@", "/\(slug)"))
            .firstMatch.waitForExistence(timeout: 5), "Team shows the new link")
        app.navigationBars.buttons.element(boundBy: 0).tap()
        let teamId = try shownTeamId(app)

        // An empty day.
        XCTAssertTrue(app.buttons["schedule.startStream"].waitForExistence(timeout: 10))
        XCTAssertTrue(app.buttons["schedule.addMatch"].waitForExistence(timeout: 10))
        Thread.sleep(forTimeInterval: 1)
        shot(app, "schedule-empty")

        // The editor: a match with a time, a court and a tournament.
        let add = app.buttons["schedule.addMatch"]
        if !add.isHittable { app.swipeUp() }
        add.tap()
        let team2 = app.textFields["newMatch.team2.name"]
        XCTAssertTrue(team2.waitForExistence(timeout: 5))
        team2.tap(); team2.typeText("Rainier 14 Blue\n")
        app.buttons["newMatch.addTime"].tap()
        app.buttons["newMatch.details"].tap()
        let court = app.textFields["newMatch.court"]
        XCTAssertTrue(court.waitForExistence(timeout: 5))
        court.tap(); court.typeText("Court 4\n")
        let tournament = app.textFields["newMatch.tournament"]
        tournament.tap(); tournament.typeText("Pacific NW Qualifier\n")
        app.swipeDown()
        Thread.sleep(forTimeInterval: 1)
        shot(app, "editor")
        app.swipeUp()
        Thread.sleep(forTimeInterval: 1)
        shot(app, "editor-actions")
        app.buttons["newMatch.schedule"].tap()
        let added = app.buttons.matching(NSPredicate(format: "identifier BEGINSWITH 'schedule.match.'")).firstMatch
        XCTAssertTrue(added.waitForExistence(timeout: 10))
        let next = String(added.identifier.dropFirst("schedule.match.".count))

        // The rest of the day, from Riley's phone: one match over, one on air, two later.
        let cascade = ("Cascade 14 Black", "CASCADE", "#2563eb")
        var ended = try createMatch(team: teamId, token: coach, home: cascade, away: ("Summit 14 Red", "SUMMIT", "#dc2626"),
                                    start: true, court: "Court 4", tournament: "Pacific NW Qualifier")
        try playSet(&ended, home: 25, away: 19)
        try playSet(&ended, home: 25, away: 22)
        if ended.status != "ended" { try send(&ended, ["type": "end_match", "reason": "Final"]) }
        var onAir = try createMatch(team: teamId, token: coach, home: cascade, away: ("Evergreen 14 Green", "EVERGRN", "#16a34a"),
                                    start: true, court: "Court 4", tournament: "Pacific NW Qualifier")
        try playSet(&onAir, home: 25, away: 21)
        try points(&onAir, home: 18, away: 15)
        let later = Date().addingTimeInterval(3 * 3600)
        _ = try createMatch(team: teamId, token: coach, home: cascade, away: ("Olympic 14 Gold", "OLYMPIC", "#eab308"),
                            start: false, at: later, court: "Court 2", tournament: "Pacific NW Qualifier")
        _ = try createMatch(team: teamId, token: coach, home: cascade, away: ("Puget Sound 14", "PUGET", "#7c3aed"),
                            start: false, at: later.addingTimeInterval(5400), court: "Court 7", tournament: "Pacific NW Qualifier")

        // The stream, live with Riley's phone as the camera and the container sending video.
        let started = try call("POST", "/v1/teams/\(teamId)/stream/start", token: coach, body: [:])
        let streamId = try XCTUnwrap((started["stream"] as? [String: Any])?["id"] as? String)
        let claim = try call("POST", "/v1/teams/\(teamId)/camera", token: coach,
                             body: ["deviceId": "riley-phone-\(stamp)", "deviceName": "Riley's iPhone"])
        let epoch = try XCTUnwrap(claim["epoch"] as? Int)
        let attempt = UUID().uuidString.lowercased()
        func healthy() throws {
            _ = try request("POST", "/dev/teams/\(teamId)/worker-status",
                            body: ["streamId": streamId, "output": "live", "camera": "connected", "frames": 900])
            _ = try call("POST", "/v1/teams/\(teamId)/camera/heartbeat", token: coach, body: [
                "deviceId": "riley-phone-\(stamp)", "epoch": epoch,
                "stats": ["publishingAttemptId": attempt, "rung": "1080p", "thermal": "nominal", "rttMs": 42,
                          "sendRateMbps": 5.8, "senderBufferMs": 120, "sentPackets": 48_000, "retransmittedPackets": 12,
                          "droppedPackets": 0, "queueDropped": 0],
            ])
        }
        try healthy()
        try healthy()
        let live = app.descendants(matching: .any).matching(NSPredicate(format: "label CONTAINS 'Stream live'")).firstMatch
        XCTAssertTrue(live.waitForExistence(timeout: 15))
        Thread.sleep(forTimeInterval: 2.5)
        try healthy()
        Thread.sleep(forTimeInterval: 2.5)
        shot(app, "schedule-live")
        // On the smallest phone too, the match on air and the next one show without scrolling.
        let bar = app.buttons["schedule.score"].frame.minY
        for id in [onAir.id, next] {
            let row = app.buttons["schedule.match.\(id)"]
            XCTAssertTrue(row.exists)
            XCTAssertLessThanOrEqual(row.frame.maxY, bar, "\(id) is above the Score bar")
        }

        // The stream as parents see it, from the card's live picture.
        app.buttons["schedule.watch"].tap()
        let close = app.buttons["watch.close"]
        XCTAssertTrue(close.waitForExistence(timeout: 5))
        Thread.sleep(forTimeInterval: 6)
        shot(app, "player")
        close.tap()
        XCTAssertTrue(app.buttons["schedule.score"].waitForExistence(timeout: 5))
        app.swipeUp()
        try healthy()
        Thread.sleep(forTimeInterval: 2.5)
        shot(app, "schedule-live-lower")
        app.swipeDown()

        // The stream's details: the camera, the link, between matches, Extend and End stream.
        try healthy()
        openStreamDetails(app)
        XCTAssertTrue(app.switches["schedule.showCamera"].exists)
        Thread.sleep(forTimeInterval: 1)
        shot(app, "stream-details")
        app.buttons["streamDetails.done"].tap()

        // Riley's phone is the camera: Camera asks before taking over, and Cancel stays on Home
        // with the camera where it was.
        try healthy()
        app.buttons["schedule.camera"].tap()
        let takeOver = app.alerts.buttons["home.camera.takeOver"].firstMatch
        XCTAssertTrue(takeOver.waitForExistence(timeout: 5), "another phone is the camera: ask first")
        XCTAssertTrue(app.alerts["Riley's iPhone is the camera. Take over?"].exists)
        Thread.sleep(forTimeInterval: 1)
        shot(app, "camera-take-over")
        let cancel = app.alerts.buttons["home.camera.cancel"].firstMatch
        XCTAssertTrue(cancel.exists)
        cancel.tap()
        XCTAssertTrue(takeOver.waitForNonExistence(timeout: 5))
        XCTAssertTrue(app.buttons["schedule.camera"].isHittable, "Cancel stays on Home")
        XCTAssertFalse(app.buttons["live.shutter"].exists)
        let camera = (try request("GET", "/v1/teams/\(teamId)/schedule", token: coach)["stream"] as? [String: Any])?["camera"]
        XCTAssertEqual((camera as? [String: Any])?["deviceName"] as? String, "Riley's iPhone", "Cancel leaves the camera alone")

        // Two matches at any time: Reorder drags them (only them; timed matches keep time order).
        let first = try createMatch(team: teamId, token: coach, home: cascade, away: ("Tahoma 14", "TAHOMA", "#0891b2"),
                                    start: false, court: "Court 1")
        let second = try createMatch(team: teamId, token: coach, home: cascade, away: ("Baker 14", "BAKER", "#db2777"),
                                     start: false, court: "Court 1")
        let reorder = app.buttons["schedule.reorder"]
        XCTAssertTrue(reorder.waitForExistence(timeout: 10))
        reorder.tap()
        app.swipeUp()
        let handle = app.buttons.matching(NSPredicate(format: "label BEGINSWITH 'Reorder'")).element(boundBy: 1)
        XCTAssertTrue(handle.waitForExistence(timeout: 5), "the second match at any time has a drag handle")
        Thread.sleep(forTimeInterval: 1)
        shot(app, "reorder")
        handle.press(forDuration: 0.6, thenDragTo: app.buttons["schedule.match.\(first.id)"])
        let moved = NSPredicate { _, _ in
            let schedule = try? self.request("GET", "/v1/teams/\(teamId)/schedule", token: coach)
            let ids = (schedule?["matches"] as? [[String: Any]])?.compactMap { $0["id"] as? String } ?? []
            return (ids.firstIndex(of: second.id) ?? .max) < (ids.firstIndex(of: first.id) ?? .min)
        }
        wait(for: [expectation(for: moved, evaluatedWith: NSNull())], timeout: 10)
        app.swipeDown()
        XCTAssertTrue(reorder.waitForExistence(timeout: 5))
        reorder.tap()

        // JD owns the team: End stream asks first, then the stream is off (and frees its slot).
        openStreamDetails(app)
        app.buttons["schedule.endStream"].tap()
        let confirm = app.buttons["schedule.endStream.confirm"].firstMatch
        XCTAssertTrue(confirm.waitForExistence(timeout: 5))
        shot(app, "end-stream-confirm")
        confirm.tap()
        XCTAssertTrue(app.buttons["schedule.startStream"].waitForExistence(timeout: 30))
    }

    /// The scorer on its own, for design review: between matches with the next one and Start
    /// match, a match on air with the stream good, poor and without a camera, the match picker,
    /// starting a second match while the first is going, ending one from the menu, and a guest
    /// scoring with a match code. New accounts each run (light, dark, each phone).
    func testScorerTour() throws {
        let stamp = Int(Date().timeIntervalSince1970 * 1000)
        try identity("jd+\(stamp)@example.com", name: "JD Conley")
        let app = launch(reset: true)
        createTeam(app, "Cascade 14 Black")
        if app.buttons["team.channel.connect"].waitForExistence(timeout: 5) {
            signIn(app, button: "team.channel.connect")
            XCTAssertTrue(app.staticTexts["team.channel.title"].waitForExistence(timeout: 20))
        }
        let code = inviteCode(app)
        let coach = try apiSignIn("riley+\(stamp)@example.com", name: "Riley Martinez", invite: code)
        app.navigationBars.buttons.element(boundBy: 0).tap()
        let teamId = try shownTeamId(app)

        // The day: two matches later on, at the next half hour and after.
        let cascade = ("Cascade 14 Black", "CASCADE", "#2563eb")
        let halfHour = 1800.0
        let soon = Date(timeIntervalSince1970: ((Date().timeIntervalSince1970 + 2400) / halfHour).rounded(.up) * halfHour)
        let first = try createMatch(team: teamId, token: coach, home: cascade, away: ("Rainier 14 Blue", "RAINIER", "#0ea5e9"),
                                    start: false, at: soon, court: "Court 3", tournament: "Pacific NW Qualifier")
        let second = try createMatch(team: teamId, token: coach, home: cascade, away: ("Summit 14 Red", "SUMMIT", "#dc2626"),
                                     start: false, at: soon.addingTimeInterval(5400), court: "Court 5", tournament: "Pacific NW Qualifier")

        // The stream, live with Riley's phone as the camera.
        let started = try call("POST", "/v1/teams/\(teamId)/stream/start", token: coach, body: [:])
        let streamId = try XCTUnwrap((started["stream"] as? [String: Any])?["id"] as? String)
        let claim = try call("POST", "/v1/teams/\(teamId)/camera", token: coach,
                             body: ["deviceId": "riley-phone-\(stamp)", "deviceName": "Riley's iPhone"])
        var epoch = try XCTUnwrap(claim["epoch"] as? Int)
        let attempt = UUID().uuidString.lowercased()
        var dropped = 0
        func stats(rung: String = "1080p", backlog: Int = 120, camera: String = "connected") throws {
            _ = try request("POST", "/dev/teams/\(teamId)/worker-status",
                            body: ["streamId": streamId, "output": "live", "camera": camera, "frames": 900])
            if rung == "360p" { dropped += 40 }
            _ = try call("POST", "/v1/teams/\(teamId)/camera/heartbeat", token: coach, body: [
                "deviceId": "riley-phone-\(stamp)", "epoch": epoch,
                "stats": ["publishingAttemptId": attempt, "rung": rung, "thermal": "nominal", "rttMs": 42,
                          "sendRateMbps": 5.8, "senderBufferMs": backlog, "sentPackets": 48_000, "retransmittedPackets": 12,
                          "droppedPackets": dropped, "queueDropped": 0],
            ])
        }
        let chip = app.descendants(matching: .any)["scorer.stream"]
        func chipReads(_ text: String, feeding feed: () throws -> Void) throws {
            for _ in 0..<10 {
                try feed()
                if chip.exists, chip.value as? String == text { return }
                Thread.sleep(forTimeInterval: 1.5)
            }
            XCTFail("the stream chip reads \(chip.exists ? chip.value as? String ?? "" : "nothing"), not \(text)")
        }
        try stats()
        try stats()

        // Score from the Schedule: the scorer opens between matches, on the next one.
        let score = app.buttons["schedule.score"]
        XCTAssertTrue(score.waitForExistence(timeout: 10))
        score.tap()
        let start = app.buttons["scorer.startMatch"]
        XCTAssertTrue(start.waitForExistence(timeout: 20))
        // The camera's picture starts shut (an earlier run may have left it open).
        let openPreview = app.buttons["scorer.preview.open"], shutPreview = app.buttons["scorer.preview.close"]
        if shutPreview.exists { shutPreview.tap() }
        XCTAssertTrue(openPreview.waitForExistence(timeout: 5))
        try chipReads("Live · Good") { try stats() }
        shot(app, "next")

        // The picker: every match not over, the one shown checked.
        pick(app, "Cascade 14 Black vs Rainier") { self.shot(app, "picker") }

        // Start match: the halves, then a set and a half of points.
        start.tap()
        let left = app.buttons["score.left"], right = app.buttons["score.right"]
        XCTAssertTrue(left.waitForExistence(timeout: 20))
        for (index, side) in rally(left: 14, right: 11).enumerated() {
            (side ? left : right).tap()
            if index % 8 == 7 { try stats() }
        }
        try chipReads("Live · Good") { try stats() }
        shot(app, "live-good")

        // The camera's picture, from a stand-in camera phone, with the score halves still big.
        try cameraFrame(team: teamId)
        openPreview.tap()
        let picture = app.images["scorer.preview.image"]
        for _ in 0..<10 where !picture.exists {
            try cameraFrame(team: teamId)
            _ = picture.waitForExistence(timeout: 1.5)
        }
        XCTAssertTrue(picture.exists, "the camera's picture shows")
        XCTAssertGreaterThanOrEqual(left.frame.height, 220, "the score halves keep their room")
        shot(app, "preview-open")
        app.buttons["scorer.preview.watch"].tap()
        let close = app.buttons["watch.close"]
        XCTAssertTrue(close.waitForExistence(timeout: 5))
        Thread.sleep(forTimeInterval: 6)
        shot(app, "scorer-player")
        close.tap()
        XCTAssertTrue(shutPreview.waitForExistence(timeout: 5))
        try cameraFrame(team: teamId)
        Thread.sleep(forTimeInterval: 12)
        XCTAssertTrue(app.staticTexts["No picture from the camera"].waitForExistence(timeout: 10), "a stale picture goes")
        shot(app, "preview-no-camera")
        shutPreview.tap()
        XCTAssertTrue(openPreview.waitForExistence(timeout: 5))
        // Riley's phone takes the camera back from the stand-in.
        let reclaim = try call("POST", "/v1/teams/\(teamId)/camera", token: coach,
                               body: ["deviceId": "riley-phone-\(stamp)", "deviceName": "Riley's iPhone"])
        epoch = try XCTUnwrap(reclaim["epoch"] as? Int)

        // The camera struggles, then drops out.
        try chipReads("Live · Poor") { try stats(rung: "360p", backlog: 2200) }
        shot(app, "live-poor")
        try chipReads("No camera") { try stats(camera: "absent") }
        shot(app, "no-camera")

        // The menu: swap, end set, end match, the watch link.
        try stats()
        app.buttons["scorer.menu"].tap()
        XCTAssertTrue(app.buttons["scorer.endMatch"].waitForExistence(timeout: 5))
        shot(app, "menu")
        app.buttons["scorer.endSet"].tap()
        let endSet = app.buttons["scorer.endSet.confirm"].firstMatch
        XCTAssertTrue(endSet.waitForExistence(timeout: 5))
        shot(app, "end-set-confirm")
        endSet.tap()
        // No automatic side-switch prompt; Switch sides lives in the More menu.
        XCTAssertTrue(app.buttons["scorer.menu"].waitForExistence(timeout: 5))

        // Starting the second match while the first is going asks to end the first.
        pick(app, "Cascade 14 Black vs Summit")
        XCTAssertTrue(start.waitForExistence(timeout: 10))
        try stats()
        shot(app, "next-while-playing")
        start.tap()
        let endFirst = app.buttons["scorer.endOther"].firstMatch
        XCTAssertTrue(endFirst.waitForExistence(timeout: 5))
        shot(app, "end-first")
        endFirst.tap()
        XCTAssertTrue(left.waitForExistence(timeout: 20))
        let firstOver = NSPredicate { _, _ in
            let schedule = try? self.request("GET", "/v1/teams/\(teamId)/schedule", token: coach)
            let matches = schedule?["matches"] as? [[String: Any]] ?? []
            let status = { (id: String) in matches.first { $0["id"] as? String == id }?["status"] as? String }
            let onAir = (schedule?["stream"] as? [String: Any])?["onAirMatchId"] as? String
            return status(first.id) == "ended" && status(second.id) == "active" && onAir == second.id
        }
        wait(for: [expectation(for: firstOver, evaluatedWith: NSNull())], timeout: 15)
        for side in rally(left: 3, right: 5) { (side ? left : right).tap() }

        // End match from the menu: the final, then Done goes between matches.
        app.buttons["scorer.menu"].tap()
        XCTAssertTrue(app.buttons["scorer.endMatch"].waitForExistence(timeout: 5))
        app.buttons["scorer.endMatch"].tap()
        let endMatch = app.buttons["scorer.endMatch.confirm"].firstMatch
        XCTAssertTrue(endMatch.waitForExistence(timeout: 5))
        endMatch.tap()
        let done = app.buttons["matchOver.done"]
        XCTAssertTrue(done.waitForExistence(timeout: 15))
        try chipReads("Live · Good") { try stats() }
        shot(app, "final")
        done.tap()
        XCTAssertTrue(app.descendants(matching: .any)["scorer.empty"].waitForExistence(timeout: 10))
        try chipReads("Live · Good") { try stats() }
        shot(app, "day-done")
        app.buttons["scorer.leave"].tap()
        app.buttons["Stop scoring"].firstMatch.tap()

        // A guest: one match, joined with its code, no picker.
        var guest = try createMatch(team: teamId, token: coach, home: cascade, away: ("Olympic 14 Gold", "OLYMPIC", "#eab308"),
                                    start: true, court: "Court 2", tournament: "Pacific NW Qualifier")
        try points(&guest, home: 9, away: 12)
        let invite = try call("POST", "/v1/teams/\(teamId)/matches/\(guest.id)/invites", token: coach, body: [:])
        let matchCode = try XCTUnwrap(invite["code"] as? String)
        XCTAssertTrue(app.buttons["schedule.teamMenu"].waitForExistence(timeout: 10))
        teamMenu(app, "home.join")
        let field = app.textFields["join.code"]
        XCTAssertTrue(field.waitForExistence(timeout: 5))
        field.typeText(matchCode)
        app.buttons["join.submit"].tap()
        XCTAssertTrue(left.waitForExistence(timeout: 20))
        XCTAssertFalse(app.buttons["scorer.picker"].exists, "a guest scores one match")
        try chipReads("Live · Good") { try stats() }
        shot(app, "guest")
        app.buttons["scorer.leave"].tap()
        app.buttons["Stop scoring"].firstMatch.tap()
        XCTAssertTrue(app.buttons["schedule.teamMenu"].waitForExistence(timeout: 10))

        // JD owns the team: end the stream, which frees its slot for the next run.
        openStreamDetails(app)
        app.buttons["schedule.endStream"].tap()
        app.buttons["schedule.endStream.confirm"].firstMatch.tap()
        XCTAssertTrue(app.buttons["schedule.startStream"].waitForExistence(timeout: 30))
    }

    /// Opening the camera after starting the stream: from the stream details sheet (no camera yet,
    /// and taking over from another phone) as well as directly from the stream card's No camera row.
    func testOpenCameraAfterStreamStart() throws {
        let stamp = Int(Date().timeIntervalSince1970 * 1000)
        try identity("jd+\(stamp)@example.com", name: "JD Conley")
        let app = launch(reset: true)
        createTeam(app, "Cascade 14 Black")
        let code = inviteCode(app)
        let coach = try apiSignIn("riley+\(stamp)@example.com", name: "Riley Martinez", invite: code)
        app.navigationBars.buttons.element(boundBy: 0).tap()
        let teamId = try shownTeamId(app)

        // Start the stream on the Schedule: with no camera yet, the card offers Open camera.
        let startStream = app.buttons["schedule.startStream"]
        XCTAssertTrue(startStream.waitForExistence(timeout: 10))
        startStream.tap()
        let running = app.descendants(matching: .any).matching(NSPredicate(format: "label == 'Stream starting' OR label == 'Stream live'")).firstMatch
        XCTAssertTrue(running.waitForExistence(timeout: 30), "the stream starts")
        let cardCamera = app.buttons["schedule.cameraName"]
        XCTAssertTrue(cardCamera.waitForExistence(timeout: 10))
        XCTAssertEqual(cardCamera.label, "No camera. Open camera")
        shot(app, "stream-started-no-camera")

        // Open Stream details while no camera is connected: shows Open camera as the primary action.
        openStreamDetails(app)
        let sheetCamera = app.buttons["streamDetails.openCamera"]
        XCTAssertTrue(sheetCamera.waitForExistence(timeout: 5))
        XCTAssertEqual(sheetCamera.label, "Open camera")
        shot(app, "stream-details-no-camera")
        app.buttons["streamDetails.done"].tap()

        // Tapping the stream card's No camera / Open camera row opens the camera directly.
        XCTAssertTrue(cardCamera.waitForExistence(timeout: 5))
        cardCamera.tap()
        let tutorial = app.buttons["live.tutorial"]
        XCTAssertTrue(tutorial.waitForExistence(timeout: 15), "opens the camera from the stream card")
        tutorial.tap()
        let shutter = app.buttons["live.shutter"]
        XCTAssertTrue(shutter.waitForExistence(timeout: 5))
        app.buttons["live.leave"].tap()
        app.buttons["Leave"].firstMatch.tap()
        XCUIDevice.shared.orientation = .portrait
        XCTAssertTrue(app.buttons["schedule.streamState"].waitForExistence(timeout: 10))

        // Open the camera from Stream details without going back out to Home.
        openStreamDetails(app)
        XCTAssertTrue(sheetCamera.waitForExistence(timeout: 5))
        XCTAssertEqual(sheetCamera.label, "Open camera")
        sheetCamera.tap()
        XCTAssertTrue(shutter.waitForExistence(timeout: 15), "opens the camera from stream details")
        app.buttons["live.leave"].tap()
        app.buttons["Leave"].firstMatch.tap()
        XCUIDevice.shared.orientation = .portrait
        XCTAssertTrue(app.buttons["schedule.streamState"].waitForExistence(timeout: 10))

        // Another phone claims the camera: Stream details shows Take over camera and asks first.
        _ = try call("POST", "/v1/teams/\(teamId)/camera", token: coach,
                     body: ["deviceId": "riley-phone-\(stamp)", "deviceName": "Riley's iPhone"])
        let riley = app.descendants(matching: .any).matching(NSPredicate(format: "label CONTAINS %@", "Riley's iPhone")).firstMatch
        XCTAssertTrue(riley.waitForExistence(timeout: 15), "Schedule shows Riley's iPhone as the camera")
        openStreamDetails(app)
        XCTAssertTrue(sheetCamera.waitForExistence(timeout: 5))
        XCTAssertEqual(sheetCamera.label, "Take over camera")
        shot(app, "stream-details-other-camera")
        sheetCamera.tap()
        let takeOver = app.alerts.buttons["streamDetails.camera.takeOver"].firstMatch
        XCTAssertTrue(takeOver.waitForExistence(timeout: 5), "asks before taking over from another phone")
        XCTAssertTrue(app.alerts["Riley's iPhone is the camera. Take over?"].exists)
        app.alerts.buttons["streamDetails.camera.cancel"].firstMatch.tap()
        XCTAssertTrue(takeOver.waitForNonExistence(timeout: 5))
        XCTAssertTrue(app.buttons["streamDetails.done"].exists, "Cancel stays in stream details")
        sheetCamera.tap()
        XCTAssertTrue(takeOver.waitForExistence(timeout: 5))
        takeOver.tap()
        XCTAssertTrue(shutter.waitForExistence(timeout: 15), "Take over dismisses the sheet and opens the camera")
        app.buttons["live.leave"].tap()
        app.buttons["Leave"].firstMatch.tap()
        XCUIDevice.shared.orientation = .portrait

        // Clean up the stream.
        openStreamDetails(app)
        app.buttons["schedule.endStream"].tap()
        app.buttons["schedule.endStream.confirm"].firstMatch.tap()
        XCTAssertTrue(app.buttons["schedule.startStream"].waitForExistence(timeout: 30))
    }

    /// The camera phone, landscape, for design review: before filming, live between matches with
    /// the next one, a match on air with its score, the rollover toast after the match ends, and
    /// "Streaming moved to Bench iPhone" when another phone takes the camera. The stream goes
    /// live for real: the local Worker must hand out an SRT listener on this Mac as the publish
    /// URL (DEV_PUBLISH_URL, see ios/README.md). New accounts each run (light, dark, each phone).
    func testCameraTour() throws {
        let stamp = Int(Date().timeIntervalSince1970 * 1000)
        try identity("jd+\(stamp)@example.com", name: "JD Conley")
        let app = launch(reset: true, camera: true)
        createTeam(app, "Cascade 14 Black")
        if app.buttons["team.channel.connect"].waitForExistence(timeout: 5) {
            signIn(app, button: "team.channel.connect")
            XCTAssertTrue(app.staticTexts["team.channel.title"].waitForExistence(timeout: 20))
        }
        let code = inviteCode(app)
        let coach = try apiSignIn("riley+\(stamp)@example.com", name: "Riley Martinez", invite: code)
        app.navigationBars.buttons.element(boundBy: 0).tap()
        let teamId = try shownTeamId(app)

        // The day: two matches later on, at the next half hour and after.
        let cascade = ("Cascade 14 Black", "CASCADE", "#2563eb")
        let halfHour = 1800.0
        let soon = Date(timeIntervalSince1970: ((Date().timeIntervalSince1970 + 2400) / halfHour).rounded(.up) * halfHour)
        _ = try createMatch(team: teamId, token: coach, home: cascade, away: ("Rainier 14 Blue", "RAINIER", "#0ea5e9"),
                            start: false, at: soon, court: "Court 3", tournament: "Pacific NW Qualifier")
        _ = try createMatch(team: teamId, token: coach, home: cascade, away: ("Summit 14 Red", "SUMMIT", "#dc2626"),
                            start: false, at: soon.addingTimeInterval(5400), court: "Court 5", tournament: "Pacific NW Qualifier")

        // The stream, started from Riley's phone; the stand-in container sends video.
        _ = try call("POST", "/v1/teams/\(teamId)/stream/start", token: coach, body: [:])
        let container = try streamContainer(team: teamId, token: coach)
        try container()
        func until(_ element: XCUIElement, _ message: String) throws {
            XCTAssertTrue(try waitFeeding(element, container), message)
        }

        // Riley's phone has the camera: taking it asks first, then Take over opens the camera here.
        _ = try call("POST", "/v1/teams/\(teamId)/camera", token: coach,
                     body: ["deviceId": "riley-phone-\(stamp)", "deviceName": "Riley's iPhone"])
        let riley = app.descendants(matching: .any).matching(NSPredicate(format: "label CONTAINS %@", "Riley's iPhone")).firstMatch
        try until(riley, "the Schedule shows Riley's phone as the camera")

        // The camera, past the first-time tutorial, before filming.
        let camera = app.buttons["schedule.camera"]
        XCTAssertTrue(camera.waitForExistence(timeout: 10))
        camera.tap()
        let takeOver = app.alerts.buttons["home.camera.takeOver"].firstMatch
        XCTAssertTrue(takeOver.waitForExistence(timeout: 5), "another phone is the camera: ask first")
        XCUIDevice.shared.orientation = .landscapeLeft
        takeOver.tap()
        let tutorial = app.buttons["live.tutorial"]
        XCTAssertTrue(tutorial.waitForExistence(timeout: 15))
        tutorial.tap()
        let shutter = app.buttons["live.shutter"]
        XCTAssertTrue(shutter.waitForExistence(timeout: 5))
        let next = app.descendants(matching: .any)["live.next"]
        try until(next, "the next match shows")
        Thread.sleep(forTimeInterval: 1)
        shot(app, "camera-off")

        // Filming: the stream takes this camera. Live between matches, the next one with Start.
        shutter.tap()
        try until(app.staticTexts["live.livePill"], "the stream should be live")
        let good = app.descendants(matching: .any).matching(NSPredicate(format: "label BEGINSWITH 'Stream health Good'")).firstMatch
        try until(good, "the stream's health is good")
        try container()
        shot(app, "camera-next")

        // Start match here, then score by tapping the picture.
        app.buttons["live.startMatch"].tap()
        let left = app.buttons["live.tap.left"], right = app.buttons["live.tap.right"]
        try until(left, "taps score once the match starts")
        for (index, side) in rally(left: 14, right: 11).enumerated() {
            (side ? left : right).tap()
            if index % 8 == 7 { try container() }
        }
        try until(app.descendants(matching: .any).matching(NSPredicate(format: "identifier == 'live.score' AND label BEGINSWITH 'On air'")).firstMatch,
                  "the match is on air")
        Thread.sleep(forTimeInterval: 2)
        try container()
        shot(app, "camera-live")

        // End match from the menu: the file rolls over and goes to Photos, named for the match.
        try container()
        app.buttons["live.menu"].tap()
        XCTAssertTrue(app.buttons["live.endMatch"].waitForExistence(timeout: 5))
        shot(app, "camera-menu")
        app.buttons["live.watchLink"].tap()
        XCTAssertTrue(app.buttons["watchLink.done"].waitForExistence(timeout: 5))
        Thread.sleep(forTimeInterval: 1)
        shot(app, "camera-watch-link")
        app.buttons["watchLink.done"].tap()
        try container()
        app.buttons["live.menu"].tap()
        XCTAssertTrue(app.buttons["live.endMatch"].waitForExistence(timeout: 5))
        app.buttons["live.endMatch"].tap()
        let endMatch = app.buttons["live.endMatch.confirm"].firstMatch
        XCTAssertTrue(endMatch.waitForExistence(timeout: 5))
        endMatch.tap()
        let done = app.buttons["matchOver.done"]
        XCTAssertTrue(done.waitForExistence(timeout: 15))
        try container()
        done.tap()
        let saved = app.descendants(matching: .any).matching(
            NSPredicate(format: "identifier == 'live.toast' AND label CONTAINS 'Saved to Photos: Cascade 14 Black vs Rainier 14 Blue'")).firstMatch
        XCTAssertTrue(saved.waitForExistence(timeout: 20), "the rollover says where the video went")
        shot(app, "camera-rollover")
        XCTAssertTrue(app.staticTexts["live.livePill"].exists, "filming and the stream carry on")
        try until(next, "the next match follows")

        // Another phone takes the camera: this one says so and keeps recording, REC only.
        _ = try call("POST", "/v1/teams/\(teamId)/camera", token: coach,
                     body: ["deviceId": "bench-phone-\(stamp)", "deviceName": "Bench iPhone"])
        let moved = app.descendants(matching: .any)["live.moved"]
        try until(moved, "streaming moved to the bench phone")
        XCTAssertEqual(moved.label, "Streaming moved to Bench iPhone")
        let recording = app.staticTexts.matching(NSPredicate(format: "identifier == 'live.status' AND label == 'Recording'")).firstMatch
        XCTAssertTrue(recording.waitForExistence(timeout: 5), "still recording here")
        XCTAssertFalse(app.staticTexts["live.livePill"].exists)
        Thread.sleep(forTimeInterval: 1.5)
        shot(app, "camera-moved")

        // The shutter stops it: the video (no match on air since the last one) goes to Photos.
        shutter.tap()
        app.buttons["Stop recording"].firstMatch.tap()
        let warmup = app.descendants(matching: .any).matching(
            NSPredicate(format: "identifier == 'live.toast' AND label CONTAINS 'Saved to Photos: Cascade 14 Black warmup'")).firstMatch
        XCTAssertTrue(warmup.waitForExistence(timeout: 20), "saved when stopped")
        XCTAssertTrue(moved.exists, "still another phone's camera")
        app.buttons["live.takeOverCamera"].tap()
        try until(app.staticTexts["live.status"], "Take over brings the camera back")
        XCTAssertFalse(moved.exists)

        // Leave the camera, then end the stream (JD owns the team), which frees its slot.
        app.buttons["live.leave"].tap()
        app.buttons["Leave"].firstMatch.tap()
        XCUIDevice.shared.orientation = .portrait
        openStreamDetails(app)
        app.buttons["schedule.endStream"].tap()
        app.buttons["schedule.endStream.confirm"].firstMatch.tap()
        XCTAssertTrue(app.buttons["schedule.startStream"].waitForExistence(timeout: 30))
    }

    /// Picks a match in the scorer's picker. A poll can redraw the open menu under a tap, so it
    /// tries again until the menu has closed.
    private func pick(_ app: XCUIApplication, _ title: String, whileOpen: () -> Void = {}) {
        let item = app.buttons.matching(NSPredicate(format: "label BEGINSWITH %@ AND NOT (identifier BEGINSWITH 'scorer.')", title)).firstMatch
        for attempt in 0..<3 {
            if !item.exists { app.buttons["scorer.picker"].tap() }
            XCTAssertTrue(item.waitForExistence(timeout: 5), "\(title) is in the picker")
            if attempt == 0 { whileOpen() }
            item.tap()
            let closed = NSPredicate(format: "exists == false")
            if XCTWaiter.wait(for: [XCTNSPredicateExpectation(predicate: closed, object: item)], timeout: 3) == .completed { return }
        }
        XCTFail("the picker didn't pick \(title)")
    }

    /// Taps for a natural-looking score: true is the left half.
    private func rally(left: Int, right: Int) -> [Bool] {
        var l = 0, r = 0, taps: [Bool] = []
        while l < left || r < right {
            let leftNext = r >= right || (l < left && l * right <= r * left)
            taps.append(leftNext)
            if leftNext { l += 1 } else { r += 1 }
        }
        return taps
    }

    private func openStreamDetails(_ app: XCUIApplication) {
        let card = app.buttons["schedule.streamState"]
        XCTAssertTrue(card.waitForExistence(timeout: 10))
        card.tap()
        XCTAssertTrue(app.buttons["schedule.endStream"].waitForExistence(timeout: 5))
    }

    // MARK: Matches through the API

    private struct APIMatch {
        let id: String
        let token: String
        let deviceId: String
        var revision: Int
        var epoch: Int
        var status: String
        var pendingSetEnd: Bool
    }

    private func createMatch(team: String, token: String, home: (String, String, String), away: (String, String, String),
                             start: Bool, at: Date? = nil, court: String? = nil, tournament: String? = nil) throws -> APIMatch {
        let id = "tour-\(UUID().uuidString.lowercased().prefix(13))"
        let deviceId = "riley-phone"
        var body: [String: Any] = [
            "id": id, "deviceId": deviceId, "start": start,
            "teams": ["home": ["name": home.0, "shortName": home.1, "color": home.2],
                      "away": ["name": away.0, "shortName": away.1, "color": away.2]],
            "rules": ["bestOf": 3, "pointsToWin": 25, "decidingPointsToWin": 15, "winBy": 2, "pointCap": NSNull()],
        ]
        if let at { body["scheduledAt"] = ISO8601DateFormatter().string(from: at) }
        if let court { body["court"] = court }
        if let tournament { body["tournament"] = tournament }
        let created = try call("POST", "/v1/teams/\(team)/matches", token: token, body: body)
        let credential = try XCTUnwrap(created["credential"] as? [String: Any])
        let snapshot = try XCTUnwrap(created["snapshot"] as? [String: Any])
        var match = APIMatch(id: id, token: try XCTUnwrap(credential["token"] as? String), deviceId: deviceId,
                             revision: 0, epoch: 0, status: "", pendingSetEnd: false)
        apply(snapshot, to: &match)
        return match
    }

    private func apply(_ snapshot: [String: Any], to match: inout APIMatch) {
        match.revision = snapshot["revision"] as? Int ?? match.revision
        match.epoch = (snapshot["scorer"] as? [String: Any])?["epoch"] as? Int ?? match.epoch
        match.status = snapshot["status"] as? String ?? match.status
        match.pendingSetEnd = !(snapshot["pendingSetEnd"] is NSNull) && snapshot["pendingSetEnd"] != nil
    }

    private func send(_ match: inout APIMatch, _ operation: [String: Any]) throws {
        let outcome = try call("POST", "/v1/matches/\(match.id)/commands", token: match.token, body: [
            "commandId": UUID().uuidString.lowercased(), "gameId": match.id, "deviceId": match.deviceId,
            "expectedRevision": match.revision, "scorerEpoch": match.epoch,
            "issuedAt": ISO8601DateFormatter().string(from: Date()), "operation": operation,
        ])
        XCTAssertEqual(outcome["accepted"] as? Bool, true, "\(operation): \(outcome["error"] ?? "")")
        if let snapshot = outcome["snapshot"] as? [String: Any] { apply(snapshot, to: &match) }
    }

    /// Points in a natural order: the trailing side scores until it catches up.
    private func points(_ match: inout APIMatch, home: Int, away: Int) throws {
        var h = 0, a = 0
        while h < home || a < away {
            let homeNext = a >= away || (h < home && h * away <= a * home)
            try send(&match, ["type": "award_point", "side": homeNext ? "home" : "away"])
            if homeNext { h += 1 } else { a += 1 }
        }
    }

    /// A whole set the home team wins with its last point, confirmed.
    private func playSet(_ match: inout APIMatch, home: Int, away: Int) throws {
        try points(&match, home: home - 1, away: away)
        try send(&match, ["type": "award_point", "side": "home"])
        if match.pendingSetEnd { try send(&match, ["type": "end_set"]) }
    }
}
