import Foundation

// The team's schedule and its one all-day stream, mirroring packages/protocol/src/team-stream.ts.
// packages/protocol/fixtures/team-stream-v1.json holds both sides to the same wire shapes.

/// One stream per team, all day: off, starting (container coming up), live, or ending.
public enum StreamState: String, Codable, Equatable, Sendable {
    case off, starting, live, ending
    /// A state from a newer server: treat it as not live, and don't offer to start.
    case unknown

    public init(from decoder: Decoder) throws {
        self = Self(rawValue: try decoder.singleValueContainer().decode(String.self)) ?? .unknown
    }
}

/// How viewers are getting the stream; nil while the stream is off.
public struct StreamHealth: Codable, Equatable, Sendable {
    public enum Status: String, Codable, Equatable, Sendable {
        case good, fair, poor, offline
        /// A status from a newer server: show it neutrally, like offline.
        case unknown

        public init(from decoder: Decoder) throws {
            self = Self(rawValue: try decoder.singleValueContainer().decode(String.self)) ?? .unknown
        }
    }

    public var status: Status
    /// Nil also for a rung from a newer server (the ladder's rungs are the camera's own).
    public var rung: QualityLadder.Rung?
    /// Video the camera has sent but not had acknowledged, in milliseconds.
    public var backlogMs: Int?
    public var updatedAt: Date?

    public init(status: Status, rung: QualityLadder.Rung?, backlogMs: Int?, updatedAt: Date?) {
        self.status = status
        self.rung = rung
        self.backlogMs = backlogMs
        self.updatedAt = updatedAt
    }

    private enum CodingKeys: String, CodingKey { case status, rung, backlogMs, updatedAt }

    public init(from decoder: Decoder) throws {
        let container = try decoder.container(keyedBy: CodingKeys.self)
        status = try container.decode(Status.self, forKey: .status)
        rung = try container.decodeIfPresent(String.self, forKey: .rung).flatMap(QualityLadder.Rung.init(label:))
        backlogMs = try container.decodeIfPresent(Int.self, forKey: .backlogMs)
        updatedAt = try container.decodeServerDateIfPresent(forKey: .updatedAt)
    }

    public func encode(to encoder: Encoder) throws {
        var container = encoder.container(keyedBy: CodingKeys.self)
        try container.encode(status, forKey: .status)
        try container.encode(rung?.label, forKey: .rung)
        try container.encode(backlogMs, forKey: .backlogMs)
        try container.encodeServerDate(updatedAt, forKey: .updatedAt)
    }
}

/// The team's camera phone: the latest claim wins.
public struct TeamCamera: Codable, Equatable, Sendable {
    public var deviceId: String
    public var deviceName: String
    public var epoch: Int
    public var lastSeenAt: Date?

    public init(deviceId: String, deviceName: String, epoch: Int, lastSeenAt: Date?) {
        self.deviceId = deviceId
        self.deviceName = deviceName
        self.epoch = epoch
        self.lastSeenAt = lastSeenAt
    }

    private enum CodingKeys: String, CodingKey { case deviceId, deviceName, epoch, lastSeenAt }

    public init(from decoder: Decoder) throws {
        let container = try decoder.container(keyedBy: CodingKeys.self)
        deviceId = try container.decode(String.self, forKey: .deviceId)
        deviceName = try container.decode(String.self, forKey: .deviceName)
        epoch = try container.decode(Int.self, forKey: .epoch)
        lastSeenAt = try container.decodeServerDateIfPresent(forKey: .lastSeenAt)
    }

    public func encode(to encoder: Encoder) throws {
        var container = encoder.container(keyedBy: CodingKeys.self)
        try container.encode(deviceId, forKey: .deviceId)
        try container.encode(deviceName, forKey: .deviceName)
        try container.encode(epoch, forKey: .epoch)
        try container.encodeServerDate(lastSeenAt, forKey: .lastSeenAt)
    }
}

