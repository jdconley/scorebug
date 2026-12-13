import XCTest

/// End-to-end offline scoring proof against the local Worker using `-ScorebugOfflineSwitch`:
/// 1. Score offline → score shows immediately with "Offline · N to sync".
/// 2. Relaunch while still offline → cached day and queued points survive with no network.
/// 3. Reconnect → queued ops flush and the server snapshot matches.
/// 4. Second device takes over while offline → sticky discard notice lists dropped ops and clears on OK.
/// 5. Camera screen shows offline queue badge while filming/scoring offline.
///
/// Set `SCOREBUG_TEST_TOUR=<dir>` and `SCOREBUG_TEST_API_URL=<url>` to run and save screenshots.
final class OfflineScoringTests: XCTestCase {
    private var environment: [String: String] { ProcessInfo.processInfo.environment }
    private var directory: URL? {
        environment["SCOREBUG_TEST_TOUR"].flatMap { $0.isEmpty ? nil : URL(fileURLWithPath: $0, isDirectory: true) }
    }

    override func setUpWithError() throws {
        continueAfterFailure = false
        try XCTSkipIf(directory == nil, "Set SCOREBUG_TEST_TOUR to run offline scoring proof.")
    }

    override func tearDown() {
        XCUIDevice.shared.orientation = .portrait
        super.tearDown()
    }

