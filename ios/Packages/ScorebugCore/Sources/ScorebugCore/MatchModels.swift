import Foundation

// Wire dates remain ISO-8601 strings, preserving fractional seconds across clients.
public enum MatchSide: String, Codable, Equatable, Sendable {
    case home, away
}

/// Upcoming until started (`start_match` or its first point), ended when scoring ends.
public enum MatchStatus: String, Codable, Equatable, Sendable {
    case upcoming, active, ended
    /// A status from a newer server: show the match read-only; it is never scored.
    case unknown

    public init(from decoder: Decoder) throws {
        self = Self(rawValue: try decoder.singleValueContainer().decode(String.self)) ?? .unknown
    }
}

/// A match credential only ever scores; the camera works from the member session.
public enum MatchRole: String, Codable, Equatable, Sendable {
    case score
}

public struct MatchTeam: Codable, Equatable, Sendable {
    public var name: String
    public var shortName: String
    public var color: String

    public init(name: String, shortName: String, color: String) {
        self.name = name
        self.shortName = shortName
        self.color = color
    }
}

public struct MatchTeams: Codable, Equatable, Sendable {
    public var home: MatchTeam
    public var away: MatchTeam

    public init(home: MatchTeam, away: MatchTeam) {
        self.home = home
        self.away = away
    }
}

public struct MatchScore: Codable, Equatable, Sendable {
    public var home: Int
    public var away: Int
    public var set: Int
    public var homeSets: Int
    public var awaySets: Int

    public init(home: Int, away: Int, set: Int, homeSets: Int, awaySets: Int) {
        self.home = home
        self.away = away
        self.set = set
        self.homeSets = homeSets
        self.awaySets = awaySets
    }
}

public struct MatchRules: Codable, Equatable, Sendable {
    public var bestOf: Int
    public var pointsToWin: Int
    public var decidingPointsToWin: Int
    public var winBy: Int
    public var pointCap: Int?

    public init(bestOf: Int, pointsToWin: Int, decidingPointsToWin: Int, winBy: Int, pointCap: Int?) {
        self.bestOf = bestOf
        self.pointsToWin = pointsToWin
        self.decidingPointsToWin = decidingPointsToWin
        self.winBy = winBy
        self.pointCap = pointCap
    }

    private enum CodingKeys: String, CodingKey {
        case bestOf, pointsToWin, decidingPointsToWin, winBy, pointCap
    }

    public func encode(to encoder: Encoder) throws {
        var container = encoder.container(keyedBy: CodingKeys.self)
        try container.encode(bestOf, forKey: .bestOf)
        try container.encode(pointsToWin, forKey: .pointsToWin)
        try container.encode(decidingPointsToWin, forKey: .decidingPointsToWin)
        try container.encode(winBy, forKey: .winBy)
        try container.encode(pointCap, forKey: .pointCap)
    }
}

public struct MatchSetResult: Codable, Equatable, Sendable {
    public var set: Int
    public var home: Int
    public var away: Int
    public var winner: MatchSide
    public var overrideReason: String?

    public init(set: Int, home: Int, away: Int, winner: MatchSide, overrideReason: String?) {
        self.set = set
        self.home = home
        self.away = away
        self.winner = winner
        self.overrideReason = overrideReason
    }

    private enum CodingKeys: String, CodingKey {
        case set, home, away, winner, overrideReason
    }

    public func encode(to encoder: Encoder) throws {
        var container = encoder.container(keyedBy: CodingKeys.self)
        try container.encode(set, forKey: .set)
        try container.encode(home, forKey: .home)
        try container.encode(away, forKey: .away)
        try container.encode(winner, forKey: .winner)
        try container.encode(overrideReason, forKey: .overrideReason)
    }
}

public struct MatchScorer: Codable, Equatable, Sendable {
    public var deviceId: String
    public var epoch: Int

    public init(deviceId: String, epoch: Int) {
        self.deviceId = deviceId
        self.epoch = epoch
    }
}

/// Broadcast graphic drawn by the worker. `bar` is the server default.
public enum ScorebugStyle: String, Codable, Equatable, Sendable, CaseIterable {
    case bar, lowerThird, setCard

