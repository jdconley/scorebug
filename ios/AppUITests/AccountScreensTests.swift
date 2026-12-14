import XCTest

/// First run and account screens against a local Worker, with a screenshot of each: Welcome, the
/// sign-in sheet, Create a team, joining by team code (which asks a name), Settings and its AI
/// agent screen for a device account, linking Google from there, then both signed in. Simulator
/// QA, run by hand like ScreenTourTests:
///   SCOREBUG_TEST_TOUR=<dir>      where PNGs are written (also kept as test attachments)
///   SCOREBUG_TEST_API_URL=<url>   the local Worker (ios/AppUITests/LocalWorker)
final class AccountScreensTests: XCTestCase {
    private var directory: URL? {
        ProcessInfo.processInfo.environment["SCOREBUG_TEST_TOUR"].flatMap { $0.isEmpty ? nil : URL(fileURLWithPath: $0, isDirectory: true) }
    }

    override func setUpWithError() throws {
        continueAfterFailure = false
        try XCTSkipIf(directory == nil, "Set SCOREBUG_TEST_TOUR to run the account screens.")
    }

    private func shot(_ name: String) {
        Thread.sleep(forTimeInterval: 0.8)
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

    func testTeenAndChildAccess() throws {
        let parent = try apiSignIn("guardian-\(UUID().uuidString)@example.com", name: "Parent")
        let consent = try call("POST", "/v1/me/approvals/code", token: parent, body: ["guardianConsent": true])
        let code = try XCTUnwrap(consent["code"] as? String)
        let app = XCUIApplication()
        app.launchEnvironment["SCOREBUG_TEST_RESET"] = "1"
        app.launchEnvironment["SCOREBUG_TEST_API_URL"] = localWorker.absoluteString
        app.launch()
        XCTAssertTrue(app.buttons["age.child"].waitForExistence(timeout: 10))
        shot("age-selection")
        app.buttons["age.child"].tap()
        XCTAssertTrue(app.staticTexts["The app is for ages 13 and up."].waitForExistence(timeout: 5))
        XCTAssertFalse(app.buttons["welcome.join"].exists)
        app.terminate()
        app.launchEnvironment["SCOREBUG_TEST_RESET"] = "0"
        app.launch()
        XCTAssertTrue(app.staticTexts["The app is for ages 13 and up."].waitForExistence(timeout: 10))
        XCTAssertFalse(app.buttons["age.adult"].exists)
        app.terminate()
        app.launchEnvironment["SCOREBUG_TEST_RESET"] = "1"
        app.launch()
        XCTAssertTrue(app.buttons["age.teen"].waitForExistence(timeout: 10))
        app.buttons["age.teen"].tap()
        shot("age-permission")
        let field = app.textFields["age.code"]
        field.tap()
        field.typeText(code + "\n")
        app.buttons["age.accept"].tap()
        XCTAssertTrue(app.buttons["welcome.join"].waitForExistence(timeout: 10))
        XCTAssertFalse(app.buttons["welcome.createTeam"].exists)
        let team = try call("POST", "/v1/teams", token: parent, body: ["name": "Wildcats"])
        let id = try XCTUnwrap((team["team"] as? [String: Any])?["id"] as? String)
        _ = try call("POST", "/v1/teams/\(id)/matches", token: parent, body: [
            "id": UUID().uuidString, "deviceId": "guardian-phone", "start": false,
            "teams": ["home": ["name": "Wildcats", "color": "#2563eb"],
                      "away": ["name": "Mustangs", "color": "#f97316"]],
            "rules": ["bestOf": 3, "pointsToWin": 25, "decidingPointsToWin": 15, "winBy": 2, "pointCap": NSNull()]
        ])
        let invite = try call("POST", "/v1/teams/\(id)/invites", token: parent, body: [:])
        app.buttons["welcome.join"].tap()
        let input = app.textFields["join.code"]
        XCTAssertTrue(input.waitForExistence(timeout: 5))
        input.typeText(try XCTUnwrap(invite["code"] as? String))
        app.textFields["join.name"].typeText("Sam\n")
        XCTAssertTrue(app.buttons["schedule.score"].waitForExistence(timeout: 15))
        XCTAssertFalse(app.buttons["schedule.camera"].exists)
        XCTAssertFalse(app.buttons["schedule.startStream"].exists)
        XCTAssertFalse(app.buttons["schedule.addMatch"].exists)
        XCTAssertFalse(app.buttons["home.recordings"].exists)
        shot("age-teen")
        app.buttons["schedule.score"].tap()
        XCTAssertTrue(app.buttons["scorer.startMatch"].waitForExistence(timeout: 10))
        app.buttons["scorer.startMatch"].tap()
        XCTAssertTrue(app.buttons["score.left"].waitForExistence(timeout: 10))
        app.buttons["score.left"].tap()
        var scored = false
        for _ in 0..<10 {
            let schedule = try request("GET", "/v1/teams/\(id)/schedule", token: parent)
            let matches = try XCTUnwrap(schedule["matches"] as? [[String: Any]])
            let score = try XCTUnwrap(matches.first?["score"] as? [String: Int])
            if score["home"] == 1 { scored = true; break }
            Thread.sleep(forTimeInterval: 0.5)
        }
        XCTAssertTrue(scored, "the point reached the team's schedule")
        let list = try request("GET", "/v1/me/approvals/teens", token: parent)
        let teens = try XCTUnwrap(list["teens"] as? [[String: Any]])
        let teen = try XCTUnwrap(teens.first?["id"] as? String)
        _ = try request("DELETE", "/v1/me/approvals/teens/\(teen)", token: parent)
        XCTAssertTrue(app.textFields["age.code"].waitForExistence(timeout: 38))
        XCTAssertFalse(app.buttons["score.left"].exists)
        XCTAssertFalse(app.buttons["age.adult"].exists)
    }

    func testFirstRunAndAccount() throws {
        // A coach's team to join by code.
        let suffix = String(Int(Date().timeIntervalSince1970))
        let coach = try apiSignIn("coach-\(suffix)@example.com", name: "Riley Coach")
        let team = try call("POST", "/v1/teams", token: coach, body: ["name": "Summit 14 Red"])
        let teamId = try XCTUnwrap((team["team"] as? [String: Any])?["id"] as? String)
        let invite = try call("POST", "/v1/teams/\(teamId)/invites", token: coach, body: [:])
        let code = try XCTUnwrap(invite["code"] as? String)
        try identity("sam-\(suffix)@example.com", name: "Sam Lee")

        let app = XCUIApplication()
        app.launchEnvironment["SCOREBUG_TEST_RESET"] = "1"
        app.launchEnvironment["SCOREBUG_TEST_API_URL"] = localWorker.absoluteString
        app.launch()
        acceptAdultTerms(app)

        XCTAssertTrue(app.buttons["welcome.createTeam"].waitForExistence(timeout: 15))
        XCTAssertTrue(app.descendants(matching: .any)["welcome.privacy"].exists)
        shot("a01-welcome")

        app.buttons["welcome.signIn"].tap()
        XCTAssertTrue(app.buttons["signIn.google"].waitForExistence(timeout: 5))
        shot("a02-sign-in-sheet")
        app.buttons["Cancel"].tap()

        app.buttons["welcome.createTeam"].tap()
        XCTAssertTrue(app.textFields["createTeam.name"].waitForExistence(timeout: 5))
        shot("a03-create-team")
        app.buttons["Cancel"].tap()

        app.buttons["welcome.join"].tap()
        let field = app.textFields["join.code"]
        XCTAssertTrue(field.waitForExistence(timeout: 5))
        field.typeText(code)
        let name = app.textFields["join.name"]
        XCTAssertTrue(name.waitForExistence(timeout: 5), "a team code asks for the name teammates see")
        name.typeText("Sam Lee") // focus moves there once the code is whole
        shot("a04-join-team-code")
        app.buttons["join.submit"].tap()

        let settings = app.buttons["home.settings"]
        XCTAssertTrue(settings.waitForExistence(timeout: 20), "joined on the device account, no sign-in")
        Thread.sleep(forTimeInterval: 1)
        shot("a05-home")
        settings.tap()
        let google = app.buttons["signIn.google"]
        XCTAssertTrue(google.waitForExistence(timeout: 5))
        for page in ["support", "privacy", "terms"] { XCTAssertTrue(app.descendants(matching: .any)["settings.\(page)"].exists) }
        shot("a06-settings-device-only")

        // Settings › AI agent: a device account is asked to sign in first, and links from there.
        app.buttons["settings.agent"].tap()
        let url = app.staticTexts["https://scorebug.live/mcp"]
        XCTAssertTrue(url.waitForExistence(timeout: 5), "the agent screen shows the server URL")
        XCTAssertTrue(app.otherElements["agent.signInFirst"].waitForExistence(timeout: 5), "a device account sees Sign in first")
        shot("a07-agent-device-only")
        app.swipeUp()
        shot("a08-agent-device-only-end")
        app.swipeDown()

        app.buttons["signIn.google"].tap()
        let proceed = XCUIApplication(bundleIdentifier: "com.apple.springboard").buttons["Continue"]
        if proceed.waitForExistence(timeout: 20) { proceed.tap() }
        XCTAssertTrue(app.otherElements["agent.signInFirst"].waitForNonExistence(timeout: 20), "linked: Sign in first goes away")
        XCTAssertTrue(url.exists)
        let copy = app.buttons["agent.copyURL"]
        copy.tap()
        XCTAssertEqual(copy.label, "Copied")
        shot("a09-agent-signed-in")
        app.swipeUp()
        shot("a10-agent-signed-in-end")

        app.navigationBars.buttons.element(boundBy: 0).tap()
        XCTAssertTrue(app.buttons["settings.signOut"].waitForExistence(timeout: 20))
        app.buttons["settings.guardian"].tap()
        XCTAssertTrue(app.buttons["guardian.create"].waitForExistence(timeout: 5))
        app.buttons["guardian.create"].tap()
        app.alerts.buttons["Approve"].tap()
        XCTAssertTrue(app.buttons["Cancel code"].waitForExistence(timeout: 10))
        app.buttons["Cancel code"].tap()
        XCTAssertTrue(app.buttons["guardian.create"].waitForExistence(timeout: 10))
        app.navigationBars.buttons.element(boundBy: 0).tap()
        shot("a11-settings-signed-in")
        app.swipeUp()
        shot("a12-settings-signed-in-end")

        app.buttons["settings.signOut"].tap()
        app.sheets.buttons["Sign out"].firstMatch.tap()
        XCTAssertTrue(app.buttons["age.adult"].waitForExistence(timeout: 15), "sign-out returns to age selection")
    }

    func testPaywallTour() throws {
        let app = XCUIApplication()
        app.launchEnvironment["SCOREBUG_TEST_RESET"] = "1"
        app.launchEnvironment["SCOREBUG_TEST_API_URL"] = localWorker.absoluteString
        app.launch()
        acceptAdultTerms(app)

        XCTAssertTrue(app.buttons["welcome.createTeam"].waitForExistence(timeout: 15))
        app.buttons["welcome.createTeam"].tap()
        let teamName = app.textFields["createTeam.name"]
        XCTAssertTrue(teamName.waitForExistence(timeout: 5))
        teamName.tap()
        teamName.typeText("Wildcats 16N")
        app.buttons["createTeam.submit"].tap()

        let settings = app.buttons["home.settings"]
        if !settings.waitForExistence(timeout: 8) {
            app.navigationBars.buttons.element(boundBy: 0).tap()
        }
        XCTAssertTrue(settings.waitForExistence(timeout: 15))
        settings.tap()

        let planRow = app.buttons["settings.streamingPlan"]
        XCTAssertTrue(planRow.waitForExistence(timeout: 10))
        planRow.tap()

        XCTAssertTrue(app.buttons["paywall.tier.pro"].waitForExistence(timeout: 10))
        shot("paywall-yearly-hd")

        app.buttons["paywall.tier.pro"].tap()
        shot("paywall-yearly-pro")

        app.buttons["paywall.period.monthly"].tap()
        shot("paywall-monthly-pro")

        app.swipeUp()
        shot("paywall-bottom")
    }

    /// Captures the post-match recap card in landscape (CameraScreen: with next match, last match,
    /// and after stopping camera & stream) and portrait (ScorerScreen with stream live).
    func testPostMatchRecapTour() throws {
        let stamp = Int(Date().timeIntervalSince1970 * 1000)
        let app = XCUIApplication()
        app.launchEnvironment["SCOREBUG_TEST_RESET"] = "1"
        app.launchEnvironment["SCOREBUG_TEST_API_URL"] = localWorker.absoluteString
        app.launch()
        acceptAdultTerms(app)

        XCTAssertTrue(app.buttons["welcome.createTeam"].waitForExistence(timeout: 15))
        app.buttons["welcome.createTeam"].tap()
        let teamName = app.textFields["createTeam.name"]
        XCTAssertTrue(teamName.waitForExistence(timeout: 5))
        teamName.tap()
        teamName.typeText("Omni 18 National")
        app.buttons["createTeam.submit"].tap()

        // Create a team invite while on TeamView so a coach token can seed matches and report the stream live.
        let code = inviteCode(app)
        let coach = try apiSignIn("coach+\(stamp)@example.com", name: "Coach", invite: code)
        app.navigationBars.buttons.element(boundBy: 0).tap()
        let teamId = try shownTeamId(app)

        @discardableResult
        func addMatch(awayName: String, awayShort: String, color: String, at: Date?) throws -> String {
            let matchId = UUID().uuidString.lowercased()
            var body: [String: Any] = [
                "id": matchId,
                "deviceId": "coach-phone-\(stamp)",
                "start": false,
                "teams": [
                    "home": ["name": "Omni 18 National", "shortName": "OMNI", "color": "#2563eb"],
                    "away": ["name": awayName, "shortName": awayShort, "color": color],
                ],
                "rules": ["bestOf": 3, "pointsToWin": 25, "decidingPointsToWin": 15, "winBy": 2, "pointCap": NSNull()],
                "court": "Court 3",
            ]
            if let at { body["scheduledAt"] = ISO8601DateFormatter().string(from: at) }
            _ = try call("POST", "/v1/teams/\(teamId)/matches", token: coach, body: body)
            return matchId
        }

        func remoteScoreAndEnd(matchId: String, points: (Int, Int)) throws {
            let deviceId = "coach-phone-\(stamp)"
            let joined = try call("POST", "/v1/teams/\(teamId)/matches/\(matchId)/join", token: coach, body: ["deviceId": deviceId])
            let cred = try XCTUnwrap(joined["credential"] as? [String: Any])
            let matchToken = try XCTUnwrap(cred["token"] as? String)
            var snap = try XCTUnwrap(joined["snapshot"] as? [String: Any])
            func sendOp(_ op: [String: Any]) throws {
                let rev = (snap["revision"] as? Int) ?? 0
                let epoch = ((snap["scorer"] as? [String: Any])?["epoch"] as? Int) ?? 1
                var req = URLRequest(url: URL(string: "/v1/matches/\(matchId)/commands", relativeTo: localWorker)!)
                req.httpMethod = "POST"
                req.setValue("Bearer \(matchToken)", forHTTPHeaderField: "Authorization")
                req.setValue(coach, forHTTPHeaderField: "X-Scorebug-Session")
                req.setValue("application/json", forHTTPHeaderField: "Content-Type")
                req.httpBody = try JSONSerialization.data(withJSONObject: [
                    "commandId": UUID().uuidString.lowercased(),
                    "gameId": matchId,
                    "deviceId": deviceId,
                    "expectedRevision": rev,
                    "scorerEpoch": epoch,
                    "issuedAt": ISO8601DateFormatter().string(from: Date()),
                    "operation": op,
                ])
                let (data, response) = try send(req, follow: true)
                XCTAssertLessThan(response.statusCode, 400, "commands: \(String(decoding: data, as: UTF8.self))")
                let res = try XCTUnwrap(try JSONSerialization.jsonObject(with: data) as? [String: Any])
                snap = try XCTUnwrap(res["snapshot"] as? [String: Any])
            }
            if (snap["status"] as? String) == "upcoming" { try sendOp(["type": "start_match"]) }
            else { try sendOp(["type": "take_over"]) }
            for _ in 0..<points.0 { try sendOp(["type": "award_point", "side": "home"]) }
            for _ in 0..<points.1 { try sendOp(["type": "award_point", "side": "away"]) }
            try sendOp(["type": "end_match", "reason": "Finished"])
        }

        let halfHour = 1800.0
        let soon = Date(timeIntervalSince1970: ((Date().timeIntervalSince1970 + 1800) / halfHour).rounded(.up) * halfHour)
        let m1 = try addMatch(awayName: "Summit 18 Red", awayShort: "SUMMIT", color: "#dc2626", at: soon)
        let m2 = try addMatch(awayName: "Cascade 18 Black", awayShort: "CASCADE", color: "#0ea5e9", at: soon.addingTimeInterval(5400))

        // Start the team stream and report it live via the stand-in container.
        _ = try call("POST", "/v1/teams/\(teamId)/stream/start", token: coach, body: [:])
        let container1 = try streamContainer(team: teamId, token: coach)
        try container1()

        // Open Camera (landscape).
        XCTAssertTrue(app.buttons["schedule.camera"].waitForExistence(timeout: 15))
        app.buttons["schedule.camera"].tap()
        XCUIDevice.shared.orientation = .landscapeLeft
        let tutorial = app.buttons["live.tutorial"]
        if tutorial.waitForExistence(timeout: 10) { tutorial.tap() }

        let shutter = app.buttons["live.shutter"]
        XCTAssertTrue(shutter.waitForExistence(timeout: 10))
        shutter.tap()
        Thread.sleep(forTimeInterval: 1.0)
        try container1()

        // Start Match 1 on camera, then end it remotely (verifying remote end auto-pins the recap card).
        let startMatch = app.buttons["live.startMatch"]
        XCTAssertTrue(try waitFeeding(startMatch, container1, timeout: 15))
        startMatch.tap()
        XCTAssertTrue(try waitFeeding(app.buttons["live.tap.left"], container1, timeout: 15))
        try remoteScoreAndEnd(matchId: m1, points: (25, 18))

        let stopAll = app.buttons["matchOver.stopAll"]
        XCTAssertTrue(try waitFeeding(stopAll, container1, timeout: 15))
        Thread.sleep(forTimeInterval: 2.5)
        try container1()
        shot("recap-camera-with-next")

        // Between-matches gap: stop camera (discards short tail) while keeping the team stream up!
        let stopCamera = app.buttons["matchOver.stopCamera"]
        XCTAssertTrue(stopCamera.waitForExistence(timeout: 5))
        stopCamera.tap()
        Thread.sleep(forTimeInterval: 2.0)
        try container1()
        shot("recap-camera-gap")

        // Tap "Keep stream up" -> closes recap without starting Match 2.
        app.buttons["matchOver.done"].tap()
        XCTAssertTrue(try waitFeeding(startMatch, container1, timeout: 15))
        shutter.tap()
        Thread.sleep(forTimeInterval: 1.0)
        startMatch.tap()
        XCTAssertTrue(try waitFeeding(app.buttons["live.tap.left"], container1, timeout: 15))
        try remoteScoreAndEnd(matchId: m2, points: (25, 21))

        XCTAssertTrue(try waitFeeding(stopAll, container1, timeout: 15))
        Thread.sleep(forTimeInterval: 2.5)
        try container1()
        shot("recap-camera-last-match")

        // Tap "Stop camera & stream" -> one tap shuts down both cleanly!
        stopAll.tap()
        let leaveBtn = app.buttons["matchOver.leave"]
        XCTAssertTrue(leaveBtn.waitForExistence(timeout: 15))
        Thread.sleep(forTimeInterval: 1.5)
        shot("recap-camera-stopped")

        // Leave camera back to Schedule, start stream again, add Match 3, test Portrait Scorer recap.
        leaveBtn.tap()
        XCUIDevice.shared.orientation = .portrait
        XCTAssertTrue(app.buttons["schedule.score"].waitForExistence(timeout: 15))
        let m3 = try addMatch(awayName: "Rainier 18 Blue", awayShort: "RAINIER", color: "#16a34a", at: nil)
        _ = try call("POST", "/v1/teams/\(teamId)/stream/start", token: coach, body: [:])
        let container2 = try streamContainer(team: teamId, token: coach)
        try container2()

        app.buttons["schedule.score"].tap()
        let scorerStart = app.buttons["scorer.startMatch"]
        XCTAssertTrue(try waitFeeding(scorerStart, container2, timeout: 15))
        scorerStart.tap()
        XCTAssertTrue(try waitFeeding(app.buttons["score.left"], container2, timeout: 15))
        try remoteScoreAndEnd(matchId: m3, points: (25, 19))

        XCTAssertTrue(try waitFeeding(app.buttons["matchOver.stopAll"], container2, timeout: 15))
        shot("recap-scorer-portrait")
    }
}
