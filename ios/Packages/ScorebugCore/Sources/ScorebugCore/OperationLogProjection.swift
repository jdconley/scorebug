import Foundation

/// The operation log's model of the server: what a match looks like after an operation, as
/// `execute` in apps/control-plane/src/matches-store.ts applies it, and the bases the log starts
/// from before the server has answered.
public enum LogProjection {
    /// `match` after `operation` from `deviceId` issued at `date`. Throws what the server would
    /// reject: an ended (`match_ended`) or unknown (`not_scorable`) match, a non-scorer
    /// (`scorer_changed`), or the engine's own refusal.
    public static func advance(_ match: ConfirmedMatch, by operation: MatchOperation, deviceId: String,
                        at date: Date) throws -> ConfirmedMatch {
        let status = match.snapshot.status
        switch status {
        case .upcoming, .active: break
        case .ended: throw ScoringError(code: "match_ended")
        case .unknown: throw ScoringError(code: "not_scorable")
        }
        // Taking the seat: a take-over, or starting an upcoming match from any scoring device.
        let seat = operation == .takeOver || (operation == .startMatch && status == .upcoming)
        guard seat || match.snapshot.scorer.deviceId == deviceId else { throw ScoringError(code: "scorer_changed") }

        var next = match
        next.scoring = try ScoringEngine.apply(operation, to: match.scoring, rules: match.snapshot.rules)
        next.snapshot.revision += 1
        if seat { next.snapshot.scorer = MatchScorer(deviceId: deviceId, epoch: match.snapshot.scorer.epoch + 1) }
        // Starting it, or scoring its first point, makes an upcoming match active.
        let started = status == .upcoming && operation != .takeOver
        if started { next.snapshot.startedAt = date }
        let ended = next.scoring.status == .ended
        if ended { next.snapshot.endedAt = date }
        next.snapshot.status = ended ? .ended : started ? .active : status
        next.snapshot.score = next.scoring.score
        next.snapshot.completedSets = next.scoring.completedSets
        next.snapshot.endReason = next.scoring.endReason
        next.snapshot.canUndo = next.snapshot.status == .active && next.scoring.canUndo
        next.snapshot.pendingSetEnd = ScoringEngine.pendingSetEnd(next.scoring, rules: match.snapshot.rules)
        return next
    }

    /// A base from a cached schedule snapshot. Upcoming is exact (nothing has been scored); active
    /// has no undo history, so undo reaches back only to what this device scores until the server's
    /// history arrives. Anything else is never scored.
    static func seeded(_ snapshot: MatchSnapshot) throws -> ConfirmedMatch {
        switch snapshot.status {
        case .upcoming:
            return ConfirmedMatch(snapshot: snapshot, scoring: .initial)
        case .active:
            let scoring = ScoringState(score: snapshot.score, completedSets: snapshot.completedSets, history: [],
                                       status: .active, endReason: nil)
            return ConfirmedMatch(snapshot: snapshot, scoring: scoring)
        case .ended, .unknown:
            throw ScoringError(code: "not_scorable")
        }
    }

    /// The match as `MatchStore.create` will make it. Its place in the schedule (`order`) is the
    /// server's to give; the server's snapshot replaces this one on the first answer.
    static func created(_ creation: MatchCreation, at date: Date) -> ConfirmedMatch {
        let scoring = ScoringState.initial
        let snapshot = MatchSnapshot(
            id: creation.id, createdAt: ServerDate.format(date), revision: 0, teams: creation.teams,
            rules: creation.rules, score: scoring.score, completedSets: scoring.completedSets,
            status: creation.start ? .active : .upcoming, endReason: nil, canUndo: false,
            scorer: MatchScorer(deviceId: creation.deviceId, epoch: 1), scorebugStyle: creation.scorebugStyle ?? .bar,
            pendingSetEnd: nil, scheduledAt: creation.scheduledAt, order: 0, tournament: creation.tournament,
            court: creation.court, startedAt: creation.start ? date : nil, endedAt: nil)
        return ConfirmedMatch(snapshot: snapshot, scoring: scoring)
    }

    /// The snapshot shows this scoring state. Undo history is not in a snapshot; see `agrees`.
    static func scoringMatches(_ snapshot: MatchSnapshot, _ scoring: ScoringState) -> Bool {
        // Snapshot status also says whether the match has started; scoring status only whether it ended.
        snapshot.score == scoring.score && snapshot.completedSets == scoring.completedSets
            && (snapshot.status == .ended) == (scoring.status == .ended) && snapshot.endReason == scoring.endReason
    }

    /// `scoringMatches`, and the server can undo exactly when this state can: a state without the
    /// server's history (seeded offline) disagrees once the server could undo further.
    static func agrees(_ snapshot: MatchSnapshot, _ scoring: ScoringState) -> Bool {
        scoringMatches(snapshot, scoring) && snapshot.canUndo == scoring.canUndo
    }
}