/// The team stream, on every schedule read, match read and stream route.
public struct TeamStreamView: Codable, Equatable, Sendable {
    public var id: String?
    public var state: StreamState
    public var startedAt: Date?
    /// The safety cap: the stream ends here unless an owner extends it.
    public var endsAt: Date?
    /// Within 30 minutes of `endsAt`: owners can extend.
    public var endingSoon: Bool
    public var onAirMatchId: String?
    public var nextMatchId: String?
    public var showCameraBetweenMatches: Bool
    public var camera: TeamCamera?
    public var health: StreamHealth?
    public var youtube: StreamYouTube?
    /// A still of the live picture, for a viewer's poster; nil when there is none.
    public var posterURL: URL?
    /// Output video profile for this stream (`720p30` or `1080p30`); nil on older servers or while off.
    public var videoProfile: StreamVideoProfile?

    public init(id: String?, state: StreamState, startedAt: Date?, endsAt: Date?, endingSoon: Bool,
                onAirMatchId: String?, nextMatchId: String?, showCameraBetweenMatches: Bool,
                camera: TeamCamera?, health: StreamHealth?, youtube: StreamYouTube?, posterURL: URL?,
                videoProfile: StreamVideoProfile? = nil) {
        self.id = id
        self.state = state
        self.startedAt = startedAt
        self.endsAt = endsAt
        self.endingSoon = endingSoon
        self.onAirMatchId = onAirMatchId
        self.nextMatchId = nextMatchId
        self.showCameraBetweenMatches = showCameraBetweenMatches
        self.camera = camera
        self.health = health
        self.youtube = youtube
        self.posterURL = posterURL
        self.videoProfile = videoProfile
    }

    public var isLive: Bool { state == .live }

    /// How long after its last heartbeat (every 2 s) a camera phone still counts as filming.
    public static let cameraFreshness: TimeInterval = 30

    /// Another phone sending the stream's video, which taking the camera would move (so the app
    /// asks first). Nil when the stream is off, when no phone has the camera or the one that has
    /// it hasn't been heard from lately, and when it's `deviceId` itself. `now` is the server's
    /// time of the read, like `lastSeenAt`.
    public func cameraInUse(otherThan deviceId: String, at now: Date) -> TeamCamera? {
        guard state == .starting || state == .live, let camera, camera.deviceId != deviceId,
              let seen = camera.lastSeenAt, now.timeIntervalSince(seen) <= Self.cameraFreshness else { return nil }
        return camera
    }

    private enum CodingKeys: String, CodingKey {
        case id, state, startedAt, endsAt, endingSoon, onAirMatchId, nextMatchId, showCameraBetweenMatches, camera, health, youtube, posterUrl, videoProfile
    }

    public init(from decoder: Decoder) throws {
        let container = try decoder.container(keyedBy: CodingKeys.self)
        id = try container.decodeIfPresent(String.self, forKey: .id)
        state = try container.decode(StreamState.self, forKey: .state)
        startedAt = try container.decodeServerDateIfPresent(forKey: .startedAt)
        endsAt = try container.decodeServerDateIfPresent(forKey: .endsAt)
        endingSoon = try container.decode(Bool.self, forKey: .endingSoon)
        onAirMatchId = try container.decodeIfPresent(String.self, forKey: .onAirMatchId)
        nextMatchId = try container.decodeIfPresent(String.self, forKey: .nextMatchId)
        showCameraBetweenMatches = try container.decode(Bool.self, forKey: .showCameraBetweenMatches)
        camera = try container.decodeIfPresent(TeamCamera.self, forKey: .camera)
        health = try container.decodeIfPresent(StreamHealth.self, forKey: .health)
        youtube = try container.decodeIfPresent(StreamYouTube.self, forKey: .youtube)
        posterURL = try container.decodeIfPresent(String.self, forKey: .posterUrl).flatMap(URL.init(string:))
        videoProfile = try container.decodeIfPresent(String.self, forKey: .videoProfile).flatMap(StreamVideoProfile.init(rawValue:))
    }

