import Foundation
import XCTest
@testable import ScorebugCore

/// The schedule, team stream and camera routes, held to packages/protocol/fixtures/team-stream-v1.json
/// (the same file the TypeScript contract test checks against the protocol types).
final class TeamStreamClientTests: XCTestCase {
    private func fixtureData() throws -> Data {
        try Data(contentsOf: XCTUnwrap(Bundle.module.url(forResource: "team-stream-v1", withExtension: "json", subdirectory: "Fixtures")))
    }

    private func fixtureObject(_ key: String) throws -> [String: Any] {
        let root = try XCTUnwrap(JSONSerialization.jsonObject(with: fixtureData()) as? [String: Any])
        return try XCTUnwrap(root[key] as? [String: Any], key)
    }

    private func fixtureJSON(_ key: String) throws -> String {
        String(decoding: try JSONSerialization.data(withJSONObject: fixtureObject(key)), as: UTF8.self)
    }

    private func assertRoundTrips<T: Codable>(_ type: T.Type, _ key: String, file: StaticString = #filePath, line: UInt = #line) throws -> T {
        let data = try JSONSerialization.data(withJSONObject: fixtureObject(key))
        let value = try JSONDecoder().decode(type, from: data)
        XCTAssertEqual(try JSONSerialization.jsonObject(with: JSONEncoder().encode(value)) as? NSDictionary,
                       try JSONSerialization.jsonObject(with: data) as? NSDictionary, key, file: file, line: line)
        return value
    }

    private func date(_ text: String) -> Date { ServerDate.parse(text)! }

    // MARK: Fixtures (workerState, workerStateBetween and workerStatus are the container's, not the app's)

    func testEveryAppFixtureDecodesAndRoundTripsWithoutWireChanges() throws {
        let heartbeat = try assertRoundTrips(CameraHeartbeat.self, "heartbeat")
        XCTAssertEqual(heartbeat.deviceId, "fixture-camera")
        XCTAssertEqual(heartbeat.epoch, 2)
        XCTAssertEqual(heartbeat.stats?.rung, .p1080)
        XCTAssertEqual(heartbeat.stats?.thermal, .nominal)
        XCTAssertEqual(heartbeat.stats?.publishingAttemptId, UUID(uuidString: "0b6d8d1e-6a55-4c4e-9f2a-7f1c2b3a4d5e"))
        XCTAssertEqual(heartbeat.stats?.rttMs, 42.5)
        XCTAssertEqual(heartbeat.stats?.retransmittedPackets, 12)

        let camera = try assertRoundTrips(CameraState.self, "cameraState")
        XCTAssertEqual(camera.role, .camera)
        XCTAssertNil(camera.movedTo)
        XCTAssertEqual(camera.epoch, 2)
        XCTAssertEqual(camera.publishURL?.host, "live.cloudflare.example")
        XCTAssertEqual(camera.publishURL?.port, 778)
        XCTAssertEqual(camera.onAir, CameraState.OnAir(matchId: "fixture-game", title: "Spikers vs Diggers"))
        XCTAssertEqual(camera.next, CameraState.Next(matchId: "fixture-next", title: "Spikers vs Blockers",
                                                     scheduledAt: date("2026-09-14T18:00:00.000Z")))
        XCTAssertEqual(camera.teamName, "Wildcats")
        XCTAssertEqual(camera.serverTime, date("2026-09-14T17:05:01.000Z"))

        let moved = try assertRoundTrips(CameraState.self, "cameraMoved")
        XCTAssertEqual(moved.role, .moved)
        XCTAssertEqual(moved.movedTo, "Court cam")
        XCTAssertNil(moved.publishURL)

        let schedule = try assertRoundTrips(ScheduleResponse.self, "schedule")
        XCTAssertEqual(schedule.matches.map(\.id), ["fixture-game", "fixture-next"])
        XCTAssertEqual(schedule.matches.map(\.status), [.active, .upcoming])
        XCTAssertEqual(schedule.defaultRules, MatchFormat.bestOf3.rules)
        XCTAssertEqual(schedule.serverTime, date("2026-09-14T17:05:01.000Z"))
        let next = schedule.matches[1]
        XCTAssertEqual(next.scheduledAt, date("2026-09-14T18:00:00.000Z"))
        XCTAssertEqual(next.order, 2)
        XCTAssertEqual(next.tournament, "Winter Classic")
        XCTAssertEqual(next.court, "Court 3")
        XCTAssertNil(next.startedAt)
        XCTAssertNil(next.endedAt)
        XCTAssertEqual(schedule.matches[0].startedAt, date("2026-09-14T01:00:00.000Z"))

        let stream = schedule.stream
        XCTAssertEqual(stream, camera.stream)
        XCTAssertEqual(stream.id, "5f0c1a8e-2b7d-4c3a-9e1f-6a2b3c4d5e6f")
        XCTAssertEqual(stream.state, .live)
        XCTAssertTrue(stream.isLive)
        XCTAssertEqual(stream.startedAt, date("2026-09-14T16:45:00.000Z"))
        XCTAssertEqual(stream.endsAt, date("2026-09-15T06:45:00.000Z"))
        XCTAssertFalse(stream.endingSoon)
        XCTAssertEqual(stream.onAirMatchId, "fixture-game")
        XCTAssertEqual(stream.nextMatchId, "fixture-next")
        XCTAssertFalse(stream.showCameraBetweenMatches)
        XCTAssertEqual(stream.camera, TeamCamera(deviceId: "fixture-camera", deviceName: "Court cam", epoch: 2,
                                                 lastSeenAt: date("2026-09-14T17:05:00.000Z")))
        XCTAssertEqual(stream.health, StreamHealth(status: .good, rung: .p1080, backlogMs: 120,
                                                   updatedAt: date("2026-09-14T17:05:00.000Z")))
        XCTAssertEqual(stream.youtube?.url?.absoluteString, "https://www.youtube.com/watch?v=fixture-broadcast")
        XCTAssertEqual(stream.youtube?.channelTitle, "Wildcats Volleyball")
        XCTAssertNil(stream.youtube?.channelThumbnail)
    }

