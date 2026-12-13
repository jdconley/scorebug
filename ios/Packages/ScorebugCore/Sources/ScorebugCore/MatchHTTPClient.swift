import Foundation
#if DEBUG
import os
#endif

#if DEBUG
/// Debug-only network switch enabled by `-ScorebugOfflineSwitch` for simulator and device UI tests.
/// When offline, every `MatchHTTPClient(endpoint:)` call fails immediately with
/// `URLError(.notConnectedToInternet)` without waiting 20 s for connectivity.
public enum DebugOfflineSwitch {
    private static let state = OSAllocatedUnfairLock(initialState: false)
    public static var isOffline: Bool {
        get { state.withLock { $0 } }
        set { state.withLock { $0 = newValue } }
    }
}
#endif

public enum MatchClientError: Error, Equatable, Sendable {
    case unauthorized
    case forbidden
    case http(status: Int, code: String?)
    case invalidResponse
    case invalidIdentifier
}

/// The Scorebug API client. Credentials are only sent
/// in Authorization headers; HTTP errors retain the server's code, never its body.
public struct MatchHTTPClient: MatchScoringClient, ScoringStateClient {
    public typealias Transport = @Sendable (URLRequest) async throws -> (Data, URLResponse)

    private struct Failure: Decodable { let error: String }

    private let endpoint: ScoringEndpoint
    private let transport: Transport
    private var sessionToken: String?

    /// Scoring needs both the scoped credential and current account approval.
    public func scoringSession(_ token: String?) -> Self {
        var copy = self
        copy.sessionToken = token
        return copy
    }

    // Reuse one owned session across clients. Waiting lets the first
    // LAN request survive the privacy prompt; the resource timeout also bounds
    // that connectivity wait, unlike URLRequest's inactivity timeout alone.
    static let defaultSession: URLSession = {
        let configuration = URLSessionConfiguration.default
        configuration.waitsForConnectivity = true
        configuration.timeoutIntervalForRequest = 20
        configuration.timeoutIntervalForResource = 20
        return URLSession(configuration: configuration)
    }()

    public init(endpoint: ScoringEndpoint) {
        #if DEBUG
        let session = Self.defaultSession
        self.init(endpoint: endpoint, transport: { request in
            if DebugOfflineSwitch.isOffline { throw URLError(.notConnectedToInternet) }
            return try await session.data(for: request)
        })
        #else
        self.init(endpoint: endpoint, session: Self.defaultSession)
        #endif
    }

    public init(endpoint: ScoringEndpoint, session: URLSession) {
        self.init(endpoint: endpoint, transport: { request in
            try await session.data(for: request)
        })
    }

    public init(endpoint: ScoringEndpoint, transport: @escaping Transport) {
        self.endpoint = endpoint
        self.transport = transport
    }

    /// The team's schedule, stream and camera routes (`/v1/teams/:teamId/…`), authorized by the
    /// person's session token. Match-token routes (snapshot, commands) stay on this client.
    public func team(_ teamId: String) -> TeamClient { TeamClient(client: self, teamId: teamId) }

    public var serverURL: URL { endpoint.url }

    static func isIdentifier(_ component: String) -> Bool {
        !component.isEmpty && component.utf8.count <= 128 && component.utf8.allSatisfy({ (65...90).contains($0) || (97...122).contains($0)
            || (48...57).contains($0) || $0 == 45 || $0 == 95 })
    }

    // MARK: Match join codes (docs/api.md)

    /// Returns a per-match score credential; send `take_over` before scoring.
    public func redeemInvite(code: String, deviceId: String) async throws -> InviteRedeemed {
        struct Request: Encodable { let code: String; let deviceId: String }
        return try await send(root: ["invites"], path: ["redeem"], method: "POST", token: sessionToken,
                              body: JSONEncoder().encode(Request(code: code, deviceId: deviceId)))
    }

    public func snapshot(credential: MatchCredential) async throws -> MatchSnapshotResponse {
        try await send(path: [credential.gameId], token: credential.token)
    }

    /// The stored scoring state with undo history, so the scorer can undo while offline.
    public func scoringState(credential: MatchCredential) async throws -> ScoringStateResponse {
        try await send(path: [credential.gameId, "scoring"], token: credential.token)
    }

    /// A 409 with a valid command outcome is a domain rejection, not a transport failure.
    public func execute(_ command: MatchCommand, credential: MatchCredential) async throws -> CommandOutcome {
        try await send(path: [credential.gameId, "commands"], method: "POST", token: credential.token,
                       body: JSONEncoder().encode(command), additionalStatuses: [409])
    }

    func send<Response: Decodable>(root: [String] = ["matches"], path: [String], method: String = "GET", token: String?,
                                          body: Data? = nil, additionalStatuses: Set<Int> = []) async throws -> Response {
        let (data, _) = try await perform(root: root, path: path, method: method, token: token, body: body,
                                          additionalStatuses: additionalStatuses)
        if Response.self == NoContent.self { return NoContent() as! Response }
        return try JSONDecoder().decode(Response.self, from: data)
    }