    public func encode(to encoder: Encoder) throws {
        var container = encoder.container(keyedBy: CodingKeys.self)
        try container.encode(id, forKey: .id)
        try container.encode(state, forKey: .state)
        try container.encodeServerDate(startedAt, forKey: .startedAt)
        try container.encodeServerDate(endsAt, forKey: .endsAt)
        try container.encode(endingSoon, forKey: .endingSoon)
        try container.encode(onAirMatchId, forKey: .onAirMatchId)
        try container.encode(nextMatchId, forKey: .nextMatchId)
        try container.encode(showCameraBetweenMatches, forKey: .showCameraBetweenMatches)
        try container.encode(camera, forKey: .camera)
        try container.encode(health, forKey: .health)
        try container.encode(youtube, forKey: .youtube)
        try container.encode(posterURL?.absoluteString, forKey: .posterUrl)
        try container.encodeIfPresent(videoProfile?.rawValue, forKey: .videoProfile)
    }
}

/// `GET /v1/teams/:teamId/schedule`: every match not ended, plus those that ended in the last 24 hours.
public struct ScheduleResponse: Codable, Equatable, Sendable {
    public var matches: [MatchSnapshot]
    public var stream: TeamStreamView
    /// The rules of the team's most recently created match; nil before its first.
    public var defaultRules: MatchRules?
    public var serverTime: Date
    /// The team's streaming plan; nil on older servers.
    public var plan: TeamPlanView?

    public init(matches: [MatchSnapshot], stream: TeamStreamView, defaultRules: MatchRules?, serverTime: Date,
                plan: TeamPlanView? = nil) {
        self.matches = matches
        self.stream = stream
        self.defaultRules = defaultRules
        self.serverTime = serverTime
        self.plan = plan
    }

    private enum CodingKeys: String, CodingKey { case matches, stream, defaultRules, serverTime, plan }

    public init(from decoder: Decoder) throws {
        let container = try decoder.container(keyedBy: CodingKeys.self)
        matches = try container.decode([MatchSnapshot].self, forKey: .matches)
        stream = try container.decode(TeamStreamView.self, forKey: .stream)
        defaultRules = try container.decodeIfPresent(MatchRules.self, forKey: .defaultRules)
        serverTime = try container.decodeServerDate(forKey: .serverTime)
        plan = try container.decodeIfPresent(TeamPlanView.self, forKey: .plan)
    }

    public func encode(to encoder: Encoder) throws {
        var container = encoder.container(keyedBy: CodingKeys.self)
        try container.encode(matches, forKey: .matches)
        try container.encode(stream, forKey: .stream)
        try container.encode(defaultRules, forKey: .defaultRules)
        try container.encodeServerDate(serverTime, forKey: .serverTime)
        try container.encodeIfPresent(plan, forKey: .plan)
    }
}

/// A start the server refused (409): `busy`, `stream_live`, `stream_unavailable`,
/// `container_unavailable`, `subscription_required`, `upgrade_required`, `stream_limit_reached`,
/// `team_limit_reached`, or a `youtube_*` code.
public struct StreamRefusal: Error, Equatable, Sendable {
    public let code: String
    public init(code: String) { self.code = code }

    public var requiresSubscription: Bool { code == "subscription_required" }
    public var requiresUpgrade: Bool { code == "upgrade_required" }
    public var isStreamLimitReached: Bool { code == "stream_limit_reached" }
    public var isTeamLimitReached: Bool { code == "team_limit_reached" }
}

// MARK: Camera

/// The camera phone's live stream health, sent with its heartbeats while it publishes. Packet
/// counters are cumulative for one publishing attempt (one SRT connection).
public struct StreamStatsReport: Codable, Equatable, Sendable {
    public var publishingAttemptId: UUID
    public var rung: QualityLadder.Rung
    public var thermal: QualityLadder.Thermal
    public var rttMs: Double
    public var sendRateMbps: Double
    /// Video sent but not yet acknowledged.
    public var senderBufferMs: Int
    public var sentPackets: Int64
    public var retransmittedPackets: Int64
    /// Video the phone gave up on: it reaches viewers damaged.
    public var droppedPackets: Int64
    /// Camera samples the hand-off queue dropped before the encoder.
    public var queueDropped: Int