    func testOffStreamDecodesNullsAndEveryHealthStatus() throws {
        let off = #"{"id":null,"state":"off","startedAt":null,"endsAt":null,"endingSoon":false,"onAirMatchId":null,"nextMatchId":null,"showCameraBetweenMatches":true,"camera":null,"health":null,"youtube":null,"posterUrl":null}"#
        let view = try JSONDecoder().decode(TeamStreamView.self, from: Data(off.utf8))
        XCTAssertEqual(view.state, .off)
        XCTAssertFalse(view.isLive)
        XCTAssertNil(view.health)
        XCTAssertEqual(try JSONSerialization.jsonObject(with: JSONEncoder().encode(view)) as? NSDictionary,
                       try JSONSerialization.jsonObject(with: Data(off.utf8)) as? NSDictionary)
        for (raw, status) in [("good", StreamHealth.Status.good), ("fair", .fair), ("poor", .poor), ("offline", .offline)] {
            let json = #"{"status":"\#(raw)","rung":null,"backlogMs":null,"updatedAt":null}"#
            XCTAssertEqual(try JSONDecoder().decode(StreamHealth.self, from: Data(json.utf8)).status, status)
        }
        for state in ["starting", "ending"] {
            let json = off.replacingOccurrences(of: #""off""#, with: "\"\(state)\"")
            XCTAssertEqual(try JSONDecoder().decode(TeamStreamView.self, from: Data(json.utf8)).state.rawValue, state)
        }
    }

    /// A newer server's values must never break reading the schedule or the camera state.
    func testUnknownServerValuesDecodeToSafeFallbacks() throws {
        var schedule = try fixtureObject("schedule")
        var stream = try XCTUnwrap(schedule["stream"] as? [String: Any])
        stream["state"] = "paused"
        var health = try XCTUnwrap(stream["health"] as? [String: Any])
        health["status"] = "excellent"
        health["rung"] = "4k"
        stream["health"] = health
        schedule["stream"] = stream
        var matches = try XCTUnwrap(schedule["matches"] as? [[String: Any]])
        matches[0]["status"] = "suspended"
        matches[1]["scorebugStyle"] = "hologram"
        schedule["matches"] = matches

        let decoded = try JSONDecoder().decode(ScheduleResponse.self, from: JSONSerialization.data(withJSONObject: schedule))
        XCTAssertEqual(decoded.stream.state, .unknown)
        XCTAssertFalse(decoded.stream.isLive)
        XCTAssertEqual(decoded.stream.health?.status, .unknown)
        XCTAssertNil(decoded.stream.health?.rung)
        XCTAssertEqual(decoded.stream.health?.backlogMs, 120)
        XCTAssertEqual(decoded.matches[0].status, .unknown)
        XCTAssertEqual(decoded.matches[1].scorebugStyle, .bar)

        var camera = try fixtureObject("cameraState")
        camera["role"] = "observer"
        camera["stream"] = stream
        let state = try JSONDecoder().decode(CameraState.self, from: JSONSerialization.data(withJSONObject: camera))
        XCTAssertEqual(state.role, .unknown)
        XCTAssertEqual(state.stream.state, .unknown)
        XCTAssertEqual(state.stream.health?.status, .unknown)

        // Known values still encode exactly as the server sends them.
        XCTAssertEqual(try JSONEncoder().encode(StreamState.live), Data(#""live""#.utf8))
        XCTAssertEqual(try JSONEncoder().encode(StreamHealth.Status.poor), Data(#""poor""#.utf8))
    }

    func testDatesDecodeWithOrWithoutFractionalSeconds() throws {
        let json = #"{"deviceId":"d","deviceName":"Cam","epoch":1,"lastSeenAt":"2026-09-14T17:05:00Z"}"#
        let camera = try JSONDecoder().decode(TeamCamera.self, from: Data(json.utf8))
        XCTAssertEqual(camera.lastSeenAt, date("2026-09-14T17:05:00.000Z"))
        let fractional = try JSONDecoder().decode(TeamCamera.self, from: Data(json.replacingOccurrences(of: "00Z", with: "00.250Z").utf8))
        XCTAssertEqual(fractional.lastSeenAt?.timeIntervalSince(camera.lastSeenAt!) ?? 0, 0.25, accuracy: 0.0001)
        XCTAssertThrowsError(try JSONDecoder().decode(TeamCamera.self, from: Data(json.replacingOccurrences(of: "2026-09-14T17:05:00Z", with: "yesterday").utf8)))
    }

    func testScheduledMatchHelpers() throws {
        let schedule = try JSONDecoder().decode(ScheduleResponse.self, from: JSONSerialization.data(withJSONObject: fixtureObject("schedule")))
        let (onAir, next) = (schedule.matches[0], schedule.matches[1])
        XCTAssertEqual(onAir.title, "Spikers vs Diggers")
        XCTAssertEqual(next.title, "Spikers vs Blockers")
        XCTAssertTrue(next.isNext(in: schedule.stream))
        XCTAssertFalse(onAir.isNext(in: schedule.stream))
        XCTAssertTrue(onAir.isOnAir(in: schedule.stream))
        XCTAssertFalse(next.isOnAir(in: schedule.stream))
    }

    // MARK: Routes

    func testScheduleRoutesSendTheSessionTokenAndExactBodies() async throws {
        let schedule = try fixtureJSON("schedule")
        let snapshot = try JSONSerialization.data(withJSONObject: XCTUnwrap((fixtureObject("schedule")["matches"] as? [Any])?[1]))
        let snapshotJSON = String(decoding: snapshot, as: UTF8.self)
        let session = #"{"snapshot":\#(snapshotJSON),"credential":{"gameId":"fixture-next","deviceId":"phone","role":"score","token":"scoped"},"serverTime":"2026-09-14T17:05:01.000Z"}"#
        let recorder = Recorder(replies: [
            "GET /control/v1/teams/t1/schedule": (200, schedule),
            "POST /control/v1/teams/t1/matches": (201, session),
            "PATCH /control/v1/teams/t1/matches/fixture-next": (200, #"{"snapshot":\#(snapshotJSON),"serverTime":"2026-09-14T17:05:01.000Z"}"#),
            "DELETE /control/v1/teams/t1/matches/fixture-next": (204, ""),
            "POST /control/v1/teams/t1/schedule/order": (200, schedule),
            "POST /control/v1/teams/t1/matches/fixture-next/join": (200, session),
        ])
        let team = try recorder.client().team("t1")
        let teams = MatchTeams(home: MatchTeam(name: "Spikers", shortName: "SPK", color: "#112233"),
                               away: MatchTeam(name: "Blockers", shortName: "BLK", color: "#778899"))

        let read = try await team.schedule(token: "session")
        XCTAssertEqual(read.matches.count, 2)
        let created = try await team.create(MatchCreation(id: "fixture-next", deviceId: "phone", teams: teams,
                                                          rules: MatchFormat.bestOf3.rules, start: false,
                                                          scheduledAt: date("2026-09-14T18:00:00Z"), court: "Court 3"),
                                            token: "session")
        XCTAssertEqual(created.credential.role, .score)
        let edited = try await team.edit("fixture-next", MatchEdit(teams: teams, rules: MatchFormat.bestOf5.rules,
                                                                   scheduledAt: nil, tournament: "Winter Classic", court: nil),
                                         token: "session")
        XCTAssertEqual(edited.id, "fixture-next")
        try await team.delete("fixture-next", token: "session")
        let reordered = try await team.reorder(["fixture-next", "fixture-game"], token: "session")
        XCTAssertEqual(reordered.stream.state, .live)
        let joined = try await team.join("fixture-next", deviceId: "phone", token: "session")
        XCTAssertEqual(joined.credential.gameId, "fixture-next")

        let seen = await recorder.seen
        XCTAssertEqual(seen.map(\.line), [
            "GET /control/v1/teams/t1/schedule",
            "POST /control/v1/teams/t1/matches",
            "PATCH /control/v1/teams/t1/matches/fixture-next",
            "DELETE /control/v1/teams/t1/matches/fixture-next",
            "POST /control/v1/teams/t1/schedule/order",
            "POST /control/v1/teams/t1/matches/fixture-next/join",
        ])
        XCTAssertTrue(seen.allSatisfy { $0.authorization == "Bearer session" })
        XCTAssertNil(seen[0].body)
        XCTAssertEqual(seen[1].body, [
            "id": "fixture-next", "deviceId": "phone",
            "teams": ["home": ["name": "Spikers", "shortName": "SPK", "color": "#112233"],
                      "away": ["name": "Blockers", "shortName": "BLK", "color": "#778899"]],
            "rules": ["bestOf": 3, "pointsToWin": 25, "decidingPointsToWin": 15, "winBy": 2, "pointCap": NSNull()],
            "start": false, "scheduledAt": "2026-09-14T18:00:00.000Z", "court": "Court 3",
        ] as NSDictionary)
        // An edit replaces every editable field; nil clears a detail.
        XCTAssertEqual(seen[2].body, [
            "teams": ["home": ["name": "Spikers", "shortName": "SPK", "color": "#112233"],
                      "away": ["name": "Blockers", "shortName": "BLK", "color": "#778899"]],
            "rules": ["bestOf": 5, "pointsToWin": 25, "decidingPointsToWin": 15, "winBy": 2, "pointCap": NSNull()],
            "scheduledAt": NSNull(), "tournament": "Winter Classic", "court": NSNull(),
        ] as NSDictionary)
        XCTAssertNil(seen[3].body)
        XCTAssertEqual(seen[4].body, ["ids": ["fixture-next", "fixture-game"]] as NSDictionary)
        XCTAssertEqual(seen[5].body, ["deviceId": "phone"] as NSDictionary)
    }

    func testStreamRoutesReturnTheStream() async throws {
        let envelope = #"{"stream":\#(try JSONSerialization.data(withJSONObject: fixtureObject("schedule")["stream"]!).utf8String),"serverTime":"2026-09-14T17:05:01.000Z"}"#
        let recorder = Recorder(replies: [
            "POST /control/v1/teams/t1/stream/start": (200, envelope),
            "POST /control/v1/teams/t1/stream/end": (200, envelope),
            "POST /control/v1/teams/t1/stream/extend": (200, envelope),
            "PATCH /control/v1/teams/t1/stream": (200, envelope),
        ])
        let team = try recorder.client().team("t1")
        let started = try await team.startStream(token: "session")
        XCTAssertEqual(started.state, .live)
        _ = try await team.endStream(token: "session")
        _ = try await team.extendStream(token: "session")
        let changed = try await team.setShowCamera(true, token: "session")
        XCTAssertEqual(changed.onAirMatchId, "fixture-game")

        let seen = await recorder.seen
        XCTAssertEqual(seen.map(\.line), [
            "POST /control/v1/teams/t1/stream/start",
            "POST /control/v1/teams/t1/stream/end",
            "POST /control/v1/teams/t1/stream/extend",
            "PATCH /control/v1/teams/t1/stream",
        ])
        XCTAssertTrue(seen.allSatisfy { $0.authorization == "Bearer session" })
        XCTAssertEqual(seen.map(\.body), [[:], [:], [:], ["showCameraBetweenMatches": true]] as [NSDictionary?])
    }

    func testARefusedStartThrowsItsCode() async throws {
        for code in ["busy", "youtube_needs_reconnect", "stream_live"] {
            let team = try Recorder(replies: ["POST /control/v1/teams/t1/stream/start": (409, #"{"error":"\#(code)"}"#)]).client().team("t1")
            do { _ = try await team.startStream(token: "session"); XCTFail("Should refuse") }
            catch let refusal as StreamRefusal { XCTAssertEqual(refusal, StreamRefusal(code: code)) }
        }
        let unreadable = try Recorder(replies: ["POST /control/v1/teams/t1/stream/start": (409, "nope")]).client().team("t1")
        do { _ = try await unreadable.startStream(token: "session"); XCTFail("Should throw") }
        catch let error as MatchClientError { XCTAssertEqual(error, .http(status: 409, code: nil)) }
        let ownerOnly = try Recorder(replies: ["POST /control/v1/teams/t1/stream/end": (403, #"{"error":"owner_required"}"#)]).client().team("t1")
        do { _ = try await ownerOnly.endStream(token: "session"); XCTFail("Should throw") }
        catch let error as MatchClientError { XCTAssertEqual(error, .forbidden) }
        let off = try Recorder(replies: ["POST /control/v1/teams/t1/stream/extend": (409, #"{"error":"stream_off"}"#)]).client().team("t1")
        do { _ = try await off.extendStream(token: "session"); XCTFail("Should throw") }
        catch let error as MatchClientError { XCTAssertEqual(error, .http(status: 409, code: "stream_off")) }
    }

    // MARK: Camera frames

    private final class Captured: @unchecked Sendable { var request: URLRequest? }

    private func frameClient(status: Int, headers: [String: String] = [:], body: Data = Data(), _ captured: Captured) throws -> MatchHTTPClient.TeamClient {
        MatchHTTPClient(endpoint: try ScoringEndpoint("https://example.com/control/"), transport: { request in
            captured.request = request
            return (body, HTTPURLResponse(url: request.url!, statusCode: status, httpVersion: nil, headerFields: headers)!)
        }).team("t")
    }

    func testUploadFrameSendsTheExactBytesAndDecodesThePreviewRequest() async throws {
        let jpeg = Data([0xFF, 0xD8, 0x00, 0x01, 0xFF, 0xD9])
        let captured = Captured()
        let team = try frameClient(status: 200, body: Data(#"{"preview":{"fps":2}}"#.utf8), captured)
        let preview = try await team.uploadFrame(jpeg, deviceId: "d", epoch: 3, token: "session")
        XCTAssertEqual(preview, PreviewRequest(fps: 2))
        let request = try XCTUnwrap(captured.request)
        XCTAssertEqual(request.httpMethod, "PUT")
        XCTAssertEqual(request.url?.path, "/control/v1/teams/t/camera/frame")
        XCTAssertEqual(URLComponents(url: request.url!, resolvingAgainstBaseURL: false)?.queryItems,
                       [URLQueryItem(name: "deviceId", value: "d"), URLQueryItem(name: "epoch", value: "3")])
        XCTAssertEqual(request.httpBody, jpeg)
        XCTAssertEqual(request.value(forHTTPHeaderField: "Content-Type"), "image/jpeg")
        XCTAssertEqual(request.value(forHTTPHeaderField: "Authorization"), "Bearer session")

        let none = try await frameClient(status: 200, body: Data(#"{"preview":null}"#.utf8), Captured())
            .uploadFrame(jpeg, deviceId: "d", epoch: 3, token: "session")
        XCTAssertNil(none)
    }

    func testUploadFrameFromAFormerCameraThrowsNotCamera() async throws {
        let team = try frameClient(status: 409, body: Data(#"{"error":"not_camera"}"#.utf8), Captured())
        do { _ = try await team.uploadFrame(Data([1]), deviceId: "d", epoch: 3, token: "session"); XCTFail("Should throw") }
        catch let error as MatchClientError { XCTAssertEqual(error, .http(status: 409, code: "not_camera")) }
    }

    func testUploadFrameRejectedAsInvalidSurfacesTheCode() async throws {
        let team = try frameClient(status: 400, body: Data(#"{"error":"invalid_frame"}"#.utf8), Captured())
        do { _ = try await team.uploadFrame(Data([1]), deviceId: "d", epoch: 3, token: "session"); XCTFail("Should throw") }
        catch let error as MatchClientError { XCTAssertEqual(error, .http(status: 400, code: "invalid_frame")) }
    }

    func testFrameFetchMapsUnauthorizedAndOtherSuccessStatuses() async throws {
        let unauthorized = try frameClient(status: 401, Captured())
        do { _ = try await unauthorized.frame(fps: 1, ifNoneMatch: nil, token: "session"); XCTFail("Should throw") }
        catch let error as MatchClientError { XCTAssertEqual(error, .unauthorized) }
        let partial = try frameClient(status: 206, headers: ["ETag": "\"1\"", "X-Frame-Age-Ms": "1"], body: Data([1]), Captured())
        do { _ = try await partial.frame(fps: 1, ifNoneMatch: nil, token: "session"); XCTFail("Should throw") }
        catch let error as MatchClientError { XCTAssertEqual(error, .http(status: 206, code: nil)) }
    }

    func testFrameFetchHandlesFrameUnchangedAndNone() async throws {
        let jpeg = Data([0xFF, 0xD8, 0xFF, 0xD9])
        let captured = Captured()
        let fetched = try await frameClient(status: 200, headers: ["ETag": "\"4\"", "X-Frame-Age-Ms": "1500", "Content-Type": "image/jpeg"],
                                            body: jpeg, captured).frame(fps: 2, ifNoneMatch: "\"3\"", token: "session")
        XCTAssertEqual(fetched, .frame(CameraFrame(jpeg: jpeg, age: .milliseconds(1500), tag: "\"4\"")))
        let request = try XCTUnwrap(captured.request)
        XCTAssertEqual(request.httpMethod, "GET")
        XCTAssertEqual(request.url?.path, "/control/v1/teams/t/camera/frame")
        XCTAssertEqual(URLComponents(url: request.url!, resolvingAgainstBaseURL: false)?.queryItems, [URLQueryItem(name: "fps", value: "2")])
        XCTAssertEqual(request.value(forHTTPHeaderField: "If-None-Match"), "\"3\"")
        XCTAssertEqual(request.value(forHTTPHeaderField: "Accept"), "image/jpeg")
        XCTAssertEqual(request.value(forHTTPHeaderField: "Authorization"), "Bearer session")

        let unchanged = try await frameClient(status: 304, Captured()).frame(fps: 1, ifNoneMatch: "\"4\"", token: "session")
        XCTAssertEqual(unchanged, .unchanged)
        let none = try await frameClient(status: 204, Captured()).frame(fps: 1, ifNoneMatch: nil, token: "session")
        XCTAssertEqual(none, .none)
        let first = Captured()
        _ = try await frameClient(status: 204, first).frame(fps: 1, ifNoneMatch: nil, token: "session")
        XCTAssertNil(first.request?.value(forHTTPHeaderField: "If-None-Match"))
    }

    func testFrameFetchWithoutAnETagIsAnInvalidResponse() async throws {
        let team = try frameClient(status: 200, headers: ["X-Frame-Age-Ms": "10"], body: Data([1]), Captured())
        do { _ = try await team.frame(fps: 1, ifNoneMatch: nil, token: "session"); XCTFail("Should throw") }
        catch let error as MatchClientError { XCTAssertEqual(error, .invalidResponse) }
    }

    func testCameraClaimAndHeartbeat() async throws {
        let state = try fixtureJSON("cameraState")
        let recorder = Recorder(replies: [
            "POST /control/v1/teams/t1/camera": (200, state),
            "POST /control/v1/teams/t1/camera/heartbeat": (200, try fixtureJSON("cameraMoved")),
        ])
        let team = try recorder.client().team("t1")
        let claimed = try await team.claimCamera(deviceId: "fixture-camera", deviceName: "Court cam", token: "session")
        XCTAssertEqual(claimed.role, .camera)
        XCTAssertNotNil(claimed.publishURL)
        let beat = try JSONDecoder().decode(CameraHeartbeat.self, from: JSONSerialization.data(withJSONObject: fixtureObject("heartbeat")))
        let moved = try await team.heartbeat(beat, token: "session")
        XCTAssertEqual(moved.role, .moved)
        XCTAssertEqual(moved.movedTo, "Court cam")
        _ = try await team.heartbeat(CameraHeartbeat(deviceId: "fixture-camera", epoch: 2, stats: nil), token: "session")

        let seen = await recorder.seen
        XCTAssertEqual(seen.map(\.line), [
            "POST /control/v1/teams/t1/camera",
            "POST /control/v1/teams/t1/camera/heartbeat",
            "POST /control/v1/teams/t1/camera/heartbeat",
        ])
        XCTAssertTrue(seen.allSatisfy { $0.authorization == "Bearer session" })
        XCTAssertEqual(seen[0].body, ["deviceId": "fixture-camera", "deviceName": "Court cam"] as NSDictionary)
        XCTAssertEqual(seen[1].body, try fixtureObject("heartbeat") as NSDictionary)
        // The server's schema is strict: no stats means no key, never null.
        XCTAssertEqual(seen[2].body, ["deviceId": "fixture-camera", "epoch": 2] as NSDictionary)
    }

    func testStatsReportClampsReadingsTheServerWouldReject() throws {
        let attempt = UUID(uuidString: "ABCDEF01-2345-6789-ABCD-EF0123456789")!
        let report = StreamStatsReport(publishingAttemptId: attempt, rung: .p540, thermal: .critical, rttMs: .nan,
                                       sendRateMbps: -1, senderBufferMs: -5, sentPackets: 10, retransmittedPackets: -1,
                                       droppedPackets: 2, queueDropped: -3)
        let body = try JSONSerialization.jsonObject(with: JSONEncoder().encode(report)) as? NSDictionary
        XCTAssertEqual(body, ["publishingAttemptId": "abcdef01-2345-6789-abcd-ef0123456789", "rung": "540p",
                              "thermal": "critical", "rttMs": 0, "sendRateMbps": 0, "senderBufferMs": 0, "sentPackets": 10,
                              "retransmittedPackets": 0, "droppedPackets": 2, "queueDropped": 0] as NSDictionary)
    }

    func testTeamRoutesRejectIdentifiersThatCouldEscapeTheTeam() async throws {
        let recorder = Recorder(replies: [:])
        let client = try recorder.client()
        for bad in ["../x", "a/b", "%2f", ""] {
            do { _ = try await client.team(bad).schedule(token: "s"); XCTFail("Should throw") }
            catch let error as MatchClientError { XCTAssertEqual(error, .invalidIdentifier) }
            do { _ = try await client.team("t1").join(bad, deviceId: "phone", token: "s"); XCTFail("Should throw") }
            catch let error as MatchClientError { XCTAssertEqual(error, .invalidIdentifier) }
            do { try await client.team("t1").delete(bad, token: "s"); XCTFail("Should throw") }
            catch let error as MatchClientError { XCTAssertEqual(error, .invalidIdentifier) }
        }
        let seen = await recorder.seen
        XCTAssertTrue(seen.isEmpty, "nothing is sent for an invalid identifier")
    }
}

private extension Data {
    var utf8String: String { String(decoding: self, as: UTF8.self) }
}

/// Answers by "METHOD path" and records every request it saw.
private actor Recorder {
    struct Seen: Sendable {
        let line: String
        let authorization: String?
        let bodyData: Data?
        var body: NSDictionary? {
            bodyData.flatMap { try? JSONSerialization.jsonObject(with: $0) as? NSDictionary }
        }
    }
    private let replies: [String: (Int, String)]
    private(set) var seen: [Seen] = []

    init(replies: [String: (Int, String)]) { self.replies = replies }

    func handle(_ request: URLRequest) throws -> (Data, URLResponse) {
        let line = "\(request.httpMethod ?? "GET") \(request.url!.path)"
        seen.append(Seen(line: line, authorization: request.value(forHTTPHeaderField: "Authorization"), bodyData: request.httpBody))
        guard let (status, body) = replies[line] else { throw URLError(.unsupportedURL) }
        return (Data(body.utf8), HTTPURLResponse(url: request.url!, statusCode: status, httpVersion: nil, headerFields: nil)!)
    }

    nonisolated func client() throws -> MatchHTTPClient {
        MatchHTTPClient(endpoint: try ScoringEndpoint("https://example.com/control/"), transport: { request in
            try await self.handle(request)
        })
    }
}