    /// A style from a newer server reads as `bar`, the server default (no extra case, so pickers
    /// offer only the styles this build can draw).
    public init(from decoder: Decoder) throws {
        self = Self(rawValue: try decoder.singleValueContainer().decode(String.self)) ?? .bar
    }
}

/// Set point reached under the match rules; the scorer confirms with `end_set`.
public struct PendingSetEnd: Codable, Equatable, Sendable {
    public var winner: MatchSide
    public init(winner: MatchSide) { self.winner = winner }
}

public struct MatchSnapshot: Codable, Equatable, Sendable {
    public var id: String
    public var createdAt: String
    public var revision: Int
    public var teams: MatchTeams
    public var rules: MatchRules
    public var score: MatchScore
    public var completedSets: [MatchSetResult]
    public var status: MatchStatus
    public var endReason: String?
    public var canUndo: Bool
    public var scorer: MatchScorer
    public var scorebugStyle: ScorebugStyle
    public var pendingSetEnd: PendingSetEnd?
    public var scheduledAt: Date?
    /// Position on the team's schedule; timed matches still sort by time first.
    public var order: Int
    public var tournament: String?
    public var court: String?
    public var startedAt: Date?
    public var endedAt: Date?

    public init(id: String, createdAt: String, revision: Int, teams: MatchTeams, rules: MatchRules, score: MatchScore,
                completedSets: [MatchSetResult], status: MatchStatus, endReason: String?, canUndo: Bool,
                scorer: MatchScorer, scorebugStyle: ScorebugStyle = .bar, pendingSetEnd: PendingSetEnd? = nil,
                scheduledAt: Date? = nil, order: Int = 0, tournament: String? = nil, court: String? = nil,
                startedAt: Date? = nil, endedAt: Date? = nil) {
        self.id = id
        self.createdAt = createdAt
        self.revision = revision
        self.teams = teams
        self.rules = rules
        self.score = score
        self.completedSets = completedSets
        self.status = status
        self.endReason = endReason
        self.canUndo = canUndo
        self.scorer = scorer
        self.scorebugStyle = scorebugStyle
        self.pendingSetEnd = pendingSetEnd
        self.scheduledAt = scheduledAt
        self.order = order
        self.tournament = tournament
        self.court = court
        self.startedAt = startedAt
        self.endedAt = endedAt
    }

    private enum CodingKeys: String, CodingKey {
        case id, createdAt, revision, teams, rules, score, completedSets, status, endReason, canUndo, scorer
        case scorebugStyle, pendingSetEnd, scheduledAt, order, tournament, court, startedAt, endedAt
    }

    public init(from decoder: Decoder) throws {
        let container = try decoder.container(keyedBy: CodingKeys.self)
        id = try container.decode(String.self, forKey: .id)
        createdAt = try container.decode(String.self, forKey: .createdAt)
        revision = try container.decode(Int.self, forKey: .revision)
        teams = try container.decode(MatchTeams.self, forKey: .teams)
        rules = try container.decode(MatchRules.self, forKey: .rules)
        score = try container.decode(MatchScore.self, forKey: .score)
        completedSets = try container.decode([MatchSetResult].self, forKey: .completedSets)
        status = try container.decode(MatchStatus.self, forKey: .status)
        endReason = try container.decodeIfPresent(String.self, forKey: .endReason)
        canUndo = try container.decode(Bool.self, forKey: .canUndo)
        scorer = try container.decode(MatchScorer.self, forKey: .scorer)
        scorebugStyle = try container.decode(ScorebugStyle.self, forKey: .scorebugStyle)
        pendingSetEnd = try container.decodeIfPresent(PendingSetEnd.self, forKey: .pendingSetEnd)
        scheduledAt = try container.decodeServerDateIfPresent(forKey: .scheduledAt)
        order = try container.decode(Int.self, forKey: .order)
        tournament = try container.decodeIfPresent(String.self, forKey: .tournament)
        court = try container.decodeIfPresent(String.self, forKey: .court)
        startedAt = try container.decodeServerDateIfPresent(forKey: .startedAt)
        endedAt = try container.decodeServerDateIfPresent(forKey: .endedAt)
    }

