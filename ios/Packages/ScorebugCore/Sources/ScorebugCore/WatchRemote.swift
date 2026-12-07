import Foundation

/// Phone ↔ Watch messages. The Watch holds no server setup or credential: it mirrors
/// the paired iPhone's current match and sends scoring intents back, which the phone
/// runs through the match's operation log. Works for the filming phone and for
/// a phone that joined through an invite.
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
        public var title: String
        public var scoreLine: String
        public var confirmLabel: String
        public init(title: String, scoreLine: String, confirmLabel: String) {
            self.title = title; self.scoreLine = scoreLine; self.confirmLabel = confirmLabel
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

    /// Ordered by court side as filmed: `left` is the left half of the phone's picture.
    public struct State: Codable, Equatable, Sendable {
        public var version: Int
        public var matchId: String
        public var left: Team
        public var right: Team
        public var set: Int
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

        public init(matchId: String, left: Team, right: Team, set: Int, isLive: Bool, streamHealth: StreamHealth.Status?,
                    canScore: Bool, canUndo: Bool, ended: Bool, prompt: Prompt?, asksToSwap: Bool, busy: Bool, note: String?,
                    connection: Connection = .online, queuedCount: Int = 0, discarded: DiscardedSummary? = nil) {
            version = WatchRemote.version
            self.matchId = matchId; self.left = left; self.right = right; self.set = set; self.isLive = isLive
            self.streamHealth = streamHealth
            self.canScore = canScore; self.canUndo = canUndo; self.ended = ended; self.prompt = prompt
            self.asksToSwap = asksToSwap; self.busy = busy; self.note = note
            self.connection = connection; self.queuedCount = queuedCount; self.discarded = discarded
        }

        private enum CodingKeys: String, CodingKey {
            case version, matchId, left, right, set, isLive, streamHealth, canScore, canUndo, ended, prompt,
                 asksToSwap, busy, note, connection, queuedCount, discarded
        }

        public init(from decoder: Decoder) throws {
            let c = try decoder.container(keyedBy: CodingKeys.self)
            version = try c.decode(Int.self, forKey: .version)
            matchId = try c.decode(String.self, forKey: .matchId)
            left = try c.decode(Team.self, forKey: .left)
            right = try c.decode(Team.self, forKey: .right)
            set = try c.decode(Int.self, forKey: .set)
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
    }

    /// Nil `state` means the phone has no match open.
    public struct Envelope: Codable, Equatable, Sendable {
        public var state: State?
        public var sentAt: Double
        public init(state: State?, sentAt: Double) { self.state = state; self.sentAt = sentAt }
    }

    public enum Intent: Codable, Equatable, Sendable {
        case hello
        case point(TeamSlot)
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

        private enum CodingKeys: String, CodingKey { case type, team, swap }
        public init(from decoder: Decoder) throws {
            let c = try decoder.container(keyedBy: CodingKeys.self)
            switch try c.decode(String.self, forKey: .type) {
            case "hello": self = .hello
            case "point": self = .point(try c.decode(TeamSlot.self, forKey: .team))
            case "undo": self = .undo
            case "swapSides": self = .swapSides
            case "confirmSetEnd": self = .confirmSetEnd
            case "declineSetEnd": self = .declineSetEnd
            case "answerSwap": self = .answerSwap(try c.decode(Bool.self, forKey: .swap))
            case "endSet": self = .endSet
            case "endMatch": self = .endMatch
            case "watchCamera": self = .watchCamera
            case "acknowledgeDiscarded": self = .acknowledgeDiscarded
            default: throw DecodingError.dataCorruptedError(forKey: .type, in: c, debugDescription: "Unknown intent")
            }
        }
        public func encode(to encoder: Encoder) throws {
            var c = encoder.container(keyedBy: CodingKeys.self)
            switch self {
            case .hello: try c.encode("hello", forKey: .type)
            case .point(let team): try c.encode("point", forKey: .type); try c.encode(team, forKey: .team)
            case .undo: try c.encode("undo", forKey: .type)
            case .swapSides: try c.encode("swapSides", forKey: .type)
            case .confirmSetEnd: try c.encode("confirmSetEnd", forKey: .type)
            case .declineSetEnd: try c.encode("declineSetEnd", forKey: .type)
            case .answerSwap(let swap): try c.encode("answerSwap", forKey: .type); try c.encode(swap, forKey: .swap)
            case .endSet: try c.encode("endSet", forKey: .type)
            case .endMatch: try c.encode("endMatch", forKey: .type)
            case .watchCamera: try c.encode("watchCamera", forKey: .type)
            case .acknowledgeDiscarded: try c.encode("acknowledgeDiscarded", forKey: .type)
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
                  isLive: stream?.isLive ?? false, streamHealth: stream?.health?.status, canScore: canScore, canUndo: snapshot.canUndo && canScore,
                  ended: snapshot.status == .ended,
                  prompt: flow.prompt.map { WatchRemote.Prompt(title: $0.title, scoreLine: $0.scoreLine, confirmLabel: $0.confirmLabel) },
                  asksToSwap: flow.asksToSwap, busy: busy, note: note,
                  connection: connection, queuedCount: queuedCount, discarded: discarded)
    }
}