    public init(publishingAttemptId: UUID, rung: QualityLadder.Rung, thermal: QualityLadder.Thermal, rttMs: Double,
                sendRateMbps: Double, senderBufferMs: Int, sentPackets: Int64, retransmittedPackets: Int64,
                droppedPackets: Int64, queueDropped: Int) {
        self.publishingAttemptId = publishingAttemptId; self.rung = rung; self.thermal = thermal
        self.rttMs = rttMs; self.sendRateMbps = sendRateMbps; self.senderBufferMs = senderBufferMs
        self.sentPackets = sentPackets; self.retransmittedPackets = retransmittedPackets
        self.droppedPackets = droppedPackets; self.queueDropped = queueDropped
    }

    private enum CodingKeys: String, CodingKey {
        case publishingAttemptId, rung, thermal, rttMs, sendRateMbps, senderBufferMs, sentPackets,
             retransmittedPackets, droppedPackets, queueDropped
    }

    public init(from decoder: Decoder) throws {
        let c = try decoder.container(keyedBy: CodingKeys.self)
        guard let attempt = UUID(uuidString: try c.decode(String.self, forKey: .publishingAttemptId)) else {
            throw DecodingError.dataCorruptedError(forKey: .publishingAttemptId, in: c, debugDescription: "Not a UUID")
        }
        guard let rung = QualityLadder.Rung(label: try c.decode(String.self, forKey: .rung)) else {
            throw DecodingError.dataCorruptedError(forKey: .rung, in: c, debugDescription: "Unknown rung")
        }
        guard let thermal = QualityLadder.Thermal(name: try c.decode(String.self, forKey: .thermal)) else {
            throw DecodingError.dataCorruptedError(forKey: .thermal, in: c, debugDescription: "Unknown thermal state")
        }
        self.init(publishingAttemptId: attempt, rung: rung, thermal: thermal,
                  rttMs: try c.decode(Double.self, forKey: .rttMs),
                  sendRateMbps: try c.decode(Double.self, forKey: .sendRateMbps),
                  senderBufferMs: try c.decode(Int.self, forKey: .senderBufferMs),
                  sentPackets: try c.decode(Int64.self, forKey: .sentPackets),
                  retransmittedPackets: try c.decode(Int64.self, forKey: .retransmittedPackets),
                  droppedPackets: try c.decode(Int64.self, forKey: .droppedPackets),
                  queueDropped: try c.decode(Int.self, forKey: .queueDropped))
    }

    public func encode(to encoder: Encoder) throws {
        var c = encoder.container(keyedBy: CodingKeys.self)
        try c.encode(publishingAttemptId.uuidString.lowercased(), forKey: .publishingAttemptId)
        try c.encode(rung.label, forKey: .rung)
        try c.encode(thermal.name, forKey: .thermal)
        // Non-finite readings (no sample yet) go out as 0: JSON has no NaN, and the server
        // rejects negatives.
        try c.encode(rttMs.isFinite ? max(0, rttMs) : 0, forKey: .rttMs)
        try c.encode(sendRateMbps.isFinite ? max(0, sendRateMbps) : 0, forKey: .sendRateMbps)
        try c.encode(max(0, senderBufferMs), forKey: .senderBufferMs)
        try c.encode(max(0, sentPackets), forKey: .sentPackets)
        try c.encode(max(0, retransmittedPackets), forKey: .retransmittedPackets)
        try c.encode(max(0, droppedPackets), forKey: .droppedPackets)
        try c.encode(max(0, queueDropped), forKey: .queueDropped)
    }
}

/// Sent every 2 s by the camera phone; `stats` only while it publishes.
public struct CameraHeartbeat: Codable, Equatable, Sendable {
    public var deviceId: String
    public var epoch: Int
    public var stats: StreamStatsReport?

    public init(deviceId: String, epoch: Int, stats: StreamStatsReport?) {
        self.deviceId = deviceId
        self.epoch = epoch
        self.stats = stats
    }

    // No stats means no key: the server schema is strict and refuses null.
    private enum CodingKeys: String, CodingKey { case deviceId, epoch, stats }
    public func encode(to encoder: Encoder) throws {
        var container = encoder.container(keyedBy: CodingKeys.self)
        try container.encode(deviceId, forKey: .deviceId)
        try container.encode(epoch, forKey: .epoch)
        try container.encodeIfPresent(stats, forKey: .stats)
    }
}