    public func encode(to encoder: Encoder) throws {
        var container = encoder.container(keyedBy: CodingKeys.self)
        try container.encode(id, forKey: .id)
        try container.encode(createdAt, forKey: .createdAt)
        try container.encode(revision, forKey: .revision)
        try container.encode(teams, forKey: .teams)
        try container.encode(rules, forKey: .rules)
        try container.encode(score, forKey: .score)
        try container.encode(completedSets, forKey: .completedSets)
        try container.encode(status, forKey: .status)
        try container.encode(endReason, forKey: .endReason)
        try container.encode(canUndo, forKey: .canUndo)
        try container.encode(scorer, forKey: .scorer)
        try container.encode(scorebugStyle, forKey: .scorebugStyle)
        try container.encode(pendingSetEnd, forKey: .pendingSetEnd)
        try container.encodeServerDate(scheduledAt, forKey: .scheduledAt)
        try container.encode(order, forKey: .order)
        try container.encode(tournament, forKey: .tournament)
        try container.encode(court, forKey: .court)
        try container.encodeServerDate(startedAt, forKey: .startedAt)
        try container.encodeServerDate(endedAt, forKey: .endedAt)
    }
}

public struct MatchCredential: Codable, Equatable, Sendable {
    public var gameId: String
    public var deviceId: String
    public var role: MatchRole
    public var token: String

    public init(gameId: String, deviceId: String, role: MatchRole, token: String) {
        self.gameId = gameId
        self.deviceId = deviceId
        self.role = role
        self.token = token
    }
}

public struct MatchCommand: Codable, Equatable, Sendable {
    public var commandId: String
    public var gameId: String
    public var deviceId: String
    public var expectedRevision: Int
    public var scorerEpoch: Int
    public var issuedAt: String
    public var operation: MatchOperation

    public init(commandId: String, gameId: String, deviceId: String, expectedRevision: Int, scorerEpoch: Int, issuedAt: String, operation: MatchOperation) {
        self.commandId = commandId
        self.gameId = gameId
        self.deviceId = deviceId
        self.expectedRevision = expectedRevision
        self.scorerEpoch = scorerEpoch
        self.issuedAt = issuedAt
        self.operation = operation
    }
}

public struct CommandOutcome: Codable, Equatable, Sendable {
    public var commandId: String
    public var accepted: Bool
    public var error: String?
    public var snapshot: MatchSnapshot

    public init(commandId: String, accepted: Bool, error: String?, snapshot: MatchSnapshot) {
        self.commandId = commandId
        self.accepted = accepted
        self.error = error
        self.snapshot = snapshot
    }

    private enum CodingKeys: String, CodingKey {
        case commandId, accepted, error, snapshot
    }

    public func encode(to encoder: Encoder) throws {
        var container = encoder.container(keyedBy: CodingKeys.self)
        try container.encode(commandId, forKey: .commandId)
        try container.encode(accepted, forKey: .accepted)
        try container.encode(error, forKey: .error)
        try container.encode(snapshot, forKey: .snapshot)
    }
}

public struct MatchCreation: Codable, Equatable, Sendable {
    public var id: String
    public var deviceId: String
    public var teams: MatchTeams
    public var rules: MatchRules
    public var scorebugStyle: ScorebugStyle?
    /// Start it now (this device scores it) rather than add it to the schedule as upcoming.
    public var start: Bool
    /// When a match created offline really started (only with `start`); the server clamps it to the last 14 hours.
    public var startedAt: Date?
    public var scheduledAt: Date?
    public var tournament: String?
    public var court: String?

    public init(id: String, deviceId: String, teams: MatchTeams, rules: MatchRules, scorebugStyle: ScorebugStyle? = nil,
                start: Bool, startedAt: Date? = nil, scheduledAt: Date? = nil, tournament: String? = nil, court: String? = nil) {
        self.id = id
        self.deviceId = deviceId
        self.teams = teams
        self.rules = rules
        self.scorebugStyle = scorebugStyle
        self.start = start
        self.startedAt = startedAt
        self.scheduledAt = scheduledAt
        self.tournament = tournament
        self.court = court
    }

