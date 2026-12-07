import Foundation

/// The part of the scoring state that undo restores.
public struct ScoringFrame: Codable, Equatable, Sendable {
    public var score: MatchScore
    public var completedSets: [MatchSetResult]

    public init(score: MatchScore, completedSets: [MatchSetResult]) {
        self.score = score
        self.completedSets = completedSets
    }
}

/// A match's scoring state, mirroring `ScoringState` in apps/control-plane/src/scoring.ts.
public struct ScoringState: Codable, Equatable, Sendable {
    public var score: MatchScore
    public var completedSets: [MatchSetResult]
    public var history: [ScoringFrame]
    public var status: MatchStatus
    public var endReason: String?

    public init(score: MatchScore, completedSets: [MatchSetResult], history: [ScoringFrame],
                status: MatchStatus, endReason: String?) {
        self.score = score
        self.completedSets = completedSets
        self.history = history
        self.status = status
        self.endReason = endReason
    }

    public static let initial = ScoringState(
        score: MatchScore(home: 0, away: 0, set: 1, homeSets: 0, awaySets: 0),
        completedSets: [], history: [], status: .active, endReason: nil)

    public var canUndo: Bool { status == .active && !history.isEmpty }
}

/// A rejected operation, with the same code the server returns.
public struct ScoringError: Error, Equatable, Sendable {
    public let code: String
    public init(code: String) { self.code = code }
}

/// A line-for-line port of apps/control-plane/src/scoring.ts so the phone can score offline.
/// The shared vectors in packages/protocol/test-vectors/scoring hold both engines to the same rules.
public enum ScoringEngine {
    public static func validate(_ rules: MatchRules) throws {
        func inRange(_ value: Int, _ min: Int, _ max: Int) -> Bool { value >= min && value <= max }
        if (rules.bestOf != 3 && rules.bestOf != 5)
            || !inRange(rules.pointsToWin, 1, 99)
            || !inRange(rules.decidingPointsToWin, 1, 99)
            || !inRange(rules.winBy, 1, 10)
            || rules.pointCap.map({ !inRange($0, max(rules.pointsToWin, rules.decidingPointsToWin), 199) }) ?? false {
            throw ScoringError(code: "invalid_rules")
        }
    }

    /// The side that has won the current set under the rules, or nil. Ignores whether the match is over.
    public static func setWinner(_ score: MatchScore, rules: MatchRules) -> MatchSide? {
        let home = score.home, away = score.away
        if home == away { return nil }
        let target = score.set == rules.bestOf ? rules.decidingPointsToWin : rules.pointsToWin
        let highest = max(home, away)
        let reachedCap = rules.pointCap.map { highest >= $0 } ?? false
        guard highest >= target && (abs(home - away) >= rules.winBy || reachedCap) else { return nil }
        return home > away ? .home : .away
    }

    /// Set point reached and waiting for the scorer to confirm `end_set`.
    public static func pendingSetEnd(_ state: ScoringState, rules: MatchRules) -> PendingSetEnd? {
        guard state.status == .active else { return nil }
        let setsToWin = setsToWin(rules)
        if state.score.homeSets >= setsToWin || state.score.awaySets >= setsToWin { return nil }
        return setWinner(state.score, rules: rules).map(PendingSetEnd.init(winner:))
    }

    public static func apply(_ operation: MatchOperation, to state: ScoringState, rules: MatchRules) throws -> ScoringState {
        if state.status == .ended { throw ScoringError(code: "match_ended") }
        // Take-over and start change the scorer and the air, not the score; the server never
        // validates rules for them.
        if operation == .takeOver || operation == .startMatch { return state }
        try validate(rules)

        var next = state
        switch operation {
        case .endMatch(let reason):
            let reason = jsTrimmed(reason)
            if reason.isEmpty { throw ScoringError(code: "invalid_end_reason") }
            next.status = .ended
            next.endReason = reason
            return next
        case .undo:
            guard let previous = state.history.last else { throw ScoringError(code: "nothing_to_undo") }
            next.score = previous.score
            next.completedSets = previous.completedSets
            next.history.removeLast()
            return next
        default:
            break
        }

        let setsToWin = setsToWin(rules)
        if state.score.homeSets >= setsToWin || state.score.awaySets >= setsToWin {
            throw ScoringError(code: "match_already_won")
        }

        switch operation {
        case .awardPoint(let side):
            switch side {
            case .home: next.score.home += 1
            case .away: next.score.away += 1
            }
            next.history.append(frame(of: state))
            return next
        case .endSet(let overrideWinner, let rawOverrideReason):
            let home = state.score.home, away = state.score.away, set = state.score.set
            if home == away { throw ScoringError(code: "tied_set") }
            let hasOverride = overrideWinner != nil || rawOverrideReason != nil
            let overrideReason = rawOverrideReason.map(jsTrimmed)
            if hasOverride && (overrideWinner == nil || overrideReason?.isEmpty != false) {
                throw ScoringError(code: "invalid_override")
            }

            let winner = overrideWinner ?? (home > away ? .home : .away)
            if !hasOverride && setWinner(state.score, rules: rules) == nil { throw ScoringError(code: "set_not_won") }

            var score = state.score
            score.homeSets += winner == .home ? 1 : 0
            score.awaySets += winner == .away ? 1 : 0
            if score.homeSets < setsToWin && score.awaySets < setsToWin {
                score.home = 0
                score.away = 0
                score.set += 1
            }
            next.score = score
            next.completedSets.append(MatchSetResult(set: set, home: home, away: away, winner: winner,
                                                     overrideReason: overrideReason))
            next.history.append(frame(of: state))
            return next
        case .endMatch, .undo, .takeOver, .startMatch:
            preconditionFailure("handled above")
        }
    }

    private static func setsToWin(_ rules: MatchRules) -> Int { (rules.bestOf + 1) / 2 }

    private static func frame(of state: ScoringState) -> ScoringFrame {
        ScoringFrame(score: state.score, completedSets: state.completedSets)
    }

    /// ECMAScript WhiteSpace and LineTerminator: exactly what `String.prototype.trim` strips.
    private static let jsWhitespace: Set<UInt32> = Set<UInt32>(0x09...0x0D)
        .union(0x2000...0x200A)
        .union([0x20, 0xA0, 0x1680, 0x2028, 0x2029, 0x202F, 0x205F, 0x3000, 0xFEFF])

    /// `String.prototype.trim`, so reasons trim identically on the phone and the server.
    static func jsTrimmed(_ text: String) -> String {
        let scalars = text.unicodeScalars
        guard let start = scalars.firstIndex(where: { !jsWhitespace.contains($0.value) }),
              let end = scalars.lastIndex(where: { !jsWhitespace.contains($0.value) })
        else { return "" }
        return String(scalars[start...end])
    }
}
