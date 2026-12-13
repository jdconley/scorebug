import Foundation

/// Phone ↔ Watch messages. The Watch holds no server setup or credential: it mirrors
/// the paired iPhone's current day (match, stream and schedule) and sends intents back,
/// which the phone runs through its own match day and operation logs. Works for the
/// filming phone and for a phone that joined through an invite.
public enum WatchRemote {
    public static let messageKey = "scorebug.remote.v1"
    public static let version = 1

    public struct Team: Codable, Equatable, Sendable {
        public var slot: TeamSlot
        public var shortName: String
        public var color: String
        public var points: Int
        public var sets: Int
        public init(slot: TeamSlot, shortName: String, color: String, points: Int, sets: Int) {
            self.slot = slot; self.shortName = shortName; self.color = color; self.points = points; self.sets = sets
        }
    }

    public struct Prompt: Codable, Equatable, Sendable {
        public var winner: TeamSlot
        public var set: Int
        public var winnerPoints: Int
        public var loserPoints: Int
        public var decidesMatch: Bool
        public var title: String
        public var scoreLine: String
        public var confirmLabel: String

        public init(title: String, scoreLine: String, confirmLabel: String,
                    winner: TeamSlot = .team1, set: Int = 1, winnerPoints: Int = 0, loserPoints: Int = 0,
                    decidesMatch: Bool = false) {
            self.winner = winner; self.set = set
            self.winnerPoints = winnerPoints; self.loserPoints = loserPoints
            self.decidesMatch = decidesMatch
            self.title = title; self.scoreLine = scoreLine; self.confirmLabel = confirmLabel
        }

        public init(_ prompt: SetPointPrompt) {
            self.init(title: prompt.title, scoreLine: prompt.scoreLine, confirmLabel: prompt.confirmLabel,
                      winner: prompt.winner, set: prompt.set,
                      winnerPoints: prompt.winnerPoints, loserPoints: prompt.loserPoints,
                      decidesMatch: prompt.decidesMatch)
        }

        private enum CodingKeys: String, CodingKey {
            case winner, set, winnerPoints, loserPoints, decidesMatch, title, scoreLine, confirmLabel
        }

        public init(from decoder: Decoder) throws {
            let c = try decoder.container(keyedBy: CodingKeys.self)
            title = try c.decode(String.self, forKey: .title)
            scoreLine = try c.decode(String.self, forKey: .scoreLine)
            confirmLabel = try c.decode(String.self, forKey: .confirmLabel)
            winner = try c.decodeIfPresent(TeamSlot.self, forKey: .winner) ?? .team1
            set = try c.decodeIfPresent(Int.self, forKey: .set) ?? 1
            winnerPoints = try c.decodeIfPresent(Int.self, forKey: .winnerPoints) ?? 0
            loserPoints = try c.decodeIfPresent(Int.self, forKey: .loserPoints) ?? 0
            decidesMatch = try c.decodeIfPresent(Bool.self, forKey: .decidesMatch) ?? false
        }
    }

    /// Sticky notice when queued offline operations were discarded by the server.
    public struct DiscardedSummary: Codable, Equatable, Sendable {
        public var title: String
        public var detail: String
        public var count: Int
        public var scoredElsewhere: Bool
        public init(title: String, detail: String, count: Int, scoredElsewhere: Bool) {
            self.title = title; self.detail = detail; self.count = count; self.scoredElsewhere = scoredElsewhere
        }
    }

    /// Team stream summary carried on the envelope so the Watch shows status and camera preview
    /// both during a match and between matches.
    public struct StreamInfo: Codable, Equatable, Sendable {
        public var state: StreamState
        public var health: StreamHealth.Status?
        public var rung: QualityLadder.Rung?
        public var backlogMs: Int?
        public var cameraName: String?
        /// True when the phone has a team open (camera frames can be requested); false for guest join codes.
        public var canWatchCamera: Bool

        public init(state: StreamState, health: StreamHealth.Status?, rung: QualityLadder.Rung?,
                    backlogMs: Int?, cameraName: String?, canWatchCamera: Bool) {
            self.state = state; self.health = health; self.rung = rung
            self.backlogMs = backlogMs; self.cameraName = cameraName; self.canWatchCamera = canWatchCamera
        }

