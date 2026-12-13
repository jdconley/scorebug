import Foundation
import ScorebugCore

/// A tiny in-memory stand-in for the hosted Worker: device accounts, Sign in with Apple,
/// Google sign-in (tickets and PKCE), linking and merging, sessions, `/v1/me`, teams and invites, the team's
/// schedule, stream and camera, scoring commands and match codes, with the same volleyball rules as the server.
actor FakeScorebugServer {
    struct Match {
        var snapshot: MatchSnapshot
        /// The scoring state behind the snapshot, with its undo history, as the server keeps it.
        var scoring: ScoringState
        /// Each command's outcome by ID, so a resend gets the first answer.
        var receipts: [String: CommandOutcome] = [:]

        init(snapshot: MatchSnapshot) {
            self.snapshot = snapshot
            scoring = ScoringState(score: snapshot.score, completedSets: snapshot.completedSets, history: [],
                                   status: snapshot.status == .ended ? .ended : .active, endReason: snapshot.endReason)
        }
    }

    struct FakeTeam {
        var team: Team
        var roles: [String: TeamRole] // personId → role
    }
    var people: [String: Person] = [:] // personId → person
    /// "google:<email>" or "apple:<subject>" → personId
    var identities: [String: String] = [:]
    var identityEmails: [String: String?] = [:]
    var sessions: [String: String] = [:] // token → personId
    var revokedSessions: [String] = []
    var tickets: [String: (email: String, challenge: String)] = [:]
    var deviceChallenges: Set<String> = []
    /// Refuse the next device attestation, as the Worker does a forged one.
    var refuseAttestation = false
    private var issuedCount = 0
    private func nextNumber() -> Int { issuedCount += 1; return issuedCount }
    var teams: [String: FakeTeam] = [:]
    var teamInvites: [String: (id: String, teamId: String, email: String?)] = [:] // code → invite
    var matchTeams: [String: String] = [:] // gameId → teamId
    var connections: [String: (personId: String, connection: YouTubeConnection)] = [:]
    var teamChannels: [String: String] = [:] // teamId → connectionId
    /// The team stream as the TeamObject keeps it.
    struct FakeStream {
        var state: StreamState = .off
        var onAir: String?
        var showCamera = false
        var health: StreamHealth?
        var youtube: StreamYouTube?
        var startedAt: Date?
        var endsAt: Date?
        var camera: TeamCamera?
    }
    var streams: [String: FakeStream] = [:] // teamId → stream
    var defaultRules: [String: MatchRules] = [:] // teamId → rules of its latest match
    /// Optional subscription entitlements by personId, returned on `GET /v1/me`.
    var entitlements: [String: EntitlementView] = [:]
    /// Optional team plans by teamId, returned on `GET /v1/teams/:id` and `GET /v1/teams/:id/schedule`.
    var teamPlans: [String: TeamPlanView] = [:]
    /// Signed transactions received by `POST /v1/me/subscription/sync`, in order.
    var syncedTransactions: [[String]] = []
    /// When set, `POST /v1/me/subscription/sync` fails with this status.
    var failSubscriptionSyncStatus: Int?
    /// Requested `videoProfile` values passed to `POST /v1/teams/:id/stream/start`.
    var requestedVideoProfiles: [String?] = []
    /// The next stream start answers 409 with this code.
    var refuseStreamStart: String?
    var youtubeTickets: [String: String] = [:] // ticket → personId
    /// What the next YouTube connect grants: a channel title, or nil for "no channel".
    var nextChannel: String? = "Wildcats Volleyball"
    var nextChannelStatus: YouTubeStatus = .ready
    var matches: [String: Match] = [:]
    var credentials: [String: MatchCredential] = [:] // token → credential
    var inviteCodes: [String: String] = [:] // code → gameId
    var requests: [(method: String, path: String, body: [String: Any]?, token: String?)] = []
    var dropNextReply = false
    /// Matches whose commands never get through, as on a dead connection.
    var unreachableCommands: Set<String> = []
    var failNextWith: URLError.Code?
    /// Every request fails as it does on a phone with no connection.
    var offline = false
    /// The server's clock minus this machine's (a phone 30 s fast is -30).
    var clockSkew: TimeInterval = 0
    var creationBodies: [[String: Any]] = []

    /// What `GET /v1/teams/{id}/camera/frame` answers, one reply per request, then 204 once they run out.
    enum FrameReply {
        case frame(Data, tag: String, ageMs: Int)
        case unchanged
        case none
        case status(Int)
        case unreachable
    }
    var frameReplies: [FrameReply] = []
    /// The `If-None-Match` and `fps` of every frame request, in order.
    var frameRequests: [(ifNoneMatch: String?, fps: String?)] = []
    func script(frames replies: [FrameReply]) { frameReplies = replies }

    func set(dropNextReply: Bool) { self.dropNextReply = dropNextReply }
    func set(refuseAttestation: Bool) { self.refuseAttestation = refuseAttestation }
    /// Someone else's account that already uses this Apple ID.
    func addAppleAccount(subject: String, email: String?, team teamId: String? = nil) {
        let person = Person(id: "p-apple-\(subject)", email: email, name: "Apple \(subject)", picture: nil, access: .adult)
        people[person.id] = person
        identities["apple:\(subject)"] = person.id
        identityEmails["apple:\(subject)"] = email
        if let teamId { addTeam(teamId, name: teams[teamId]?.team.name ?? "Team", member: person.id, role: .owner) }
    }
    func set(failNextWith code: URLError.Code?) { failNextWith = code }
    func set(offline: Bool) { self.offline = offline }
    func set(clockSkew: TimeInterval) { self.clockSkew = clockSkew }
    func set(commandsUnreachable gameId: String, _ on: Bool = true) {
        if on { unreachableCommands.insert(gameId) } else { unreachableCommands.remove(gameId) }
    }
    func addMatch(_ snapshot: MatchSnapshot, team teamId: String? = nil) {
        matches[snapshot.id] = Match(snapshot: snapshot)
        matchTeams[snapshot.id] = teamId
    }
    /// A signed-in person with a session token, on `teamId` if given.
    @discardableResult func signedIn(_ email: String, token: String, team teamId: String? = nil, role: TeamRole = .owner) -> Person {
        let person = person(for: email)
        sessions[token] = person.id
        if let teamId { addTeam(teamId, name: "Cascade 14 Black", member: person.id, role: role) }
        return person
    }
    func addTeam(_ id: String, name: String, member personId: String, role: TeamRole) {
        var team = teams[id] ?? FakeTeam(team: Team(id: id, name: name, shortName: ShortName.derive(from: name), color: "#2563EB", slug: "\(id)-k3f9x"), roles: [:])
        team.roles[personId] = role
        teams[id] = team
    }
    func addTeamInvite(code: String, teamId: String, email: String? = nil) { teamInvites[code] = ("inv-\(code)", teamId, email) }
    func revoke(token: String) { sessions[token] = nil }
    func setNextChannel(_ title: String?, status: YouTubeStatus = .ready) { nextChannel = title; nextChannelStatus = status }
    func setChannelStatus(_ id: String, _ status: YouTubeStatus) { connections[id]?.connection.status = status }
    func setStream(_ teamId: String, _ change: (inout FakeStream) -> Void) {
        var stream = streams[teamId] ?? FakeStream()
        change(&stream)
        streams[teamId] = stream
    }
    func set(refuseStreamStart code: String?) { refuseStreamStart = code }
    func set(entitlement: EntitlementView?, for personId: String) { entitlements[personId] = entitlement }
    func set(plan: TeamPlanView?, for teamId: String) { teamPlans[teamId] = plan }
    func set(failSubscriptionSyncStatus status: Int?) { failSubscriptionSyncStatus = status }
    /// A signed-in teen with a session token (for adult-gating tests).
    @discardableResult func signedInTeen(id: String, token: String, team teamId: String? = nil) -> Person {
        let person = Person(id: id, email: nil, name: "Teen", picture: nil, access: .teen)
        people[person.id] = person
        sessions[token] = person.id
        if let teamId { addTeam(teamId, name: "Cascade 14 Black", member: person.id, role: .member) }
        return person
    }
    /// A signed-in adult with an explicit person ID (such as a UUID string).
    @discardableResult func signedInAdult(id: String, email: String, token: String, team teamId: String? = nil, role: TeamRole = .owner) -> Person {
        let person = Person(id: id, email: email, name: "Adult", picture: nil, access: .adult)
        people[person.id] = person
        identities["google:\(email)"] = person.id
        identityEmails["google:\(email)"] = email
        sessions[token] = person.id
        if let teamId { addTeam(teamId, name: "Cascade 14 Black", member: person.id, role: role) }
        return person
    }
    func set(defaultRules rules: MatchRules?, team teamId: String) { defaultRules[teamId] = rules }
    /// Another phone starts a match, as `start_match` from its own credential would.
    func startMatch(_ gameId: String, by deviceId: String = "other-phone") {
        guard var match = matches[gameId], match.snapshot.status == .upcoming else { return }
        match.snapshot.status = .active
        match.snapshot.startedAt = Date()
        match.snapshot.scorer = MatchScorer(deviceId: deviceId, epoch: match.snapshot.scorer.epoch + 1)
        match.snapshot.revision += 1
        matches[gameId] = match
        if let teamId = matchTeams[gameId] { setStream(teamId) { $0.onAir = gameId } }
    }
    /// Another phone's command, made against the match as the server has it now.
    @discardableResult func run(_ operation: MatchOperation, on gameId: String, by deviceId: String) -> CommandOutcome {
        let snapshot = matches[gameId]!.snapshot
        return execute(MatchCommand(commandId: UUID().uuidString, gameId: gameId, deviceId: deviceId,
                                    expectedRevision: snapshot.revision, scorerEpoch: snapshot.scorer.epoch,
                                    issuedAt: now(), operation: operation))
    }
    /// A channel connected by `email`, set as `teamId`'s channel.
    func addChannel(_ id: String, title: String, by email: String, team teamId: String? = nil, status: YouTubeStatus = .ready) {
        let person = person(for: email)
        connections[id] = (person.id, YouTubeConnection(id: id, channelId: "UC-\(id)", channelTitle: title, channelThumbnail: nil,
                                                       status: status, createdAt: "t", updatedAt: "t"))
        if let teamId { teamChannels[teamId] = id }
    }

    /// Google's YouTube consent and the Worker's callback leg, for the person whose token started it.
    func authorizeYouTube(_ url: URL) -> URL {
        let personId = URLComponents(url: url, resolvingAgainstBaseURL: false)?.queryItems?.first { $0.name == "state" }?.value ?? ""
        let ticket = String(repeating: "y", count: 40) + String(format: "%03d", youtubeTickets.count)
        youtubeTickets[ticket] = personId
        return URL(string: "scorebug://auth?purpose=youtube&status=ok&ticket=\(ticket)")!
    }

    private func teamYouTube(_ teamId: String) -> Any {
        guard let id = teamChannels[teamId], let entry = connections[id] else { return NSNull() }
        return ["connectionId": id, "channelTitle": entry.connection.channelTitle, "channelThumbnail": NSNull(),
                "status": entry.connection.status.rawValue, "connectedBy": entry.personId]
    }

    /// The Google account `email`'s person, made on first use (`p-<local part>`).
    private func person(for email: String) -> Person {
        if let id = identities["google:\(email)"], let existing = people[id] { return existing }
        let person = Person(id: "p-\(email.split(separator: "@")[0])", email: email, name: email.split(separator: "@")[0].capitalized, picture: nil, access: .adult)
        people[person.id] = person
        identities["google:\(email)"] = person.id
        identityEmails["google:\(email)"] = email
        return person
    }

    /// Google's consent screen and the Worker's callback in one step: what
    /// `ASWebAuthenticationSession` hands back for `url` when `email` signs in. The person
    /// is decided when the app redeems the ticket, as on the Worker.
    func authorize(_ url: URL, as email: String?) -> URL {
        guard let email else { return URL(string: "scorebug://auth?status=cancelled")! }
        let items = URLComponents(url: url, resolvingAgainstBaseURL: false)?.queryItems ?? []
        let challenge = items.first { $0.name == "challenge" }?.value ?? ""
        let ticket = String(repeating: "t", count: 40) + String(format: "%03d", tickets.count)
        tickets[ticket] = (email, challenge)
        return URL(string: "scorebug://auth?status=ok&ticket=\(ticket)")!
    }

    /// The Worker's `linkIdentity` and `issueSession`: the identity's owner, else the session's
    /// person (linking it), else a new person. A device-only session merges into an owner.
    private func signIn(_ key: String, email: String?, name: String?, current token: String?, deviceName: Any?) -> (Int, Any) {
        let current = signedInPerson(token)
        let provider = String(key.split(separator: ":")[0])
        let linked = { (id: String) in self.identities.filter { $0.value == id }.map(\.key) }
        var person: Person
        if let ownerId = identities[key], let owner = people[ownerId] {
            if let current, current.id != owner.id {
                guard linked(current.id).isEmpty else { return (409, ["error": "identity_in_use"]) }
                for (id, var team) in teams {
                    guard let role = team.roles.removeValue(forKey: current.id) else { continue }
                    team.roles[owner.id] = team.roles[owner.id] == .owner ? .owner : role
                    teams[id] = team
                }
                sessions = sessions.filter { $0.value != current.id }
                people[current.id] = nil
            }
            person = owner
        } else if let current {
            guard !linked(current.id).contains(where: { $0.hasPrefix("\(provider):") }) else { return (409, ["error": "provider_linked"]) }
            person = current
            if person.email == nil { person.email = email }
            if person.name == nil { person.name = name }
            people[person.id] = person
            identities[key] = person.id
            identityEmails[key] = email
        } else if provider == "google", let email {
            person = self.person(for: email)
        } else {
            person = Person(id: "p-\(key.replacingOccurrences(of: ":", with: "-"))", email: email, name: name, picture: nil, access: .adult)
            people[person.id] = person
            identities[key] = person.id
            identityEmails[key] = email
        }
        if let token, current != nil { sessions[token] = nil; revokedSessions.append(token) }
        let issued = "session-\(nextNumber())"
        sessions[issued] = person.id
        return (200, ["token": issued, "person": encode(person), "serverTime": now()])
    }
    func snapshot(_ id: String) -> MatchSnapshot? { matches[id]?.snapshot }
    func issueCredential(gameId: String, deviceId: String, role: MatchRole) -> MatchCredential {
        let credential = MatchCredential(gameId: gameId, deviceId: deviceId, role: role, token: "cred-\(gameId)-\(deviceId)-\(role.rawValue)")
        credentials[credential.token] = credential
        return credential
    }
    func addInvite(code: String, gameId: String) { inviteCodes[code] = gameId }
    func operations(_ gameId: String) -> [String] {
        requests.filter { $0.method == "POST" && $0.path == "/v1/matches/\(gameId)/commands" }
            .compactMap { ($0.body?["operation"] as? [String: Any])?["type"] as? String }
    }

    /// The server's clock: this machine's, plus `set(clockSkew:)`.
    var clock: Date { Date().addingTimeInterval(clockSkew) }
    func now() -> String { ISO8601DateFormatter.fractional.string(from: clock) }

    func respond(_ request: URLRequest) throws -> (Data, URLResponse) {
        if offline { throw URLError(.notConnectedToInternet) }
        if let code = failNextWith { failNextWith = nil; throw URLError(code) }
        let path = request.url!.path
        let segments = path.split(separator: "/").map(String.init)
        if segments.count >= 4, segments[1] == "matches", segments[3] == "commands", unreachableCommands.contains(segments[2]) {
            throw URLError(.networkConnectionLost)
        }
        let method = request.httpMethod ?? "GET"
        if method == "GET", segments.count == 5, segments[1] == "teams", segments[3] == "camera", segments[4] == "frame" {
            return try frameReply(request)
        }
        let body = request.httpBody.flatMap { try? JSONSerialization.jsonObject(with: $0) as? [String: Any] }
        let token = request.value(forHTTPHeaderField: "Authorization")?.replacingOccurrences(of: "Bearer ", with: "")
        requests.append((method, path, body, token))
        let (status, object) = route(method: method, path: path, body: body ?? [:], token: token)
        if dropNextReply { dropNextReply = false; throw URLError(.networkConnectionLost) }
        let data = status == 204 ? Data() : try JSONSerialization.data(withJSONObject: object)
        return (data, HTTPURLResponse(url: request.url!, statusCode: status, httpVersion: nil, headerFields: nil)!)
    }

    private func frameReply(_ request: URLRequest) throws -> (Data, URLResponse) {
        let query = URLComponents(url: request.url!, resolvingAgainstBaseURL: false)?.queryItems
        frameRequests.append((request.value(forHTTPHeaderField: "If-None-Match"), query?.first { $0.name == "fps" }?.value))
        let reply = frameReplies.isEmpty ? FrameReply.none : frameReplies.removeFirst()
        func respond(_ status: Int, _ data: Data = Data(), _ headers: [String: String] = [:]) -> (Data, URLResponse) {
            (data, HTTPURLResponse(url: request.url!, statusCode: status, httpVersion: nil, headerFields: headers)!)
        }
        switch reply {
        case .frame(let jpeg, let tag, let ageMs): return respond(200, jpeg, ["ETag": tag, "X-Frame-Age-Ms": String(ageMs)])
        case .unchanged: return respond(304)
        case .none: return respond(204)
        case .status(let code): return respond(code, Data(#"{"error":"failed"}"#.utf8))
        case .unreachable: throw URLError(.networkConnectionLost)
        }
    }

    private func encode<T: Encodable>(_ value: T) -> Any {
        try! JSONSerialization.jsonObject(with: JSONEncoder().encode(value))
    }

    private func route(method: String, path: String, body: [String: Any], token: String?) -> (Int, Any) {
        let parts = path.split(separator: "/").map(String.init) // ["v1", ...]
        switch (method, Array(parts.dropFirst())) {
        case ("POST", ["auth", "device", "challenge"]):
            let challenge = "challenge-\(deviceChallenges.count + 1)"
            deviceChallenges.insert(challenge)
            return (200, ["challenge": challenge])
        case ("POST", ["auth", "device"]):
            guard deviceChallenges.remove(body["challenge"] as? String ?? "") != nil else { return (401, ["error": "challenge_invalid"]) }
            guard !refuseAttestation, body["keyId"] is String, !(body["attestation"] as? String ?? "").isEmpty else {
                refuseAttestation = false
                return (401, ["error": "attestation_invalid"])
            }
            let person = Person(id: "device-\(nextNumber())", email: nil, name: nil, picture: nil, access: .adult)
            people[person.id] = person
            let issued = "session-\(nextNumber())"
            sessions[issued] = person.id
            return (201, ["token": issued, "person": encode(person), "serverTime": now()])
        case ("POST", ["auth", "apple"]):
            // The fake identity token is `apple|<subject>|<email>|<hashed nonce>`.
            let parts = (body["identityToken"] as? String ?? "").split(separator: "|", omittingEmptySubsequences: false).map(String.init)
            guard parts.count == 4, parts[0] == "apple", parts[3] == AppleNonce.hash(body["nonce"] as? String ?? "") else {
                return (401, ["error": "apple_token_invalid"])
            }
            let name = [body["givenName"] as? String, body["familyName"] as? String].compactMap { $0 }.joined(separator: " ")
            return signIn("apple:\(parts[1])", email: parts[2].isEmpty ? nil : parts[2], name: name.isEmpty ? nil : name,
                          current: token, deviceName: body["deviceName"])
        case ("POST", ["auth", "session"]):
            let ticket = body["ticket"] as? String ?? "", verifier = body["verifier"] as? String ?? ""
            guard let pending = tickets.removeValue(forKey: ticket), PKCE.challenge(for: verifier) == pending.challenge else {
                return (401, ["error": "ticket_invalid"])
            }
            return signIn("google:\(pending.email)", email: pending.email, name: pending.email.split(separator: "@")[0].capitalized,
                          current: token, deviceName: body["deviceName"])
        case ("PATCH", ["me"]):
            guard var person = signedInPerson(token) else { return (401, ["error": "unauthorized"]) }
            let name = (body["name"] as? String)?.trimmingCharacters(in: .whitespacesAndNewlines)
            if let name, name.isEmpty || name.count > 64 { return (400, ["error": "invalid_request"]) }
            person.name = name
            people[person.id] = person
            return (200, ["person": encode(person), "serverTime": now()])
        case ("DELETE", ["auth", "session"]):
            guard let token, sessions.removeValue(forKey: token) != nil else { return (401, ["error": "unauthorized"]) }
            revokedSessions.append(token)
            return (204, [:])
        case ("DELETE", ["me"]):
            guard let person = signedInPerson(token) else { return (401, ["error": "unauthorized"]) }
            sessions = sessions.filter { $0.value != person.id }
            people[person.id] = nil
            identities = identities.filter { $0.value != person.id }
            connections = connections.filter { $0.value.personId != person.id }
            for (id, var team) in teams {
                team.roles[person.id] = nil
                if team.roles.isEmpty { teams[id] = nil; continue }
                if !team.roles.values.contains(.owner), let heir = team.roles.keys.sorted().first { team.roles[heir] = .owner }
                teams[id] = team
            }
            return (204, [:])
        case ("GET", ["me"]):
            guard let person = signedInPerson(token) else { return (401, ["error": "unauthorized"]) }
            let mine = teams.values.sorted { $0.team.id < $1.team.id }.compactMap { team in
                team.roles[person.id].map { TeamMembership(team: team.team, role: $0) }
            }
            let linked = identities.filter { $0.value == person.id }.keys.sorted().map { key in
                ["provider": String(key.split(separator: ":")[0]), "email": (identityEmails[key] ?? nil) ?? NSNull()] as [String: Any]
            }
            var response: [String: Any] = ["person": encode(person), "identities": linked, "teams": encode(mine), "serverTime": now()]
            if let entitlement = entitlements[person.id] { response["entitlement"] = encode(entitlement) }
            return (200, response)
        case ("POST", ["me", "subscription", "sync"]):
            guard let person = signedInPerson(token) else { return (401, ["error": "unauthorized"]) }
            if let status = failSubscriptionSyncStatus { return (status, ["error": "sync_failed"]) }
            let txs = body["signedTransactions"] as? [String] ?? []
            syncedTransactions.append(txs)
            let tier: EntitlementView.Tier = txs.contains(where: { $0.contains("pro") }) ? .pro
                : (txs.isEmpty ? .free : .hd)
            let productId: String? = txs.contains(where: { $0.contains("pro") })
                ? SubscriptionProductID.teamProYearly
                : (txs.isEmpty ? nil : SubscriptionProductID.teamHDMonthly)
            let entitlement = EntitlementView(
                active: tier != .free,
                tier: tier,
                productId: productId,
                expiresAt: tier == .free ? nil : Date().addingTimeInterval(30 * 86400),
                willRenew: tier != .free,
                source: tier == .free ? nil : .apple
            )
            entitlements[person.id] = entitlement
            return (200, ["entitlement": encode(entitlement), "serverTime": now()])
        case ("POST", ["teams"]):
            guard let person = signedInPerson(token) else { return (401, ["error": "unauthorized"]) }
            let id = "team-\(teams.count + 1)"
            addTeam(id, name: body["name"] as? String ?? "", member: person.id, role: .owner)
            return (201, ["team": encode(teams[id]!.team), "role": "owner", "serverTime": now()])
        case ("POST", ["team-invites", "accept"]):
            guard let person = signedInPerson(token) else { return (401, ["error": "unauthorized"]) }
            guard let code = TeamInviteCode.normalize(body["code"] as? String ?? ""), let invite = teamInvites[code] else {
                return (404, ["error": "invite_invalid"])
            }
            if let email = invite.email, email != person.email { return (403, ["error": "invite_email_mismatch"]) }
            addTeam(invite.teamId, name: "", member: person.id, role: teams[invite.teamId]?.roles[person.id] ?? .member)
            return (200, ["team": encode(teams[invite.teamId]!.team), "role": "member", "serverTime": now()])
        case ("POST", ["youtube", "connect"]):
            guard let person = signedInPerson(token) else { return (401, ["error": "unauthorized"]) }
            return (200, ["url": "https://accounts.google.test/o/oauth2/v2/auth?state=\(person.id)", "serverTime": now()])
        case ("POST", ["youtube", "connections"]):
            guard let person = signedInPerson(token) else { return (401, ["error": "unauthorized"]) }
            guard let owner = youtubeTickets.removeValue(forKey: body["ticket"] as? String ?? ""), owner == person.id else {
                return (404, ["error": "ticket_invalid"])
            }
            guard let title = nextChannel else { return (409, ["error": "youtube_no_channel"]) }
            // Reconnecting the same channel keeps its connection.
            let id = connections.first { $0.value.personId == person.id && $0.value.connection.channelTitle == title }?.key ?? "conn-\(connections.count + 1)"
            connections[id] = (person.id, YouTubeConnection(id: id, channelId: "UC-\(id)", channelTitle: title, channelThumbnail: nil,
                                                           status: nextChannelStatus, createdAt: "t", updatedAt: "t"))
            return (201, ["connection": encode(connections[id]!.connection), "serverTime": now()])
        case ("GET", ["youtube", "connections"]):
            guard let person = signedInPerson(token) else { return (401, ["error": "unauthorized"]) }
            let mine = connections.values.filter { $0.personId == person.id }.map(\.connection).sorted { $0.id < $1.id }
            return (200, ["connections": encode(mine), "serverTime": now()])
        case ("POST", let p) where p.count == 4 && p[0] == "youtube" && p[3] == "check":
            guard let person = signedInPerson(token) else { return (401, ["error": "unauthorized"]) }
            guard var entry = connections[p[2]], entry.personId == person.id else { return (404, ["error": "connection_not_found"]) }
            if entry.connection.status == .liveDisabled { entry.connection.status = .ready }
            connections[p[2]] = entry
            return (200, ["connection": encode(entry.connection), "serverTime": now()])
        case ("DELETE", let p) where p.count == 3 && p[0] == "youtube" && p[1] == "connections":
            guard let person = signedInPerson(token) else { return (401, ["error": "unauthorized"]) }
            guard let entry = connections[p[2]], entry.personId == person.id else { return (404, ["error": "connection_not_found"]) }
            connections.removeValue(forKey: p[2])
            for (teamId, connectionId) in teamChannels where connectionId == p[2] {
                teamChannels[teamId] = nil
            }
            return (204, [:])
        case ("PUT", let p) where p.count == 3 && p[0] == "teams" && p[2] == "youtube":
            guard let person = signedInPerson(token) else { return (401, ["error": "unauthorized"]) }
            guard let role = teams[p[1]]?.roles[person.id] else { return (404, ["error": "team_not_found"]) }
            guard role == .owner else { return (403, ["error": "owner_required"]) }
            if let id = body["connectionId"] as? String {
                guard connections[id]?.personId == person.id else { return (404, ["error": "connection_not_found"]) }
                teamChannels[p[1]] = id
            } else {
                teamChannels[p[1]] = nil
            }
            return (200, ["youtube": teamYouTube(p[1]), "serverTime": now()])
        case (_, let p) where p.count >= 2 && p[0] == "teams" && (p.count < 3 || p[2] != "matches"):
            return teamRoute(method: method, parts: p, body: body, token: token)
        case (_, let p) where p.count >= 3 && p[0] == "teams" && p[2] == "matches":
            guard let person = signedInPerson(token) else { return (401, ["error": "unauthorized"]) }
            guard teams[p[1]]?.roles[person.id] != nil else { return (404, ["error": "team_not_found"]) }
            return memberMatchRoute(method: method, teamId: p[1], rest: Array(p.dropFirst(3)), body: body)
        case ("POST", ["invites", "redeem"]):
            guard let code = InviteCode.normalize(body["code"] as? String ?? ""), let gameId = inviteCodes[code],
                  let match = matches[gameId] else { return (401, ["error": "invite_invalid"]) }
            guard match.snapshot.status != .ended else { return (410, ["error": "match_ended"]) }
            let credential = issueCredential(gameId: gameId, deviceId: body["deviceId"] as? String ?? "", role: .score)
            return (200, ["credential": encode(credential), "snapshot": encode(match.snapshot), "serverTime": now()])
        case ("GET", let p) where p.count == 2 && p[0] == "matches":
            guard let credential = credentials[token ?? ""], credential.gameId == p[1], let match = matches[p[1]] else { return (401, ["error": "unauthorized"]) }
            return (200, ["snapshot": encode(match.snapshot), "stream": encode(streamView(matchTeams[p[1]] ?? "")), "serverTime": now()])
        case ("GET", let p) where p.count == 3 && p[0] == "matches" && p[2] == "scoring":
            guard let credential = credentials[token ?? ""], credential.gameId == p[1], let match = matches[p[1]] else { return (401, ["error": "unauthorized"]) }
            return (200, encode(ScoringStateResponse(revision: match.snapshot.revision, scoring: match.scoring)))
        case ("POST", let p) where p.count == 3 && p[0] == "matches" && p[2] == "commands":
            guard let credential = credentials[token ?? ""], credential.gameId == p[1] else { return (401, ["error": "unauthorized"]) }
            let command = try! JSONDecoder().decode(MatchCommand.self, from: JSONSerialization.data(withJSONObject: body))
            let outcome = execute(command)
            return (outcome.accepted ? 200 : 409, encode(outcome))
        default:
            return (404, ["error": "not_found"])
        }
    }

    private func signedInPerson(_ token: String?) -> Person? { token.flatMap { sessions[$0] }.flatMap { people[$0] } }

    private func teamRoute(method: String, parts p: [String], body: [String: Any], token: String?) -> (Int, Any) {
        guard let person = signedInPerson(token) else { return (401, ["error": "unauthorized"]) }
        guard var team = teams[p[1]], let role = team.roles[person.id] else { return (404, ["error": "team_not_found"]) }
        let owner = role == .owner
        let invitesJSON = { self.invitesJSON(team.team.id) }
        switch (method, Array(p.dropFirst(2))) {
        case ("GET", []):
            let members = team.roles.sorted { ($0.value == .owner ? 0 : 1, $0.key) < ($1.value == .owner ? 0 : 1, $1.key) }.map { id, role in
                ["personId": id, "name": people[id]?.name ?? NSNull(), "email": (people[id]?.email).map { $0 as Any } ?? NSNull(), "role": role.rawValue] as [String: Any]
            }
            var result: [String: Any] = ["team": encode(team.team), "role": role.rawValue, "members": members,
                                         "youtube": teamYouTube(team.team.id), "serverTime": now()]
            if owner { result["invites"] = invitesJSON() }
            if let plan = teamPlans[team.team.id] { result["plan"] = encode(plan) }
            return (200, result)
        case ("PATCH", []):
            guard owner else { return (403, ["error": "owner_required"]) }
            if let name = body["name"] as? String { team.team.name = name }
            if let slug = body["slug"] as? String {
                guard !teams.values.contains(where: { $0.team.slug == slug && $0.team.id != team.team.id }) else {
                    return (409, ["error": "slug_taken"])
                }
                team.team.slug = slug
            }
            teams[team.team.id] = team
            return (200, ["team": encode(team.team), "serverTime": now()])
        case ("POST", ["invites"]):
            guard owner else { return (403, ["error": "owner_required"]) }
            let code = "ABCD\(2345 + teamInvites.count)".replacingOccurrences(of: "0", with: "Z").replacingOccurrences(of: "1", with: "Y")
            addTeamInvite(code: code, teamId: team.team.id, email: body["email"] as? String)
            let invite = invitesJSON().first { $0["id"] as? String == "inv-\(code)" }!
            return (201, ["invite": invite, "code": "\(code.prefix(4))-\(code.suffix(4))", "link": "https://scorebug.live/invite/\(code)",
                          "serverTime": now()])
        case ("DELETE", let rest) where rest.count == 2 && rest[0] == "invites":
            guard owner else { return (403, ["error": "owner_required"]) }
            guard let code = teamInvites.first(where: { $0.value.id == rest[1] })?.key else { return (404, ["error": "invite_not_found"]) }
            teamInvites[code] = nil
            return (200, ["invite": ["id": rest[1], "teamId": team.team.id, "email": NSNull(), "createdAt": "t", "expiresAt": "t", "revokedAt": "t"],
                          "serverTime": now()])
        case ("GET", ["schedule"]):
            return (200, schedule(team.team.id))
        case ("POST", ["schedule", "order"]):
            let ids = body["ids"] as? [String] ?? []
            guard Set(ids).count == ids.count,
                  ids.allSatisfy({ matches[$0]?.snapshot.status == .upcoming && matchTeams[$0] == team.team.id }) else {
                return (409, ["error": "invalid_order"])
            }
            let after = teamMatches(team.team.id).filter { !ids.contains($0.id) }.map(\.order).max() ?? 0
            for (index, id) in ids.enumerated() { matches[id]?.snapshot.order = after + 1 + index; matches[id]?.snapshot.revision += 1 }
            return (200, schedule(team.team.id))
        case ("POST", ["stream", "start"]):
            requestedVideoProfiles.append(body["videoProfile"] as? String)
            if let code = refuseStreamStart { refuseStreamStart = nil; return (409, ["error": code]) }
            if streams[team.team.id]?.state == .live { return (409, ["error": "stream_live"]) }
            setStream(team.team.id) {
                $0.state = .live; $0.startedAt = Date(); $0.endsAt = Date().addingTimeInterval(14 * 3600)
                $0.health = StreamHealth(status: .good, rung: .p1080, backlogMs: 120, updatedAt: Date())
            }
            return (200, ["stream": encode(streamView(team.team.id)), "serverTime": now()])
        case ("POST", ["stream", "end"]):
            guard owner else { return (403, ["error": "owner_required"]) }
            setStream(team.team.id) { $0.state = .off; $0.startedAt = nil; $0.endsAt = nil; $0.health = nil }
            return (200, ["stream": encode(streamView(team.team.id)), "serverTime": now()])
        case ("POST", ["stream", "extend"]):
            guard owner else { return (403, ["error": "owner_required"]) }
            guard streams[team.team.id]?.state == .live else { return (409, ["error": "stream_off"]) }
            setStream(team.team.id) { $0.endsAt = max($0.endsAt ?? Date(), Date()).addingTimeInterval(2 * 3600) }
            return (200, ["stream": encode(streamView(team.team.id)), "serverTime": now()])
        case ("PATCH", ["stream"]):
            guard owner else { return (403, ["error": "owner_required"]) }
            setStream(team.team.id) { $0.showCamera = body["showCameraBetweenMatches"] as? Bool ?? false }
            return (200, ["stream": encode(streamView(team.team.id)), "serverTime": now()])
        case ("POST", ["camera"]):
            let epoch = (streams[team.team.id]?.camera?.epoch ?? 0) + 1
            setStream(team.team.id) {
                $0.camera = TeamCamera(deviceId: body["deviceId"] as? String ?? "", deviceName: body["deviceName"] as? String ?? "",
                                       epoch: epoch, lastSeenAt: Date())
            }
            return (200, cameraState(team.team, epoch: epoch))
        case ("POST", ["camera", "heartbeat"]):
            return (200, cameraState(team.team, epoch: body["epoch"] as? Int ?? 0))
        case ("DELETE", let rest) where rest.count == 2 && rest[0] == "members":
            guard rest[1] == person.id || owner else { return (403, ["error": "owner_required"]) }
            guard let targetRole = team.roles[rest[1]] else { return (404, ["error": "member_not_found"]) }
            if targetRole == .owner, team.roles.values.filter({ $0 == .owner }).count == 1 { return (409, ["error": "last_owner"]) }
            team.roles[rest[1]] = nil
            teams[team.team.id] = team
            return (204, [:])
        default:
            return (404, ["error": "not_found"])
        }
    }

    // MARK: Schedule and stream

    private func teamMatches(_ teamId: String) -> [MatchSnapshot] {
        matches.values.filter { matchTeams[$0.snapshot.id] == teamId }.map(\.snapshot)
    }

    /// The server's `nextFirst`: timed matches by time, then the rest by order, then creation.
    static func nextFirst(_ a: MatchSnapshot, _ b: MatchSnapshot) -> Bool {
        let time = { (m: MatchSnapshot) in m.scheduledAt?.timeIntervalSince1970 ?? .infinity }
        if time(a) != time(b) { return time(a) < time(b) }
        if a.order != b.order { return a.order < b.order }
        return a.createdAt < b.createdAt
    }

    func streamView(_ teamId: String) -> TeamStreamView {
        let stream = streams[teamId] ?? FakeStream()
        let next = teamMatches(teamId).filter { $0.status != .ended && $0.id != stream.onAir }.sorted(by: Self.nextFirst).first
        return TeamStreamView(id: stream.state == .off ? nil : "stream-\(teamId)", state: stream.state, startedAt: stream.startedAt,
                              endsAt: stream.endsAt, endingSoon: false, onAirMatchId: stream.onAir, nextMatchId: next?.id,
                              showCameraBetweenMatches: stream.showCamera, camera: stream.camera,
                              health: stream.state == .off ? nil : stream.health, youtube: stream.youtube, posterURL: nil)
    }

    private func schedule(_ teamId: String) -> [String: Any] {
        let all = teamMatches(teamId)
        let open = all.filter { $0.status != .ended }.sorted(by: Self.nextFirst)
        let ended = all.filter { $0.status == .ended }.sorted { ($0.endedAt ?? .distantPast) > ($1.endedAt ?? .distantPast) }
        var result: [String: Any] = ["matches": (open + ended).map(encode), "stream": encode(streamView(teamId)),
                "defaultRules": defaultRules[teamId].map(encode) ?? NSNull(), "serverTime": now()]
        if let plan = teamPlans[teamId] { result["plan"] = encode(plan) }
        return result
    }

    private func cameraState(_ team: Team, epoch: Int) -> Any {
        let stream = streamView(team.id)
        let current = stream.camera
        let role: CameraState.Role = current?.epoch == epoch ? .camera : .moved
        let onAir = stream.onAirMatchId.flatMap { matches[$0]?.snapshot }
        let next = stream.nextMatchId.flatMap { matches[$0]?.snapshot }
        let url = role == .camera && stream.state == .live ? URL(string: "srt://live.example.com:778?streamid=camera-\(team.id)") : nil
        return encode(CameraState(role: role, movedTo: role == .moved ? current?.deviceName : nil, epoch: current?.epoch ?? epoch,
                                  publishURL: url, onAir: onAir.map { .init(matchId: $0.id, title: $0.title) },
                                  next: next.map { .init(matchId: $0.id, title: $0.title, scheduledAt: $0.scheduledAt) },
                                  teamName: team.name, stream: stream, preview: nil, serverTime: Date()))
    }

    private func invitesJSON(_ teamId: String) -> [[String: Any]] {
        teamInvites.filter { $0.value.teamId == teamId }.sorted { $0.key < $1.key }.map { _, invite in
            ["id": invite.id, "teamId": invite.teamId, "email": invite.email ?? NSNull(), "createdAt": "2026-11-16T10:00:00.000Z",
             "expiresAt": "2099-01-01T00:00:00.000Z", "revokedAt": NSNull()]
        }
    }

    /// `/v1/teams/:teamId/matches/…`, after the membership check.
    private func memberMatchRoute(method: String, teamId: String, rest: [String], body: [String: Any]) -> (Int, Any) {
        let teamMatches = matches.filter { matchTeams[$0.key] == teamId }
        switch (method, rest) {
        case ("POST", []):
            creationBodies.append(body)
            let creation = try! JSONDecoder().decode(MatchCreation.self, from: JSONSerialization.data(withJSONObject: body))
            if let existing = matches[creation.id] {
                guard matchTeams[creation.id] == teamId else { return (409, ["error": "match_id_reused"]) }
                let credential = issueCredential(gameId: creation.id, deviceId: creation.deviceId, role: .score)
                return (201, ["snapshot": encode(existing.snapshot), "credential": encode(credential), "serverTime": now()])
            }
            let order = (self.teamMatches(teamId).map(\.order).max() ?? 0) + 1
            let snapshot = MatchSnapshot(id: creation.id, createdAt: now(), revision: 0, teams: creation.teams, rules: creation.rules,
                                         score: MatchScore(home: 0, away: 0, set: 1, homeSets: 0, awaySets: 0), completedSets: [],
                                         status: creation.start ? .active : .upcoming, endReason: nil, canUndo: false,
                                         scorer: MatchScorer(deviceId: creation.deviceId, epoch: 1),
                                         scorebugStyle: creation.scorebugStyle ?? .bar, scheduledAt: creation.scheduledAt, order: order,
                                         tournament: creation.tournament, court: creation.court,
                                         startedAt: creation.start ? creation.startedAt ?? Date() : nil)
            matches[creation.id] = Match(snapshot: snapshot)
            matchTeams[creation.id] = teamId
            defaultRules[teamId] = creation.rules
            if creation.start { setStream(teamId) { $0.onAir = creation.id } }
            let credential = issueCredential(gameId: creation.id, deviceId: creation.deviceId, role: .score)
            return (201, ["snapshot": encode(snapshot), "credential": encode(credential), "serverTime": now()])
        case ("PATCH", let p) where p.count == 1:
            guard var match = teamMatches[p[0]] else { return (404, ["error": "match_not_found"]) }
            guard match.snapshot.status == .upcoming else { return (409, ["error": "match_started"]) }
            let edit = try! JSONDecoder().decode(EditBody.self, from: JSONSerialization.data(withJSONObject: body))
            match.snapshot.teams = edit.teams; match.snapshot.rules = edit.rules
            match.snapshot.scheduledAt = edit.scheduledAt.flatMap { ISO8601DateFormatter.fractional.date(from: $0) }
            match.snapshot.tournament = edit.tournament; match.snapshot.court = edit.court
            match.snapshot.revision += 1
            matches[p[0]] = match
            return (200, ["snapshot": encode(match.snapshot), "serverTime": now()])
        case ("DELETE", let p) where p.count == 1:
            guard let match = teamMatches[p[0]] else { return (404, ["error": "match_not_found"]) }
            guard match.snapshot.status == .upcoming else { return (409, ["error": "match_started"]) }
            matches[p[0]] = nil; matchTeams[p[0]] = nil
            return (204, [:])
        case ("POST", let p) where p.count == 2 && p[1] == "join":
            guard let match = teamMatches[p[0]] else { return (404, ["error": "match_not_found"]) }
            let credential = issueCredential(gameId: p[0], deviceId: body["deviceId"] as? String ?? "", role: .score)
            return (200, ["snapshot": encode(match.snapshot), "credential": encode(credential), "serverTime": now()])
        case ("POST", let p) where p.count == 2 && p[1] == "invites":
            guard teamMatches[p[0]] != nil else { return (404, ["error": "match_not_found"]) }
            inviteCodes["K7P4QX"] = p[0]
            return (201, ["invite": ["id": "i1", "gameId": p[0], "createdAt": "t", "expiresAt": "t", "revokedAt": NSNull(), "redemptions": 0],
                          "code": "K7P-4QX", "link": "https://scorebug.live/join/K7P4QX", "expiresAt": "t"])
        default:
            return (404, ["error": "not_found"])
        }
    }

    private struct EditBody: Decodable {
        let teams: MatchTeams; let rules: MatchRules
        let scheduledAt: String?; let tournament: String?; let court: String?
    }

    /// The server's `execute`: the same checks in the same order, the scoring engine for the score.
    private func execute(_ command: MatchCommand) -> CommandOutcome {
        var match = matches[command.gameId]!
        if let receipt = match.receipts[command.commandId] { return receipt }
        var s = match.snapshot
        func reject(_ code: String) -> CommandOutcome {
            let outcome = CommandOutcome(commandId: command.commandId, accepted: false, error: code, snapshot: s)
            match.receipts[command.commandId] = outcome; matches[command.gameId] = match
            return outcome
        }
        let upcoming = s.status == .upcoming
        let seat = command.operation == .takeOver || (command.operation == .startMatch && upcoming)
        if match.scoring.status == .ended { return reject("match_ended") }
        // As the server: a command from more than 5 s in its future.
        let age = clock.timeIntervalSince(ISO8601DateFormatter.fractional.date(from: command.issuedAt) ?? .distantFuture)
        if age < -5 { return reject("clock_skew") }
        if command.expectedRevision != s.revision { return reject("revision_conflict") }
        if command.scorerEpoch != s.scorer.epoch || (!seat && command.deviceId != s.scorer.deviceId) { return reject("scorer_changed") }
        do {
            match.scoring = try ScoringEngine.apply(command.operation, to: match.scoring, rules: s.rules)
        } catch let refusal as ScoringError {
            return reject(refusal.code)
        } catch {
            return reject("invalid_request")
        }
        if seat { s.scorer = MatchScorer(deviceId: command.deviceId, epoch: s.scorer.epoch + 1) }
        // Stamped with when the command was issued, never in the future.
        let issuedAt = min(clock, ISO8601DateFormatter.fractional.date(from: command.issuedAt) ?? clock)
        let started = upcoming && command.operation != .takeOver
        if started { s.status = .active; s.startedAt = issuedAt }
        if match.scoring.status == .ended { s.status = .ended; s.endedAt = issuedAt }
        s.score = match.scoring.score
        s.completedSets = match.scoring.completedSets
        s.endReason = match.scoring.endReason
        s.revision += 1
        s.canUndo = s.status == .active && match.scoring.canUndo
        s.pendingSetEnd = s.status == .active ? ScoringEngine.pendingSetEnd(match.scoring, rules: s.rules) : nil
        match.snapshot = s
        let outcome = CommandOutcome(commandId: command.commandId, accepted: true, error: nil, snapshot: s)
        match.receipts[command.commandId] = outcome
        matches[command.gameId] = match
        if let teamId = matchTeams[command.gameId] {
            // The TeamObject's on-air rule.
            var onAir = streams[teamId]?.onAir
            let scoring = command.operation != .takeOver && command.operation != .startMatch
            if command.operation == .startMatch || started || (onAir == nil && scoring) { onAir = s.id }
            if s.status == .ended, onAir == s.id { onAir = nil }
            setStream(teamId) { $0.onAir = onAir }
        }
        return outcome
    }

    /// Another phone ends a match, at `endedAt` (earlier for an end made offline and synced now).
    func end(_ gameId: String, at endedAt: Date = Date()) {
        guard var match = matches[gameId], match.snapshot.status != .ended else { return }
        match.snapshot.status = .ended
        match.snapshot.endedAt = endedAt
        match.snapshot.canUndo = false
        match.snapshot.pendingSetEnd = nil
        match.snapshot.revision += 1
        match.scoring.status = .ended
        matches[gameId] = match
        if let teamId = matchTeams[gameId], streams[teamId]?.onAir == gameId { setStream(teamId) { $0.onAir = nil } }
    }
    /// A change that isn't the score, like going live.
    func bumpRevision(_ id: String) { matches[id]?.snapshot.revision += 1 }
    /// Jumps a match straight to a score (test setup only).
    func force(_ gameId: String, home: Int, away: Int, set: Int = 1, homeSets: Int = 0, awaySets: Int = 0) {
        guard var match = matches[gameId] else { return }
        match.snapshot.score = MatchScore(home: home, away: away, set: set, homeSets: homeSets, awaySets: awaySets)
        match.scoring.score = match.snapshot.score
        match.snapshot.revision += 1
        match.snapshot.pendingSetEnd = ScoringEngine.pendingSetEnd(match.scoring, rules: match.snapshot.rules)
        matches[gameId] = match
    }
}

extension ISO8601DateFormatter {
    static let fractional: ISO8601DateFormatter = {
        let formatter = ISO8601DateFormatter()
        formatter.formatOptions = [.withInternetDateTime, .withFractionalSeconds]
        return formatter
    }()
}
