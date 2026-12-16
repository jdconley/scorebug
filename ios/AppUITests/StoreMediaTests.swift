import XCTest

/// The App Store and website screenshots: the moments that matter, against the local Worker
/// with the Simulator camera reading a staged clip. Run by ios/AppStore/capture.sh, which stages
/// the clip, sets the status bar and passes:
///   SCOREBUG_STORE_MEDIA=<dir>    where PNGs are written
///   SCOREBUG_TEST_API_URL=<url>   the local Worker (see ios/README.md)
final class StoreMediaTests: XCTestCase {
    private var environment: [String: String] { ProcessInfo.processInfo.environment }
    private var directory: URL? {
        environment["SCOREBUG_STORE_MEDIA"].flatMap { $0.isEmpty ? nil : URL(fileURLWithPath: $0, isDirectory: true) }
    }

    override func setUpWithError() throws {
        continueAfterFailure = false
        try XCTSkipIf(directory == nil, "Set SCOREBUG_STORE_MEDIA to capture the store screenshots.")
    }

    override func tearDown() {
        XCUIDevice.shared.orientation = .portrait
        super.tearDown()
    }

    /// A team's day, from the schedule through set point. The preview uses the same match.
    func testMatchDay() throws {
        let preview = environment["SCOREBUG_STORE_PREVIEW"] == "1"
        let coach = try apiSignIn("coach@example.com", name: "Riley Martinez")
        let team = try call("POST", "/v1/teams", token: coach, body: ["name": "Wildcats 14 Blue"])
        let id = try XCTUnwrap((team["team"] as? [String: Any])?["id"] as? String)
        let path = "/v1/teams/\(id)"
        _ = try call("PATCH", path, token: coach, body: ["color": "#2563eb", "slug": "wildcats"])
        for (index, opponent) in ["Falcons", "Summit", "Eagles"].enumerated() {
            _ = try call("POST", path + "/matches", token: coach, body: [
                "id": "store-\(index)", "deviceId": "coach-phone", "start": false,
                "teams": ["home": ["name": "Wildcats 14 Blue", "shortName": "WILDCATS", "color": "#2563eb"],
                          "away": ["name": opponent, "shortName": opponent.uppercased(), "color": ["#0D9488","#7C3AED","#DC2626"][index]]],
                "court": "Court \(index + 2)", "tournament": "Winter Classic",
                "rules": ["bestOf": 3, "pointsToWin": 25, "decidingPointsToWin": 15, "winBy": 2, "pointCap": NSNull()]
            ])
        }
        let invite = try call("POST", path + "/invites", token: coach, body: [:])
        let code = try XCTUnwrap(invite["code"] as? String)
        let app = XCUIApplication()
        app.launchEnvironment["SCOREBUG_TEST_RESET"] = "1"
        app.launchEnvironment["SCOREBUG_TEST_API_URL"] = localWorker.absoluteString
        app.launchEnvironment["SCOREBUG_TEST_FILE_CAPTURE"] = "1"
        app.launchArguments.append("-ScorebugStoreLinks")
        app.launch()
        acceptAdultTerms(app)
        let join = app.buttons["welcome.join"]
        XCTAssertTrue(join.waitForExistence(timeout: 20))
        if !preview { shot(app, "welcome") }
        join.tap()
        let field = app.textFields["join.code"]
        XCTAssertTrue(field.waitForExistence(timeout: 5))
        field.typeText(code)
        let name = app.textFields["join.name"]
        XCTAssertTrue(name.waitForExistence(timeout: 5))
        name.tap(); name.typeText("Sam Rivera\n")
        let start = app.buttons["schedule.startStream"]
        XCTAssertTrue(start.waitForExistence(timeout: 20))
        if !preview {
            shot(app, "home")
            app.buttons["schedule.share"].tap()
            XCTAssertTrue(app.buttons["watchLink.done"].waitForExistence(timeout: 5))
            shot(app, "watch-link")
            app.buttons["watchLink.done"].tap()
        }
        let add = app.buttons["schedule.addMatch"].firstMatch
        if !add.isHittable { app.swipeUp() }
        add.tap()
        let team2 = app.textFields["newMatch.team2.name"]
        XCTAssertTrue(team2.waitForExistence(timeout: 5))
        team2.tap(); team2.typeText("Mustangs 14 Orange\n")
        if !preview {
            shot(app, "new-match")
            let details = app.buttons["newMatch.details"]
            if details.waitForExistence(timeout: 3) {
                details.tap()
                Thread.sleep(forTimeInterval: 0.4)
            }
            app.swipeUp()
            shot(app, "styles")
            let startMatch = app.buttons["newMatch.start"]
            if !startMatch.isHittable { app.swipeUp() }
            startMatch.tap()
        } else {
            let startMatch = app.buttons["newMatch.start"]
            if !startMatch.isHittable { app.swipeUp() }
            startMatch.tap()
        }
        let left = app.buttons["score.left"], right = app.buttons["score.right"]
        XCTAssertTrue(left.waitForExistence(timeout: 20))
        for point in 1...21 {
            left.tap()
            if point <= 19 { right.tap() }
        }
        if !preview { shot(app, "scorer") }
        app.buttons["scorer.leave"].tap()
        app.buttons["Stop scoring"].firstMatch.tap()
        XCTAssertTrue(start.waitForExistence(timeout: 10))
        start.tap()
        let running = app.descendants(matching: .any).matching(NSPredicate(format: "label == 'Stream starting' OR label == 'Stream live'")).firstMatch
        XCTAssertTrue(running.waitForExistence(timeout: 30))
        let container = try streamContainer(team: id, token: coach)
        try container()
        app.buttons["schedule.camera"].tap()
        XCUIDevice.shared.orientation = .landscapeLeft
        let tutorial = app.buttons["live.tutorial"]
        XCTAssertTrue(tutorial.waitForExistence(timeout: 15))
        tutorial.tap()
        let shutter = app.buttons["live.shutter"]
        XCTAssertTrue(shutter.waitForExistence(timeout: 10))
        if !preview {
            app.buttons["live.format"].tap()
            let close = app.buttons["camera.panel.close"].firstMatch
            XCTAssertTrue(close.waitForExistence(timeout: 5))
            shot(app, "camera")
            close.coordinate(withNormalizedOffset: CGVector(dx: 0.3, dy: 0.5)).tap()
        }
        shutter.tap()
        XCTAssertTrue(try waitFeeding(app.staticTexts["live.livePill"], container))
        let good = app.descendants(matching: .any).matching(NSPredicate(format: "label BEGINSWITH 'Stream health Good'")).firstMatch
        XCTAssertTrue(try waitFeeding(good, container))
        let home = app.buttons["live.tap.left"], away = app.buttons["live.tap.right"]
        XCTAssertTrue(home.waitForExistence(timeout: 10))
        if !preview { shot(app, "live") }
        if preview { mark("start") }
        for button in [home, away, home, away, home, home] {
            try container()
            button.tap()
            if preview { Thread.sleep(forTimeInterval: 1.7) }
        }
        let confirm = app.buttons["setPoint.confirm"]
        XCTAssertTrue(confirm.waitForExistence(timeout: 5))
        if preview { Thread.sleep(forTimeInterval: 2) } else { shot(app, "set-point") }
        confirm.tap()
        try container()
        Thread.sleep(forTimeInterval: 3)
        if preview { mark("end") }
    }

    private func mark(_ name: String) {
        guard let directory else { return }
        let line = "\(name) \(Date().timeIntervalSince1970)\n"
        let file = directory.appendingPathComponent("marks.txt")
        if let handle = try? FileHandle(forWritingTo: file) {
            handle.seekToEndOfFile(); handle.write(Data(line.utf8)); try? handle.close()
        } else {
            try? FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
            try? Data(line.utf8).write(to: file)
        }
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

}