    /// One request and its status handling, for JSON and raw bodies alike. `contentType` and
    /// `accept` default to JSON; `additionalStatuses` are non-2xx statuses the caller handles.
    func perform(root: [String] = ["matches"], path: [String], query: [URLQueryItem] = [], method: String = "GET", token: String?,
                 body: Data? = nil, contentType: String = "application/json", accept: String = "application/json",
                 headers: [String: String] = [:], additionalStatuses: Set<Int> = []) async throws -> (Data, HTTPURLResponse) {
        var url = endpoint.url.appendingPathComponent("v1")
        for component in root { url.appendPathComponent(component) }
        // Identifiers follow the server's ASCII grammar, preventing a scoped path
        // from being redirected by a slash, percent escape, or dot segment.
        for component in path {
            guard Self.isIdentifier(component) else { throw MatchClientError.invalidIdentifier }
            url.appendPathComponent(component)
        }
        if !query.isEmpty {
            var components = URLComponents(url: url, resolvingAgainstBaseURL: false)
            components?.queryItems = query
            guard let withQuery = components?.url else { throw URLError(.badURL) }
            url = withQuery
        }
        var request = URLRequest(url: url, timeoutInterval: 20)
        request.httpMethod = method
        request.httpBody = body
        if let token { request.setValue("Bearer \(token)", forHTTPHeaderField: "Authorization") }
        if root == ["matches"], let sessionToken { request.setValue(sessionToken, forHTTPHeaderField: "X-Scorebug-Session") }
        request.setValue(accept, forHTTPHeaderField: "Accept")
        if body != nil { request.setValue(contentType, forHTTPHeaderField: "Content-Type") }
        for (name, value) in headers { request.setValue(value, forHTTPHeaderField: name) }
        let (data, response) = try await transport(request)
        guard let response = response as? HTTPURLResponse else { throw MatchClientError.invalidResponse }
        switch response.statusCode {
        case 401: throw MatchClientError.unauthorized
        case 403: throw MatchClientError.forbidden
        case 200..<300: break
        default:
            guard additionalStatuses.contains(response.statusCode) else {
                let code = (try? JSONDecoder().decode(Failure.self, from: data))?.error
                throw MatchClientError.http(status: response.statusCode, code: code)
            }
        }
        return (data, response)
    }
}

/// A 2xx reply whose body doesn't matter (204 No Content, or a body we ignore).
struct NoContent: Decodable {}

extension MatchHTTPClient {
    /// One team's member routes. Every identifier is checked before anything is sent.
    public struct TeamClient: Sendable {
        public let client: MatchHTTPClient
        public let teamId: String

        private struct StreamEnvelope: Decodable { let stream: TeamStreamView }
        private static let empty = Data("{}".utf8)

        private func send<Response: Decodable>(_ path: [String], method: String = "GET", token: String,
                                               body: Data? = nil) async throws -> Response {
            try await client.send(root: ["teams"], path: [teamId] + path, method: method, token: token, body: body)
        }

        // MARK: Schedule

        public func schedule(token: String) async throws -> ScheduleResponse {
            try await send(["schedule"], token: token)
        }

        /// Repeating the same creation (same ID) after a lost response is safe.
        public func create(_ creation: MatchCreation, token: String) async throws -> MatchSessionResponse {
            try await send(["matches"], method: "POST", token: token, body: JSONEncoder().encode(creation))
        }

        /// Upcoming matches only: 409 `match_started` otherwise.
        public func edit(_ id: String, _ edit: MatchEdit, token: String) async throws -> MatchSnapshot {
            struct Response: Decodable { let snapshot: MatchSnapshot }
            let response: Response = try await send(["matches", id], method: "PATCH", token: token, body: JSONEncoder().encode(edit))
            return response.snapshot
        }

        /// Upcoming matches only: 409 `match_started` otherwise.
        public func delete(_ id: String, token: String) async throws {
            let _: NoContent = try await send(["matches", id], method: "DELETE", token: token)
        }

        /// Puts these upcoming matches in this sequence, after every other match.
        public func reorder(_ ids: [String], token: String) async throws -> ScheduleResponse {
            struct Request: Encodable { let ids: [String] }
            return try await send(["schedule", "order"], method: "POST", token: token, body: JSONEncoder().encode(Request(ids: ids)))
        }

        /// A score credential for this device; send `start_match` or `take_over` to take the seat.
        public func join(_ id: String, deviceId: String, token: String) async throws -> MatchSessionResponse {
            struct Request: Encodable { let deviceId: String }
            return try await send(["matches", id, "join"], method: "POST", token: token,
                                  body: JSONEncoder().encode(Request(deviceId: deviceId)))
        }

        public func createInvite(gameId: String, token: String) async throws -> MatchInviteIssued {
            try await send(["matches", gameId, "invites"], method: "POST", token: token, body: Self.empty)
        }

