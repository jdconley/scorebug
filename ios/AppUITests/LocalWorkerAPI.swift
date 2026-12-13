import CryptoKit
import UIKit
import XCTest

/// The local Worker's API (ios/AppUITests/LocalWorker), called from the test runner by the screen
/// tour and the store media tests: who the stand-in Google signs in as, and team setup (two read
/// the team code and ID from the app).
extension XCTestCase {
    func acceptAdultTerms(_ app: XCUIApplication) {
        XCTAssertTrue(app.buttons["age.adult"].waitForExistence(timeout: 15))
        app.buttons["age.adult"].tap()
        app.buttons["age.accept"].tap()
        XCTAssertTrue(app.buttons["welcome.join"].waitForExistence(timeout: 15))
    }

    var localWorker: URL {
        URL(string: ProcessInfo.processInfo.environment["SCOREBUG_TEST_API_URL"] ?? "http://127.0.0.1:8787")!
    }

    func identity(_ email: String, name: String) throws {
        _ = try request("POST", "/dev/identity", body: ["email": email, "name": name])
    }

    /// Runs the sign-in redirect chain without a browser and returns a session token.
    /// Signs in with the stand-in Google, then joins the team `invite` names, if any.
    func apiSignIn(_ email: String, name: String, invite: String? = nil) throws -> String {
        try identity(email, name: name)
        let verifier = String(repeating: "v", count: 43) + String(Int.random(in: 1000...9999))
        let challenge = Self.challenge(verifier)
        var components = URLComponents(url: localWorker.appendingPathComponent("v1/auth/google/start"), resolvingAgainstBaseURL: false)!
        components.queryItems = [URLQueryItem(name: "challenge", value: challenge)]
        var location = try redirect(components.url!)
        while location.scheme != "scorebug" { location = try redirect(location) }
        let ticket = try XCTUnwrap(URLComponents(url: location, resolvingAgainstBaseURL: false)?.queryItems?.first { $0.name == "ticket" }?.value,
                                   "sign-in for \(email) ended at \(location)")
        let session = try request("POST", "/v1/auth/session", body: ["ticket": ticket, "verifier": verifier, "adultAcceptance": true])
        let token = try XCTUnwrap(session["token"] as? String)
        if let invite { _ = try call("POST", "/v1/team-invites/accept", token: token, body: ["code": invite]) }
        return token
    }

    /// From the team page (in the app): a team code from a new invite link.
    func inviteCode(_ app: XCUIApplication) -> String {
        app.buttons["team.invite"].tap()
        XCTAssertTrue(app.buttons["invite.createLink"].waitForExistence(timeout: 5))
        app.buttons["invite.createLink"].tap()
        let code = app.staticTexts["invite.teamCode"]
        XCTAssertTrue(code.waitForExistence(timeout: 10))
        let value = code.label.replacingOccurrences(of: "Code ", with: "").replacingOccurrences(of: " ", with: "")
        app.buttons["Done"].tap()
        return value
    }

    /// The team the app's Schedule shows, from its Team button.
    func shownTeamId(_ app: XCUIApplication) throws -> String {
        let button = app.buttons.matching(NSPredicate(format: "identifier BEGINSWITH 'home.team.'")).firstMatch
        XCTAssertTrue(button.waitForExistence(timeout: 10))
        return String(button.identifier.dropFirst("home.team.".count))
    }

    /// Reports the team stream's container as sending, as the real one does every few seconds;
    /// the first report takes the stream live.
    func streamContainer(team: String, token: String) throws -> () throws -> Void {
        let schedule = try request("GET", "/v1/teams/\(team)/schedule", token: token)
        let streamId = try XCTUnwrap((schedule["stream"] as? [String: Any])?["id"] as? String)
        return {
            _ = try self.request("POST", "/dev/teams/\(team)/worker-status",
                                 body: ["streamId": streamId, "output": "live", "camera": "connected", "frames": 900])
        }
    }