/// A team member is watching the camera preview: send a frame this many times a second (1 or 2).
public struct PreviewRequest: Codable, Equatable, Sendable {
    public let fps: Int
    public init(fps: Int) { self.fps = fps }
}

/// What the camera phone hears back from a claim or a heartbeat. The publish URL is a credential:
/// it never appears in a description.
public struct CameraState: Codable, Equatable, Sendable, CustomStringConvertible, CustomDebugStringConvertible, CustomReflectable {
    public enum Role: String, Codable, Equatable, Sendable {
        /// This phone is the team's camera.
        case camera
        /// Another phone took over; `movedTo` names it.
        case moved
        /// A role from a newer server: this phone is not the camera (never publish).
        case unknown

        public init(from decoder: Decoder) throws {
            self = Self(rawValue: try decoder.singleValueContainer().decode(String.self)) ?? .unknown
        }
    }

    public struct OnAir: Codable, Equatable, Sendable {
        public var matchId: String
        public var title: String
        public init(matchId: String, title: String) { self.matchId = matchId; self.title = title }
    }

    public struct Next: Codable, Equatable, Sendable {
        public var matchId: String
        public var title: String
        public var scheduledAt: Date?
        public init(matchId: String, title: String, scheduledAt: Date?) {
            self.matchId = matchId; self.title = title; self.scheduledAt = scheduledAt
        }

        private enum CodingKeys: String, CodingKey { case matchId, title, scheduledAt }
        public init(from decoder: Decoder) throws {
            let container = try decoder.container(keyedBy: CodingKeys.self)
            matchId = try container.decode(String.self, forKey: .matchId)
            title = try container.decode(String.self, forKey: .title)
            scheduledAt = try container.decodeServerDateIfPresent(forKey: .scheduledAt)
        }
        public func encode(to encoder: Encoder) throws {
            var container = encoder.container(keyedBy: CodingKeys.self)
            try container.encode(matchId, forKey: .matchId)
            try container.encode(title, forKey: .title)
            try container.encodeServerDate(scheduledAt, forKey: .scheduledAt)
        }
    }

    public var role: Role
    /// The phone that took over, when `role` is moved.
    public var movedTo: String?
    public var epoch: Int
    /// The camera input's SRT URL: only for the current camera while the stream is starting or
    /// live. Anything that isn't a valid SRT publish destination decodes as nil.
    public var publishURL: URL?
    public var onAir: OnAir?
    public var next: Next?
    public var teamName: String
    public var stream: TeamStreamView
    /// Set while a team member is watching the camera preview: upload frames at this rate.
    public var preview: PreviewRequest?
    public var serverTime: Date
    /// Maximum output height (`720` or `1080`) for this stream; nil on older servers.
    public var maxVideoHeight: Int?

    public init(role: Role, movedTo: String?, epoch: Int, publishURL: URL?, onAir: OnAir?, next: Next?,
                teamName: String, stream: TeamStreamView, preview: PreviewRequest?, serverTime: Date,
                maxVideoHeight: Int? = nil) {
        self.role = role; self.movedTo = movedTo; self.epoch = epoch; self.publishURL = publishURL
        self.onAir = onAir; self.next = next; self.teamName = teamName; self.stream = stream
        self.preview = preview; self.serverTime = serverTime; self.maxVideoHeight = maxVideoHeight
    }

    private enum CodingKeys: String, CodingKey {
        case role, movedTo, epoch, publishUrl, onAir, next, teamName, stream, preview, serverTime, maxVideoHeight
    }