        public init(stream: TeamStreamView?, canWatchCamera: Bool) {
            self.init(state: stream?.state ?? .off,
                      health: stream?.health?.status,
                      rung: stream?.health?.rung,
                      backlogMs: stream?.health?.backlogMs,
                      cameraName: stream?.camera?.deviceName,
                      canWatchCamera: canWatchCamera)
        }

        public var isLive: Bool { state == .live }

        private enum CodingKeys: String, CodingKey {
            case state, health, rung, backlogMs, cameraName, canWatchCamera
        }

        public init(from decoder: Decoder) throws {
            let c = try decoder.container(keyedBy: CodingKeys.self)
            state = try c.decode(StreamState.self, forKey: .state)
            health = try c.decodeIfPresent(StreamHealth.Status.self, forKey: .health)
            rung = try c.decodeIfPresent(String.self, forKey: .rung).flatMap(QualityLadder.Rung.init(label:))
            backlogMs = try c.decodeIfPresent(Int.self, forKey: .backlogMs)
            cameraName = try c.decodeIfPresent(String.self, forKey: .cameraName)
            canWatchCamera = try c.decodeIfPresent(Bool.self, forKey: .canWatchCamera) ?? true
        }

        public func encode(to encoder: Encoder) throws {
            var c = encoder.container(keyedBy: CodingKeys.self)
            try c.encode(state, forKey: .state)
            try c.encode(health, forKey: .health)
            try c.encode(rung?.label, forKey: .rung)
            try c.encode(backlogMs, forKey: .backlogMs)
            try c.encode(cameraName, forKey: .cameraName)
            try c.encode(canWatchCamera, forKey: .canWatchCamera)
        }
    }

    /// A non-ended match on today's schedule, shown in the Watch match picker.
    public struct MatchItem: Codable, Equatable, Sendable, Identifiable {
        public var id: String
        public var homeShortName: String
        public var homeColor: String
        public var awayShortName: String
        public var awayColor: String
        /// Scheduled start in seconds since 1970, or nil for untimed matches.
        public var scheduledAt: Double?
        public var court: String?
        public var status: MatchStatus
        public var isNext: Bool
        public var isOnAir: Bool
        public var set: Int?
        public var homeSets: Int?
        public var awaySets: Int?

        public init(id: String, homeShortName: String, homeColor: String, awayShortName: String, awayColor: String,
                    scheduledAt: Double?, court: String?, status: MatchStatus, isNext: Bool, isOnAir: Bool,
                    set: Int? = nil, homeSets: Int? = nil, awaySets: Int? = nil) {
            self.id = id
            self.homeShortName = homeShortName; self.homeColor = homeColor
            self.awayShortName = awayShortName; self.awayColor = awayColor
            self.scheduledAt = scheduledAt; self.court = court; self.status = status
            self.isNext = isNext; self.isOnAir = isOnAir
            self.set = set; self.homeSets = homeSets; self.awaySets = awaySets
        }

        public init(snapshot: MatchSnapshot, stream: TeamStreamView?, isNext: Bool? = nil) {
            let active = snapshot.status == .active
            self.init(id: snapshot.id,
                      homeShortName: snapshot.teams.home.shortName, homeColor: snapshot.teams.home.color,
                      awayShortName: snapshot.teams.away.shortName, awayColor: snapshot.teams.away.color,
                      scheduledAt: snapshot.scheduledAt?.timeIntervalSince1970,
                      court: snapshot.court,
                      status: snapshot.status,
                      isNext: isNext ?? (stream.map(snapshot.isNext) ?? false),
                      isOnAir: stream.map(snapshot.isOnAir) ?? false,
                      set: active ? snapshot.score.set : nil,
                      homeSets: active ? snapshot.score.homeSets : nil,
                      awaySets: active ? snapshot.score.awaySets : nil)
        }
    }