    private func shot(_ app: XCUIApplication, _ name: String) {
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

    private func launch(reset: Bool) -> XCUIApplication {
        let app = XCUIApplication()
        app.launchArguments = ["-ScorebugOfflineSwitch"]
        app.launchEnvironment["SCOREBUG_TEST_RESET"] = reset ? "1" : "0"
        app.launchEnvironment["SCOREBUG_TEST_API_URL"] = localWorker.absoluteString
        app.launch()
        if reset { acceptAdultTerms(app) }
        return app
    }

    private func toggleOffline(_ app: XCUIApplication, menuId: String = "scorer.menu") {
        let menu = app.buttons[menuId]
        XCTAssertTrue(menu.waitForExistence(timeout: 10), "no \(menuId)")
        menu.tap()
        let toggle = app.buttons["debug.offlineSwitch"].firstMatch
        XCTAssertTrue(toggle.waitForExistence(timeout: 5), "no debug.offlineSwitch in \(menuId)")
        toggle.tap()
        _ = toggle.waitForNonExistence(timeout: 3)
        Thread.sleep(forTimeInterval: 0.4)
    }

    private func waitValue(_ element: XCUIElement, equals expected: String, timeout: TimeInterval = 15, message: String) {
        let predicate = NSPredicate(format: "exists == true AND value == %@", expected)
        let expectation = XCTNSPredicateExpectation(predicate: predicate, object: element)
        XCTAssertEqual(XCTWaiter.wait(for: [expectation], timeout: timeout), .completed,
                       "\(message) (got: \(element.exists ? (element.value as? String ?? "<nil>") : "<missing>"))")
    }

    private func signInAndCreateTeam(_ app: XCUIApplication, name: String) {
        XCTAssertTrue(app.buttons["welcome.signIn"].waitForExistence(timeout: 15))
        app.buttons["welcome.signIn"].tap()
        XCTAssertTrue(app.buttons["signIn.google"].waitForExistence(timeout: 5))
        app.buttons["signIn.google"].tap()
        let springboard = XCUIApplication(bundleIdentifier: "com.apple.springboard")
        let proceed = springboard.buttons["Continue"]
        if proceed.waitForExistence(timeout: 10) { proceed.tap() }
        XCTAssertTrue(app.buttons["welcome.account"].waitForExistence(timeout: 20))
        Thread.sleep(forTimeInterval: 1)
        app.buttons["welcome.createTeam"].tap()
        let field = app.textFields["createTeam.name"]
        XCTAssertTrue(field.waitForExistence(timeout: 5))
        field.tap(); field.typeText(name)
        _ = app.keyboards.firstMatch.waitForExistence(timeout: 2)
        Thread.sleep(forTimeInterval: 1)
        app.buttons["createTeam.submit"].tap()
        XCTAssertTrue(app.buttons["team.invite"].waitForExistence(timeout: 15))
    }

    func testOfflineScoringRelaunchAndDiscardNotice() throws {
        let stamp = Int(Date().timeIntervalSince1970 * 1000)
        try identity("offline+\(stamp)@example.com", name: "JD Conley")
        var app = launch(reset: true)
        signInAndCreateTeam(app, name: "Cascade 14 Black")
        if app.buttons["team.channel.connect"].waitForExistence(timeout: 5) {
            app.buttons["team.channel.connect"].tap()
            let springboard = XCUIApplication(bundleIdentifier: "com.apple.springboard")
            let proceed = springboard.buttons["Continue"]
            if proceed.waitForExistence(timeout: 10) { proceed.tap() }
            XCTAssertTrue(app.staticTexts["team.channel.title"].waitForExistence(timeout: 20))
        }
        let inviteCode = inviteCode(app)
        let coach = try apiSignIn("riley+\(stamp)@example.com", name: "Riley Martinez", invite: inviteCode)
        app.navigationBars.buttons.element(boundBy: 0).tap()
        let teamId = try shownTeamId(app)

        // Create an upcoming match and start the stream with Riley's phone as camera.
        let matchId = "off-\(UUID().uuidString.lowercased().prefix(12))"
        _ = try call("POST", "/v1/teams/\(teamId)/matches", token: coach, body: [
            "id": matchId, "deviceId": "riley-phone", "start": false,
            "teams": [
                "home": ["name": "Cascade 14 Black", "shortName": "CASCADE", "color": "#2563eb"],
                "away": ["name": "Rainier 14 Blue", "shortName": "RAINIER", "color": "#0ea5e9"],
            ],
            "rules": ["bestOf": 3, "pointsToWin": 25, "decidingPointsToWin": 15, "winBy": 2, "pointCap": NSNull()],
            "court": "Court 3",
        ])
        let started = try call("POST", "/v1/teams/\(teamId)/stream/start", token: coach, body: [:])
        let streamId = try XCTUnwrap((started["stream"] as? [String: Any])?["id"] as? String)
        let claim = try call("POST", "/v1/teams/\(teamId)/camera", token: coach,
                             body: ["deviceId": "riley-phone-\(stamp)", "deviceName": "Riley's iPhone"])
        var epoch = try XCTUnwrap(claim["epoch"] as? Int)
        let attempt = UUID().uuidString.lowercased()
        func feedStats() throws {
            _ = try request("POST", "/dev/teams/\(teamId)/worker-status",
                            body: ["streamId": streamId, "output": "live", "camera": "connected", "frames": 900])
            _ = try call("POST", "/v1/teams/\(teamId)/camera/heartbeat", token: coach, body: [
                "deviceId": "riley-phone-\(stamp)", "epoch": epoch,
                "stats": ["publishingAttemptId": attempt, "rung": "1080p", "thermal": "nominal", "rttMs": 42,
                          "sendRateMbps": 5.8, "senderBufferMs": 120, "sentPackets": 48_000, "retransmittedPackets": 12,
                          "droppedPackets": 0, "queueDropped": 0],
            ])
        }
        try feedStats()
        try feedStats()

        // Open scorer and start the match.
        let scoreButton = app.buttons["schedule.score"]
        XCTAssertTrue(scoreButton.waitForExistence(timeout: 15))
        scoreButton.tap()
        let startMatch = app.buttons["scorer.startMatch"]
        XCTAssertTrue(startMatch.waitForExistence(timeout: 15))
        let openPreview = app.buttons["scorer.preview.open"]
        let shutPreview = app.buttons["scorer.preview.close"]
        if shutPreview.exists { shutPreview.tap() }
        startMatch.tap()

        let left = app.buttons["score.left"], right = app.buttons["score.right"]
        let connection = app.descendants(matching: .any)["scorer.connection"]
        XCTAssertTrue(left.waitForExistence(timeout: 15))

        // Score 4–2 online and capture online state + preview-open height check.
        for side in [true, true, false, true, false, true] { (side ? left : right).tap() }
        try feedStats()
        waitValue(left, equals: "4", message: "left shows 4 online")
        waitValue(right, equals: "2", message: "right shows 2 online")
        waitValue(connection, equals: "Online", message: "synced online")
        shot(app, "01-online")

        // Verify camera preview open still leaves score halves >= 220 pt on iPhone SE.
        try cameraFrame(team: teamId)
        openPreview.tap()
        let picture = app.images["scorer.preview.image"]
        for _ in 0..<10 where !picture.exists {
            try cameraFrame(team: teamId)
            _ = picture.waitForExistence(timeout: 1.5)
        }
        XCTAssertTrue(picture.exists, "camera preview shows")
        XCTAssertGreaterThanOrEqual(left.frame.height, 220, "score halves keep >= 220 pt with preview open")
        shot(app, "02-online-preview-open")
        shutPreview.tap()
        XCTAssertTrue(openPreview.waitForExistence(timeout: 5))
        // Reclaim Riley's camera from the test-frame uploader so stream stays Live · Good.
        let reclaim = try call("POST", "/v1/teams/\(teamId)/camera", token: coach,
                               body: ["deviceId": "riley-phone-\(stamp)", "deviceName": "Riley's iPhone"])
        epoch = try XCTUnwrap(reclaim["epoch"] as? Int)
        try feedStats()

        // 1. Go offline and tap 3 points: immediate UI update + "Offline · 3 to sync".
        toggleOffline(app)
        left.tap()
        left.tap()
        right.tap()
        waitValue(left, equals: "6", message: "left updates offline")
        waitValue(right, equals: "3", message: "right updates offline")
        waitValue(connection, equals: "Offline · 3 to sync", message: "offline badge shows 3 queued")
        shot(app, "03-offline-queued")

        // 2. Relaunch while still offline: cached day & queued score restored immediately.
        app.terminate()
        app = launch(reset: false)
        let relaunchedLeft = app.buttons["score.left"], relaunchedRight = app.buttons["score.right"]
        let relaunchedConn = app.descendants(matching: .any)["scorer.connection"]
        XCTAssertTrue(relaunchedLeft.waitForExistence(timeout: 15), "scorer restores immediately offline")
        waitValue(relaunchedLeft, equals: "6", message: "queued left points survive offline relaunch")
        waitValue(relaunchedRight, equals: "3", message: "queued right points survive offline relaunch")
        waitValue(relaunchedConn, equals: "Offline · 3 to sync", message: "queue count survives offline relaunch")
        shot(app, "04-relaunch-offline")

        // 3. Reconnect: queued points sync and server snapshot matches 6–3.
        toggleOffline(app)
        waitValue(relaunchedConn, equals: "Online", timeout: 20, message: "reconnect syncs queue")
        let synced = NSPredicate { _, _ in
            guard let schedule = try? self.request("GET", "/v1/teams/\(teamId)/schedule", token: coach),
                  let matches = schedule["matches"] as? [[String: Any]],
                  let m = matches.first(where: { $0["id"] as? String == matchId }),
                  let score = m["score"] as? [String: Any] else { return false }
            return (score["home"] as? Int) == 6 && (score["away"] as? Int) == 3
        }
        wait(for: [expectation(for: synced, evaluatedWith: NSNull())], timeout: 15)

        // 4. Go offline, make 3 changes (left, left, undo), while a second scorer takes over on the server.
        toggleOffline(app)
        relaunchedLeft.tap()
        relaunchedLeft.tap()
        app.buttons["score.undo"].tap()
        waitValue(relaunchedLeft, equals: "7", message: "offline points + undo show locally")
        waitValue(relaunchedConn, equals: "Offline · 3 to sync", message: "3 ops queued before takeover")

        // Second device joins and takes over + scores 1 point for away (server becomes 6–4).
        let joined = try call("POST", "/v1/teams/\(teamId)/matches/\(matchId)/join", token: coach,
                              body: ["deviceId": "second-scorer-phone"])
        let secondToken = try XCTUnwrap((joined["credential"] as? [String: Any])?["token"] as? String)
        let beforeTakeover = try XCTUnwrap(joined["snapshot"] as? [String: Any])
        var rev = try XCTUnwrap(beforeTakeover["revision"] as? Int)
        var scorerEpoch = try XCTUnwrap((beforeTakeover["scorer"] as? [String: Any])?["epoch"] as? Int)
        for op: [String: Any] in [["type": "take_over"], ["type": "award_point", "side": "away"]] {
            let outcome = try call("POST", "/v1/matches/\(matchId)/commands", token: secondToken, body: [
                "commandId": UUID().uuidString.lowercased(),
                "gameId": matchId,
                "deviceId": "second-scorer-phone",
                "expectedRevision": rev,
                "scorerEpoch": scorerEpoch,
                "issuedAt": ISO8601DateFormatter().string(from: Date()),
                "operation": op,
            ])
            XCTAssertEqual(outcome["accepted"] as? Bool, true, "second scorer \(op) accepted")
            let snap = try XCTUnwrap(outcome["snapshot"] as? [String: Any])
            rev = try XCTUnwrap(snap["revision"] as? Int)
            scorerEpoch = try XCTUnwrap((snap["scorer"] as? [String: Any])?["epoch"] as? Int)
        }

        // Reconnect first phone: sticky discard notice appears with the authoritative 6–4 score.
        try feedStats()
        toggleOffline(app)
        let discarded = app.descendants(matching: .any)["scorer.discarded"]
        XCTAssertTrue(discarded.waitForExistence(timeout: 20), "sticky discard notice shows")
        XCTAssertTrue(app.staticTexts["Scored on another device while you were offline"].exists)
        XCTAssertTrue(app.staticTexts["Discarded: CASCADE point ×2, Undo"].exists)
        waitValue(relaunchedLeft, equals: "6", message: "reverted to server's home score")
        waitValue(relaunchedRight, equals: "4", message: "adopted server's away score")
        shot(app, "05-discarded")

        // Sticky across polls, then dismisses on OK.
        Thread.sleep(forTimeInterval: 2.5)
        XCTAssertTrue(discarded.exists, "discard notice stays sticky until OK")
        app.buttons["scorer.discarded.ok"].tap()
        XCTAssertTrue(discarded.waitForNonExistence(timeout: 5), "OK clears the sticky notice")

        // 5. Camera screen offline badge check.
        app.buttons["scorer.leave"].tap()
        app.buttons["Stop scoring"].firstMatch.tap()
        XCTAssertTrue(app.buttons["schedule.camera"].waitForExistence(timeout: 15))
        app.buttons["schedule.camera"].tap()
        let takeOverAlert = app.alerts.buttons["home.camera.takeOver"].firstMatch
        if takeOverAlert.waitForExistence(timeout: 5) {
            XCUIDevice.shared.orientation = .landscapeLeft
            takeOverAlert.tap()
        } else {
            XCUIDevice.shared.orientation = .landscapeLeft
        }
        let tutorial = app.buttons["live.tutorial"]
        if tutorial.waitForExistence(timeout: 10) { tutorial.tap() }
        XCTAssertTrue(app.descendants(matching: .any)["live.score"].waitForExistence(timeout: 15))
        if app.buttons["live.takeOver"].exists {
            app.buttons["live.takeOver"].tap()
            Thread.sleep(forTimeInterval: 1.5)
        }
        toggleOffline(app, menuId: "live.menu")
        let liveTapLeft = app.buttons["live.tap.left"]
        XCTAssertTrue(liveTapLeft.waitForExistence(timeout: 10))
        liveTapLeft.tap()
        let liveConn = app.descendants(matching: .any)["live.connection"]
        waitValue(liveConn, equals: "Offline · 1 to sync", message: "camera shows offline queue badge")
        shot(app, "06-camera-offline")
        toggleOffline(app, menuId: "live.menu")
        XCTAssertTrue(liveConn.waitForNonExistence(timeout: 15), "camera offline badge hides once synced online")

        // Clean up: leave camera and end the team stream.
        app.buttons["live.leave"].tap()
        app.buttons["Leave"].firstMatch.tap()
        XCUIDevice.shared.orientation = .portrait
        let streamCard = app.buttons["schedule.streamState"]
        XCTAssertTrue(streamCard.waitForExistence(timeout: 10))
        streamCard.tap()
        XCTAssertTrue(app.buttons["schedule.endStream"].waitForExistence(timeout: 5))
        app.buttons["schedule.endStream"].tap()
        app.buttons["schedule.endStream.confirm"].firstMatch.tap()
        XCTAssertTrue(app.buttons["schedule.startStream"].waitForExistence(timeout: 30))
    }
}