    /// A camera frame for the scorer's preview, through a stand-in camera phone that claims the
    /// camera (POST /dev/teams/<teamId>/frame). Frames go stale after 10 s: post again while waiting.
    /// The JPEG at SCOREBUG_TEST_FRAME (a test pattern), else drawn color bars.
    func cameraFrame(team: String) throws {
        var request = URLRequest(url: URL(string: "/dev/teams/\(team)/frame", relativeTo: localWorker)!)
        request.httpMethod = "POST"
        request.setValue("image/jpeg", forHTTPHeaderField: "Content-Type")
        request.httpBody = Self.testFrame
        let (data, response) = try send(request, follow: true)
        XCTAssertLessThan(response.statusCode, 400, "frame: \(String(decoding: data, as: UTF8.self))")
    }

    private static let testFrame: Data = {
        if let path = ProcessInfo.processInfo.environment["SCOREBUG_TEST_FRAME"], let data = FileManager.default.contents(atPath: path) {
            return data
        }
        let colors: [UIColor] = [.white, .yellow, .cyan, .green, .magenta, .red, .blue]
        let image = UIGraphicsImageRenderer(size: CGSize(width: 480, height: 270)).image { context in
            for (index, color) in colors.enumerated() {
                color.setFill()
                context.fill(CGRect(x: CGFloat(index) * 480 / 7, y: 0, width: 480 / 7 + 1, height: 270))
            }
        }
        return image.jpegData(compressionQuality: 0.7) ?? Data()
    }()

    /// Waits for `element`, keeping the container's reports coming.
    func waitFeeding(_ element: XCUIElement, _ container: () throws -> Void, timeout: Int = 40) throws -> Bool {
        for _ in 0..<(timeout / 2) {
            try container()
            if element.waitForExistence(timeout: 2) { return true }
        }
        return false
    }

    func call(_ method: String, _ path: String, token: String, body: [String: Any]) throws -> [String: Any] {
        try request(method, path, token: token, body: body)
    }

    func request(_ method: String, _ path: String, token: String? = nil, body: [String: Any]? = nil) throws -> [String: Any] {
        var request = URLRequest(url: URL(string: path, relativeTo: localWorker)!)
        request.httpMethod = method
        if let token { request.setValue("Bearer \(token)", forHTTPHeaderField: "Authorization") }
        if let body {
            request.httpBody = try JSONSerialization.data(withJSONObject: body)
            request.setValue("application/json", forHTTPHeaderField: "Content-Type")
        }
        let (data, response) = try send(request, follow: true)
        XCTAssertLessThan(response.statusCode, 400, "\(method) \(path): \(String(decoding: data, as: UTF8.self))")
        return (try? JSONSerialization.jsonObject(with: data) as? [String: Any]) ?? [:]
    }

    func redirect(_ url: URL) throws -> URL {
        let (_, response) = try send(URLRequest(url: url), follow: false)
        let location = try XCTUnwrap(response.value(forHTTPHeaderField: "Location"), "no redirect from \(url)")
        return try XCTUnwrap(URL(string: location, relativeTo: url)?.absoluteURL)
    }

    func send(_ request: URLRequest, follow: Bool) throws -> (Data, HTTPURLResponse) {
        let session = follow ? URLSession.shared : URLSession(configuration: .ephemeral, delegate: NoRedirects(), delegateQueue: nil)
        var result: Result<(Data, HTTPURLResponse), Error>?
        let done = expectation(description: "request")
        session.dataTask(with: request) { data, response, error in
            if let data, let response = response as? HTTPURLResponse { result = .success((data, response)) }
            else { result = .failure(error ?? URLError(.badServerResponse)) }
            done.fulfill()
        }.resume()
        wait(for: [done], timeout: 20)
        return try XCTUnwrap(result).get()
    }

    static func challenge(_ verifier: String) -> String {
        Data(SHA256.hash(data: Data(verifier.utf8))).base64EncodedString()
            .replacingOccurrences(of: "+", with: "-").replacingOccurrences(of: "/", with: "_").replacingOccurrences(of: "=", with: "")
    }
}

private final class NoRedirects: NSObject, URLSessionTaskDelegate {
    func urlSession(_ session: URLSession, task: URLSessionTask, willPerformHTTPRedirection response: HTTPURLResponse,
                    newRequest request: URLRequest, completionHandler: @escaping (URLRequest?) -> Void) { completionHandler(nil) }
}