    /// Ordered by court side as filmed: `left` is the left half of the phone's picture.
    public struct State: Codable, Equatable, Sendable {
        public var version: Int
        public var matchId: String
        public var left: Team
        public var right: Team
        public var set: Int
        /// Sets needed to win the match (2 for best of 3, 3 for best of 5).
        public var setsToWin: Int
        /// The team stream is live.
        public var isLive: Bool
        /// How viewers are getting the stream; nil while it is off, or from a phone that predates it.
        public var streamHealth: StreamHealth.Status?
        public var canScore: Bool
        public var canUndo: Bool
        public var ended: Bool
        public var prompt: Prompt?
        public var asksToSwap: Bool
        public var busy: Bool
        public var note: String?
        /// How the phone's last exchange with the server went (`.online`, `.offline`, `.failing`).
        public var connection: Connection
        /// Scoring operations queued on the phone waiting to sync to the server.
        public var queuedCount: Int
        /// Sticky notice when queued offline operations were discarded by the server.
        public var discarded: DiscardedSummary?

        public init(matchId: String, left: Team, right: Team, set: Int, setsToWin: Int = 2, isLive: Bool,
                    streamHealth: StreamHealth.Status?, canScore: Bool, canUndo: Bool, ended: Bool,
                    prompt: Prompt?, asksToSwap: Bool, busy: Bool, note: String?,
                    connection: Connection = .online, queuedCount: Int = 0, discarded: DiscardedSummary? = nil) {
            version = WatchRemote.version
            self.matchId = matchId; self.left = left; self.right = right; self.set = set; self.setsToWin = setsToWin
            self.isLive = isLive; self.streamHealth = streamHealth
            self.canScore = canScore; self.canUndo = canUndo; self.ended = ended; self.prompt = prompt
            self.asksToSwap = asksToSwap; self.busy = busy; self.note = note
            self.connection = connection; self.queuedCount = queuedCount; self.discarded = discarded
        }

        private enum CodingKeys: String, CodingKey {
            case version, matchId, left, right, set, setsToWin, isLive, streamHealth, canScore, canUndo, ended,
                 prompt, asksToSwap, busy, note, connection, queuedCount, discarded
        }

        public init(from decoder: Decoder) throws {
            let c = try decoder.container(keyedBy: CodingKeys.self)
            version = try c.decode(Int.self, forKey: .version)
            matchId = try c.decode(String.self, forKey: .matchId)
            left = try c.decode(Team.self, forKey: .left)
            right = try c.decode(Team.self, forKey: .right)
            set = try c.decode(Int.self, forKey: .set)
            setsToWin = try c.decodeIfPresent(Int.self, forKey: .setsToWin) ?? 2
            isLive = try c.decode(Bool.self, forKey: .isLive)
            streamHealth = try c.decodeIfPresent(StreamHealth.Status.self, forKey: .streamHealth)
            canScore = try c.decode(Bool.self, forKey: .canScore)
            canUndo = try c.decode(Bool.self, forKey: .canUndo)
            ended = try c.decode(Bool.self, forKey: .ended)
            prompt = try c.decodeIfPresent(Prompt.self, forKey: .prompt)
            asksToSwap = try c.decode(Bool.self, forKey: .asksToSwap)
            busy = try c.decode(Bool.self, forKey: .busy)
            note = try c.decodeIfPresent(String.self, forKey: .note)
            connection = try c.decodeIfPresent(Connection.self, forKey: .connection) ?? .online
            queuedCount = try c.decodeIfPresent(Int.self, forKey: .queuedCount) ?? 0
            discarded = try c.decodeIfPresent(DiscardedSummary.self, forKey: .discarded)
        }

        /// "SET 3 · 1–1", sets shown left team first.
        public var header: String { "SET \(set) · \(left.sets)–\(right.sets)" }

        /// The team matching `slot` regardless of court layout.
        public func team(for slot: TeamSlot) -> Team { left.slot == slot ? left : right }
    }

    /// Comparable snapshot of everything the phone sends, excluding `sentAt` for deduplication.
    public struct Payload: Equatable, Sendable {
        public var state: State?
        public var stream: StreamInfo?
        public var matches: [MatchItem]
        public var hasDay: Bool

        public init(state: State?, stream: StreamInfo?, matches: [MatchItem], hasDay: Bool) {
            self.state = state; self.stream = stream; self.matches = matches; self.hasDay = hasDay
        }
    }

    /// Nil `state` means the phone has no active match open (between matches or idle).
    public struct Envelope: Codable, Equatable, Sendable {
        public var state: State?
        public var stream: StreamInfo?
        public var matches: [MatchItem]
        /// True while the iPhone has Scorer or Camera open (even when no matches remain today).
        public var hasDay: Bool
        public var sentAt: Double
        /// Only set on the direct reply to a held point. Older phones ignore that intent.
        public var heldPointAccepted: Bool?