    public init(from decoder: Decoder) throws {
        let container = try decoder.container(keyedBy: CodingKeys.self)
        role = try container.decode(Role.self, forKey: .role)
        movedTo = try container.decodeIfPresent(String.self, forKey: .movedTo)
        epoch = try container.decode(Int.self, forKey: .epoch)
        publishURL = try container.decodeIfPresent(String.self, forKey: .publishUrl).flatMap(Self.publishDestination)
        onAir = try container.decodeIfPresent(OnAir.self, forKey: .onAir)
        next = try container.decodeIfPresent(Next.self, forKey: .next)
        teamName = try container.decode(String.self, forKey: .teamName)
        stream = try container.decode(TeamStreamView.self, forKey: .stream)
        preview = try container.decodeIfPresent(PreviewRequest.self, forKey: .preview)
        serverTime = try container.decodeServerDate(forKey: .serverTime)
        maxVideoHeight = try container.decodeIfPresent(Int.self, forKey: .maxVideoHeight)
    }

    public func encode(to encoder: Encoder) throws {
        var container = encoder.container(keyedBy: CodingKeys.self)
        try container.encode(role, forKey: .role)
        try container.encode(movedTo, forKey: .movedTo)
        try container.encode(epoch, forKey: .epoch)
        try container.encode(publishURL?.absoluteString, forKey: .publishUrl)
        try container.encode(onAir, forKey: .onAir)
        try container.encode(next, forKey: .next)
        try container.encode(teamName, forKey: .teamName)
        try container.encode(stream, forKey: .stream)
        try container.encode(preview, forKey: .preview)
        try container.encodeServerDate(serverTime, forKey: .serverTime)
        try container.encodeIfPresent(maxVideoHeight, forKey: .maxVideoHeight)
    }

    /// An SRT URL with a host, a port, no user, password or fragment, and exactly one intact
    /// `streamid` (Cloudflare Stream's own; the server authenticates it).
    static func publishDestination(_ text: String) -> URL? {
        guard let components = URLComponents(string: text), components.scheme == "srt",
              let host = components.host, !host.isEmpty,
              let port = components.port, (1...65535).contains(port),
              components.user == nil, components.password == nil, components.fragment == nil,
              let streamIDs = components.queryItems?.filter({ $0.name == "streamid" }), streamIDs.count == 1,
              let streamID = streamIDs.first?.value, !streamID.isEmpty, streamID.count <= 512,
              streamID.unicodeScalars.allSatisfy({ $0.value > 0x20 && $0.value < 0x7F }) else { return nil }
        return components.url
    }

    public var description: String {
        "CameraState(role: \(role.rawValue), epoch: \(epoch), publishURL: \(publishURL == nil ? "nil" : "<redacted>"), "
            + "onAir: \(onAir?.matchId ?? "nil"), next: \(next?.matchId ?? "nil"), stream: \(stream.state.rawValue))"
    }
    public var debugDescription: String { description }
    public var customMirror: Mirror {
        Mirror(self, children: ["role": role, "movedTo": movedTo as Any, "epoch": epoch,
                                "publishURL": publishURL == nil ? "nil" : "<redacted>",
                                "onAir": onAir as Any, "next": next as Any, "teamName": teamName,
                                "stream": stream, "preview": preview as Any, "serverTime": serverTime,
                                "maxVideoHeight": maxVideoHeight as Any])
    }
}

// MARK: Scheduled match helpers

extension MatchSnapshot {
    /// A match's name everywhere it is shown: `<home> vs <away>`.
    public var title: String { "\(teams.home.name) vs \(teams.away.name)" }

    /// The match the stream shows next: the server's pick.
    public func isNext(in stream: TeamStreamView) -> Bool { stream.nextMatchId == id }

    public func isOnAir(in stream: TeamStreamView) -> Bool { stream.onAirMatchId == id }
}

// MARK: Wire names

extension QualityLadder.Rung {
    /// From the wire label, e.g. "720p".
    public init?(label: String) {
        guard let rung = Self.allCases.first(where: { $0.label == label }) else { return nil }
        self = rung
    }
}

extension QualityLadder.Thermal {
    var name: String {
        switch self { case .nominal: "nominal"; case .fair: "fair"; case .serious: "serious"; case .critical: "critical" }
    }

    init?(name: String) {
        switch name {
        case "nominal": self = .nominal
        case "fair": self = .fair
        case "serious": self = .serious
        case "critical": self = .critical
        default: return nil
        }
    }
}