    // Optional fields are omitted, never sent as null: the server schema is strict.
    private enum CodingKeys: String, CodingKey { case id, deviceId, teams, rules, scorebugStyle, start, startedAt, scheduledAt, tournament, court }

    public init(from decoder: Decoder) throws {
        let container = try decoder.container(keyedBy: CodingKeys.self)
        id = try container.decode(String.self, forKey: .id)
        deviceId = try container.decode(String.self, forKey: .deviceId)
        teams = try container.decode(MatchTeams.self, forKey: .teams)
        rules = try container.decode(MatchRules.self, forKey: .rules)
        scorebugStyle = try container.decodeIfPresent(ScorebugStyle.self, forKey: .scorebugStyle)
        start = try container.decode(Bool.self, forKey: .start)
        startedAt = try container.decodeServerDateIfPresent(forKey: .startedAt)
        scheduledAt = try container.decodeServerDateIfPresent(forKey: .scheduledAt)
        tournament = try container.decodeIfPresent(String.self, forKey: .tournament)
        court = try container.decodeIfPresent(String.self, forKey: .court)
    }

    public func encode(to encoder: Encoder) throws {
        var container = encoder.container(keyedBy: CodingKeys.self)
        try container.encode(id, forKey: .id)
        try container.encode(deviceId, forKey: .deviceId)
        try container.encode(teams, forKey: .teams)
        try container.encode(rules, forKey: .rules)
        try container.encodeIfPresent(scorebugStyle, forKey: .scorebugStyle)
        try container.encode(start, forKey: .start)
        if let startedAt { try container.encodeServerDate(startedAt, forKey: .startedAt) }
        if let scheduledAt { try container.encodeServerDate(scheduledAt, forKey: .scheduledAt) }
        try container.encodeIfPresent(tournament, forKey: .tournament)
        try container.encodeIfPresent(court, forKey: .court)
    }
}

/// `PATCH /v1/teams/:teamId/matches/:id`, only while the match is upcoming (409 `match_started`
/// otherwise). It replaces every editable field: a nil detail clears it.
public struct MatchEdit: Encodable, Equatable, Sendable {
    public var teams: MatchTeams
    public var rules: MatchRules
    public var scheduledAt: Date?
    public var tournament: String?
    public var court: String?

    public init(teams: MatchTeams, rules: MatchRules, scheduledAt: Date?, tournament: String?, court: String?) {
        self.teams = teams
        self.rules = rules
        self.scheduledAt = scheduledAt
        self.tournament = tournament
        self.court = court
    }

    private enum CodingKeys: String, CodingKey { case teams, rules, scheduledAt, tournament, court }

    public func encode(to encoder: Encoder) throws {
        var container = encoder.container(keyedBy: CodingKeys.self)
        try container.encode(teams, forKey: .teams)
        try container.encode(rules, forKey: .rules)
        try container.encodeServerDate(scheduledAt, forKey: .scheduledAt)
        try container.encode(tournament, forKey: .tournament)
        try container.encode(court, forKey: .court)
    }
}

public struct MatchSessionResponse: Codable, Equatable, Sendable {
    public var snapshot: MatchSnapshot
    public var credential: MatchCredential
    public var serverTime: String

    public init(snapshot: MatchSnapshot, credential: MatchCredential, serverTime: String) {
        self.snapshot = snapshot
        self.credential = credential
        self.serverTime = serverTime
    }
}

public struct MatchSnapshotResponse: Codable, Equatable, Sendable {
    public var snapshot: MatchSnapshot
    /// The team stream as it stands.
    public var stream: TeamStreamView?
    public var serverTime: String

    public init(snapshot: MatchSnapshot, stream: TeamStreamView? = nil, serverTime: String) {
        self.snapshot = snapshot
        self.stream = stream
        self.serverTime = serverTime
    }
}