        public init(state: State?, stream: StreamInfo? = nil, matches: [MatchItem] = [],
                    hasDay: Bool? = nil, sentAt: Double) {
            self.state = state
            self.stream = stream
            self.matches = matches
            self.hasDay = hasDay ?? (state != nil || stream != nil || !matches.isEmpty)
            self.sentAt = sentAt
        }

        public var payload: Payload {
            Payload(state: state, stream: stream, matches: matches, hasDay: hasDay)
        }

        private enum CodingKeys: String, CodingKey { case state, stream, matches, hasDay, sentAt, heldPointAccepted }

        public init(from decoder: Decoder) throws {
            let c = try decoder.container(keyedBy: CodingKeys.self)
            state = try c.decodeIfPresent(State.self, forKey: .state)
            stream = try c.decodeIfPresent(StreamInfo.self, forKey: .stream)
            matches = try c.decodeIfPresent([MatchItem].self, forKey: .matches) ?? []
            hasDay = try c.decodeIfPresent(Bool.self, forKey: .hasDay) ?? (state != nil || stream != nil || !matches.isEmpty)
            sentAt = try c.decode(Double.self, forKey: .sentAt)
            heldPointAccepted = try c.decodeIfPresent(Bool.self, forKey: .heldPointAccepted)
        }
    }

    /// A point tapped while the Watch was waking up. Check the displayed score on the
    /// phone at the instant of scoring, even if a match changed while the tap was in transit.
    public struct HeldPoint: Codable, Equatable, Sendable {
        public let team: TeamSlot
        private let matchId: String
        private let set: Int
        private let left: TeamSlot
        private let leftPoints: Int
        private let rightPoints: Int

        public init(team: TeamSlot, score: State) {
            self.team = team
            matchId = score.matchId
            set = score.set
            left = score.left.slot
            leftPoints = score.left.points
            rightPoints = score.right.points
        }

        public func matches(_ current: State?) -> Bool {
            guard let current, current.canScore, !current.ended,
                  current.prompt == nil, !current.asksToSwap else { return false }
            return current.matchId == matchId && current.set == set && current.left.slot == left
                && current.left.points == leftPoints && current.right.points == rightPoints
        }
    }

    public enum Intent: Codable, Equatable, Sendable {
        case hello
        case point(TeamSlot)
        case heldPoint(HeldPoint)
        case undo
        case swapSides
        case confirmSetEnd
        case declineSetEnd
        case answerSwap(Bool)
        /// End the set now: the team ahead wins it, even short of the target score.
        case endSet
        case endMatch
        /// The Watch is showing the camera: the phone sends frames until it hears otherwise.
        case watchCamera
        /// Dismisses the sticky offline-discard notice on the phone.
        case acknowledgeDiscarded
        /// Select and start an upcoming match (or select an already-active match) from the Watch picker.
        case startMatch(String)
        /// Claim scoring from another device holding the scorer seat.
        case takeOver