        // MARK: Stream

        /// Any member. A refused start throws `StreamRefusal` with the server's code.
        public func startStream(videoProfile: StreamVideoProfile? = nil, token: String) async throws -> TeamStreamView {
            struct Request: Encodable { let videoProfile: StreamVideoProfile }
            let body: Data
            if let videoProfile {
                body = try JSONEncoder().encode(Request(videoProfile: videoProfile))
            } else {
                body = Self.empty
            }
            do {
                let envelope: StreamEnvelope = try await send(["stream", "start"], method: "POST", token: token, body: body)
                return envelope.stream
            } catch MatchClientError.http(status: 409, code: let code?) {
                throw StreamRefusal(code: code)
            }
        }

        /// Owner only.
        public func endStream(token: String) async throws -> TeamStreamView {
            let envelope: StreamEnvelope = try await send(["stream", "end"], method: "POST", token: token, body: Self.empty)
            return envelope.stream
        }

        /// Owner only: two more hours past the cap. 409 `stream_off` when there is no stream.
        public func extendStream(token: String) async throws -> TeamStreamView {
            let envelope: StreamEnvelope = try await send(["stream", "extend"], method: "POST", token: token, body: Self.empty)
            return envelope.stream
        }

        /// Owner only: show the camera, rather than the dead-time background, between matches.
        public func setShowCamera(_ show: Bool, token: String) async throws -> TeamStreamView {
            struct Request: Encodable { let showCameraBetweenMatches: Bool }
            let envelope: StreamEnvelope = try await send(["stream"], method: "PATCH", token: token,
                                                          body: JSONEncoder().encode(Request(showCameraBetweenMatches: show)))
            return envelope.stream
        }

        // MARK: Camera

        /// Makes this phone the team's camera (the take-over); the previous camera hears `moved`.
        public func claimCamera(deviceId: String, deviceName: String, token: String) async throws -> CameraState {
            struct Request: Encodable { let deviceId: String; let deviceName: String }
            return try await send(["camera"], method: "POST", token: token,
                                  body: JSONEncoder().encode(Request(deviceId: deviceId, deviceName: deviceName)))
        }

        public func heartbeat(_ beat: CameraHeartbeat, token: String) async throws -> CameraState {
            try await send(["camera", "heartbeat"], method: "POST", token: token, body: JSONEncoder().encode(beat))
        }

        /// The camera phone's preview frame (JPEG, a few tens of KB). Returns what the server wants
        /// next: a preview rate while someone is watching, nil when no one is. 409 `not_camera`
        /// once another phone took over.
        public func uploadFrame(_ jpeg: Data, deviceId: String, epoch: Int, token: String) async throws -> PreviewRequest? {
            struct Response: Decodable { let preview: PreviewRequest? }
            let (data, _) = try await client.perform(root: ["teams"], path: [teamId, "camera", "frame"],
                                                     query: [URLQueryItem(name: "deviceId", value: deviceId),
                                                             URLQueryItem(name: "epoch", value: String(epoch))],
                                                     method: "PUT", token: token, body: jpeg, contentType: "image/jpeg")
            return try JSONDecoder().decode(Response.self, from: data).preview
        }

        /// The latest camera frame, for a team member watching. `ifNoneMatch` is the previous
        /// frame's `tag`: the server answers `.unchanged` when it still is the latest, `.none`
        /// when it has no recent frame.
        public func frame(fps: Int, ifNoneMatch: String?, token: String) async throws -> FrameFetch {
            let (data, response) = try await client.perform(
                root: ["teams"], path: [teamId, "camera", "frame"], query: [URLQueryItem(name: "fps", value: String(fps))],
                token: token, accept: "image/jpeg", headers: ifNoneMatch.map { ["If-None-Match": $0] } ?? [:],
                additionalStatuses: [304])
            switch response.statusCode {
            case 304: return .unchanged
            case 204: return .none
            case 200:
                guard let tag = response.value(forHTTPHeaderField: "ETag"),
                      let age = response.value(forHTTPHeaderField: "X-Frame-Age-Ms").flatMap({ Int($0) }), age >= 0 else {
                    throw MatchClientError.invalidResponse
                }
                return .frame(CameraFrame(jpeg: data, age: .milliseconds(age), tag: tag))
            default:
                throw MatchClientError.http(status: response.statusCode, code: nil)
            }
        }
    }
}

/// One camera frame: a JPEG, how old it was when served, and its ETag (send it back as `ifNoneMatch`).
public struct CameraFrame: Equatable, Sendable {
    public let jpeg: Data
    public let age: Duration
    public let tag: String
    public init(jpeg: Data, age: Duration, tag: String) { self.jpeg = jpeg; self.age = age; self.tag = tag }
}

public enum FrameFetch: Equatable, Sendable {
    case frame(CameraFrame)
    /// The latest frame is the one sent as `ifNoneMatch`.
    case unchanged
    /// No recent frame: the camera is not sending.
    case none
}
