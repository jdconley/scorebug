import Foundation

/// The full scoring state behind a match revision, including the undo history snapshots leave out.
public struct ScoringStateResponse: Codable, Equatable, Sendable {
    public var revision: Int
    public var scoring: ScoringState

    public init(revision: Int, scoring: ScoringState) {
        self.revision = revision
        self.scoring = scoring
    }
}

/// Fetches the scoring state so the scoring phone can undo offline.
public protocol ScoringStateClient: Sendable {
    func scoringState(credential: MatchCredential) async throws -> ScoringStateResponse
}

/// Gets this device's credential for the log's match: creates the match first when the log holds
/// a queued creation (offline "New match now"), else joins (join is idempotent per device).
public protocol MatchCredentialSource: Sendable {
    func credential(gameId: String, creating: MatchCreation?) async throws -> MatchCredential
}

/// The last server-confirmed match: its snapshot and the scoring state (with undo history) behind it.
public struct ConfirmedMatch: Codable, Equatable, Sendable {
    public var snapshot: MatchSnapshot
    public var scoring: ScoringState

    public init(snapshot: MatchSnapshot, scoring: ScoringState) {
        self.snapshot = snapshot
        self.scoring = scoring
    }
}

/// Queued operations the server would not take. Shown until acknowledged; never dropped silently.
public struct DiscardedOperations: Codable, Equatable, Sendable {
    public enum Reason: Codable, Equatable, Sendable {
        /// Another device holds the scorer seat.
        case scoredElsewhere
        case rejected(code: String)
    }

    public var reason: Reason
    public var operations: [MatchOperation]

    public init(reason: Reason, operations: [MatchOperation]) {
        self.reason = reason
        self.operations = operations
    }
}

/// The durable operation log for one match, device and endpoint. Holds no credential.
/// A base the server has not confirmed yet (seeded from a cached snapshot, or a queued creation)
/// is replaced by the server's answer to the first command.
public struct OperationLogRecord: Codable, Equatable, Sendable {
    public var endpointScope: String
    public var gameId: String
    public var deviceId: String
    /// Last server-confirmed state.
    public var base: ConfirmedMatch?
    /// In order; nothing past the first is sent until the first is confirmed.
    public var pending: [MatchCommand]
    /// Last known server clock minus the local clock, so offline `issuedAt` stays honest.
    public var serverOffset: TimeInterval?
    /// Shown until acknowledged.
    public var discarded: DiscardedOperations?
    /// A queued "New match now": sent before any command, dropped once the server has the match.
    public var creation: MatchCreation?

    public init(endpointScope: String, gameId: String, deviceId: String, base: ConfirmedMatch?,
                pending: [MatchCommand], serverOffset: TimeInterval?, discarded: DiscardedOperations?,
                creation: MatchCreation? = nil) {
        self.endpointScope = endpointScope
        self.gameId = gameId
        self.deviceId = deviceId
        self.base = base
        self.pending = pending
        self.serverOffset = serverOffset
        self.discarded = discarded
        self.creation = creation
    }
}

public enum Connection: Equatable, Sendable {
    /// The last exchange succeeded and nothing is waiting on the network.
    case online
    /// The last attempt failed in transport (`URLError`), or the server has not answered yet.
    case offline
    /// The server, response or storage failed in some other way. Queued commands are kept.
    case failing
}

public struct OperationLogState: Equatable, Sendable {
    /// The base with every pending command applied: what the scorer sees.
    public var match: MatchSnapshot?
    /// The scoring state behind `match`, with its undo history, so the app can apply a tap to what
    /// it shows (`LogProjection.advance`) before the log has it.
    public var scoring: ScoringState?
    /// Whether this device could submit `.undo` now: it is the projected scorer with history to undo.
    public var canUndo: Bool
    public var queued: Int
    public var connection: Connection
    public var discarded: DiscardedOperations?

    public init(match: MatchSnapshot?, scoring: ScoringState? = nil, canUndo: Bool, queued: Int, connection: Connection,
                discarded: DiscardedOperations?) {
        self.match = match
        self.scoring = scoring
        self.canUndo = canUndo
        self.queued = queued
        self.connection = connection
        self.discarded = discarded
    }
}

extension MatchClientError {
    /// The server's code when it refused the request for good, so the same request can never
    /// succeed: a 4xx other than 401 (a fresh credential may help), 408 and 429 (worth retrying).
    /// Transport failures and 5xx are nil: retry.
    var permanentRefusal: String? {
        switch self {
        case .forbidden: return "forbidden"
        case .http(let status, let code) where (400..<500).contains(status) && status != 408 && status != 429:
            return code ?? "http_\(status)"
        case .unauthorized, .http, .invalidResponse, .invalidIdentifier: return nil
        }
    }

    /// The server has no such match (deleted, or never made).
    var isMatchNotFound: Bool {
        if case .http(status: 404, code: "match_not_found") = self { return true }
        return false
    }
}

public enum OperationLogError: Error, Equatable, Sendable {
    /// The stored log belongs to another endpoint, account, match or device. It is never used.
    case scopeMismatch
    case storageFailure
}