        private enum CodingKeys: String, CodingKey { case type, team, swap, matchId, point }
        public init(from decoder: Decoder) throws {
            let c = try decoder.container(keyedBy: CodingKeys.self)
            switch try c.decode(String.self, forKey: .type) {
            case "hello": self = .hello
            case "point": self = .point(try c.decode(TeamSlot.self, forKey: .team))
            case "heldPoint": self = .heldPoint(try c.decode(HeldPoint.self, forKey: .point))
            case "undo": self = .undo
            case "swapSides": self = .swapSides
            case "confirmSetEnd": self = .confirmSetEnd
            case "declineSetEnd": self = .declineSetEnd
            case "answerSwap": self = .answerSwap(try c.decode(Bool.self, forKey: .swap))
            case "endSet": self = .endSet
            case "endMatch": self = .endMatch
            case "watchCamera": self = .watchCamera
            case "acknowledgeDiscarded": self = .acknowledgeDiscarded
            case "startMatch": self = .startMatch(try c.decode(String.self, forKey: .matchId))
            case "takeOver": self = .takeOver
            default: throw DecodingError.dataCorruptedError(forKey: .type, in: c, debugDescription: "Unknown intent")
            }
        }
        public func encode(to encoder: Encoder) throws {
            var c = encoder.container(keyedBy: CodingKeys.self)
            switch self {
            case .hello: try c.encode("hello", forKey: .type)
            case .point(let team): try c.encode("point", forKey: .type); try c.encode(team, forKey: .team)
            case .heldPoint(let point): try c.encode("heldPoint", forKey: .type); try c.encode(point, forKey: .point)
            case .undo: try c.encode("undo", forKey: .type)
            case .swapSides: try c.encode("swapSides", forKey: .type)
            case .confirmSetEnd: try c.encode("confirmSetEnd", forKey: .type)
            case .declineSetEnd: try c.encode("declineSetEnd", forKey: .type)
            case .answerSwap(let swap): try c.encode("answerSwap", forKey: .type); try c.encode(swap, forKey: .swap)
            case .endSet: try c.encode("endSet", forKey: .type)
            case .endMatch: try c.encode("endMatch", forKey: .type)
            case .watchCamera: try c.encode("watchCamera", forKey: .type)
            case .acknowledgeDiscarded: try c.encode("acknowledgeDiscarded", forKey: .type)
            case .startMatch(let matchId): try c.encode("startMatch", forKey: .type); try c.encode(matchId, forKey: .matchId)
            case .takeOver: try c.encode("takeOver", forKey: .type)
            }
        }
    }

    // WatchConnectivity dictionaries carry one Data value under `messageKey`.
    public static func message<T: Encodable>(_ value: T) throws -> [String: Any] {
        [messageKey: try JSONEncoder().encode(value)]
    }

    public static func decode<T: Decodable>(_ type: T.Type, from message: [String: Any]) -> T? {
        guard let data = message[messageKey] as? Data, data.count <= 64 * 1024 else { return nil }
        return try? JSONDecoder().decode(type, from: data)
    }
}

extension WatchRemote {
    /// The most JPEG bytes one frame message carries (WatchConnectivity messages are small).
    public static let maxFrameBytes = 60_000
    static let frameKey = "frame"
    static let frameAtKey = "frameAt"

    /// A camera frame for the Watch: nil when the JPEG is too big to send.
    public static func frameMessage(jpeg: Data, capturedAt: Date) -> [String: Any]? {
        guard jpeg.count <= maxFrameBytes else { return nil }
        return [frameKey: jpeg, frameAtKey: capturedAt.timeIntervalSince1970]
    }

    public static func decodeFrame(_ message: [String: Any]) -> (jpeg: Data, capturedAt: Date)? {
        guard let jpeg = message[frameKey] as? Data, jpeg.count <= maxFrameBytes,
              let at = message[frameAtKey] as? Double else { return nil }
        return (jpeg, Date(timeIntervalSince1970: at))
    }
}

extension WatchRemote.State {
    /// Builds the mirror from what the phone shows; the team stream gives live and health.
    public init(snapshot: MatchSnapshot, layout: CourtLayout, flow: SetPointFlow, stream: TeamStreamView?, canScore: Bool,
                busy: Bool, note: String?, connection: Connection = .online, queuedCount: Int = 0,
                discarded: WatchRemote.DiscardedSummary? = nil) {
        func team(_ side: CourtSide) -> WatchRemote.Team {
            let slot = layout.team(on: side)
            let info = snapshot.teams[slot]
            return WatchRemote.Team(slot: slot, shortName: info.shortName, color: info.color,
                                    points: snapshot.score.points(slot), sets: snapshot.score.sets(slot))
        }
        self.init(matchId: snapshot.id, left: team(.left), right: team(.right), set: snapshot.score.set,
                  setsToWin: (snapshot.rules.bestOf + 1) / 2,
                  isLive: stream?.isLive ?? false, streamHealth: stream?.health?.status, canScore: canScore,
                  canUndo: snapshot.canUndo && canScore,
                  ended: snapshot.status == .ended,
                  prompt: flow.prompt.map(WatchRemote.Prompt.init),
                  asksToSwap: flow.asksToSwap, busy: busy, note: note,
                  connection: connection, queuedCount: queuedCount, discarded: discarded)
    }
}
