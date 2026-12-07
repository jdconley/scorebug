import XCTest

/// First run and account screens against a local Worker, with a screenshot of each: Welcome, the
/// sign-in sheet, Create a team, joining by team code (which asks a name), and Settings for a
/// device account and then a signed-in one. Simulator QA, run by hand like ScreenTourTests:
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

        XCTAssertTrue(app.buttons["welcome.createTeam"].waitForExistence(timeout: 15))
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
        shot("a06-settings-device-only")

        google.tap()
        let proceed = XCUIApplication(bundleIdentifier: "com.apple.springboard").buttons["Continue"]
        if proceed.waitForExistence(timeout: 20) { proceed.tap() }
        XCTAssertTrue(app.buttons["settings.signOut"].waitForExistence(timeout: 20))
        shot("a07-settings-signed-in")

        app.buttons["settings.signOut"].tap()
        app.sheets.buttons["Sign out"].firstMatch.tap()
        XCTAssertTrue(app.buttons["welcome.signIn"].waitForExistence(timeout: 15), "a fresh device account, back to Welcome")
    }
}
