import Foundation

/// Offline-first scoring for one match. Operations apply to the projection at once, persist,
/// and go to the server one at a time in order; the server dedupes resends by command ID.
/// Use one OperationLog per store: two instances over the same store overwrite each other.
public actor OperationLog {
    private let client: any MatchScoringClient & ScoringStateClient
    private let credential: MatchCredential
    private let endpointScope: String
    private let store: any OperationLogStore
    private let now: @Sendable () -> Date
    /// Always equal to the store's committed record once loaded.
    private var record: OperationLogRecord?
    private var connection = Connection.offline
    private var flushing = false

    public init(client: any MatchScoringClient & ScoringStateClient, credential: MatchCredential,
                endpointScope: String, store: any OperationLogStore,
                now: @escaping @Sendable () -> Date = { Date() }) {
        self.client = client
        self.credential = credential
        self.endpointScope = endpointScope
        self.store = store
        self.now = now
    }

    public func state() -> OperationLogState {
        guard let record = try? loaded(), let base = record.base else {
            return OperationLogState(match: nil, canUndo: false, queued: record?.pending.count ?? 0,
                                     connection: connection, discarded: record?.discarded)
        }
        let projected = project(base, record.pending)
        let canUndo = projected.scoring.canUndo && isScorer(projected.snapshot)
        return OperationLogState(match: projected.snapshot, canUndo: canUndo, queued: record.pending.count,
                                 connection: connection, discarded: record.discarded)
    }

    /// Validates against the projection, persists, then sends. Throws `ScoringError` for an
    /// operation the projection rejects (queuing nothing); transport failures only change `connection`.
    public func submit(_ operation: MatchOperation) async throws -> OperationLogState {
        var record = try loaded()
        guard let base = record.base else { throw ScoringError(code: "not_synced") }
        let projected = project(base, record.pending)
        guard credential.role == .score else { throw ScoringError(code: "scoring_access_required") }
        guard operation == .takeOver || isScorer(projected.snapshot) else { throw ScoringError(code: "scorer_changed") }
        _ = try advance(projected, by: operation)
        let issuedAt = ServerDate.format(now().addingTimeInterval(record.serverOffset ?? 0))
        record.pending.append(command(operation, on: projected.snapshot, issuedAt: issuedAt))
        try commit(record)
        await flush()
        return state()
    }

    /// Refreshes the server clock, adopts a newer snapshot when nothing is pending, then sends the queue.
    public func sync() async -> OperationLogState {
        do {
            _ = try loaded()
            let response = try await client.snapshot(credential: credential)
            guard response.snapshot.id == credential.gameId,
                  let serverDate = ServerDate.parse(response.serverTime) else {
                connection = .failing
                return state()
            }
            try await adopt(response.snapshot, serverOffset: serverDate.timeIntervalSince(now()))
        } catch {
            connection = Self.connection(for: error)
            return state()
        }
        await flush()
        return state()
    }

    public func acknowledgeDiscarded() throws -> OperationLogState {
        var record = try loaded()
        if record.discarded != nil {
            record.discarded = nil
            try commit(record)
        }
        return state()
    }

    // MARK: Sending

    /// Sends the oldest pending command until the queue is empty or something fails.
    /// One flush at a time, so command N+1 never leaves before N is confirmed.
    private func flush() async {
        guard !flushing else { return }
        flushing = true
        defer { flushing = false }
        while let command = record?.pending.first {
            do {
                let outcome = try await client.execute(command, credential: credential)
                guard outcome.commandId == command.commandId, outcome.snapshot.id == credential.gameId else {
                    connection = .failing
                    return
                }
                if outcome.accepted { try await confirm(command, outcome) } else { try await reject(command, outcome) }
                // The outcome could not be applied (e.g. a record with commands but no base): stop, never spin.
                guard record?.pending.first != command else {
                    connection = .failing
                    return
                }
            } catch {
                connection = Self.connection(for: error)
                return
            }
        }
        connection = .online
    }

    private func confirm(_ command: MatchCommand, _ outcome: CommandOutcome) async throws {
        guard var record, let base = record.base, record.pending.first == command else { return }
        let scoring = try? ScoringEngine.apply(command.operation, to: base.scoring, rules: base.snapshot.rules)
        record.pending.removeFirst()
        record.base = ConfirmedMatch(snapshot: outcome.snapshot, scoring: scoring ?? base.scoring)
        try commit(record)
        let agrees = scoring.map { Self.scoringMatches(outcome.snapshot, $0) } ?? false
        if !agrees || outcome.snapshot.revision != base.snapshot.revision + 1 { try await refetchScoring() }
    }

    private func reject(_ command: MatchCommand, _ outcome: CommandOutcome) async throws {
        guard var record, let base = record.base, record.pending.first == command else { return }
        let seatKept = outcome.snapshot.scorer.epoch == command.scorerEpoch
        if outcome.error == "revision_conflict" && seatKept && outcome.snapshot.revision != command.expectedRevision
            && Self.scoringMatches(outcome.snapshot, base.scoring) {
            // A metadata bump (e.g. an edit to an upcoming match): nothing queued was applied,
            // so reissue the never-sent queue on the new revision.
            var projected = ConfirmedMatch(snapshot: outcome.snapshot, scoring: base.scoring)
            record.base = projected
            record.pending = record.pending.map { old in
                let fresh = self.command(old.operation, on: projected.snapshot, issuedAt: old.issuedAt)
                projected = (try? advance(projected, by: old.operation)) ?? projected
                return fresh
            }
            try commit(record)
            return
        }
        let elsewhere = outcome.snapshot.scorer.deviceId != credential.deviceId
            || outcome.snapshot.scorer.epoch > command.scorerEpoch
        let reason: DiscardedOperations.Reason = elsewhere || record.discarded?.reason == .scoredElsewhere
            ? .scoredElsewhere : .rejected(code: outcome.error ?? "rejected")
        // An unacknowledged earlier notice keeps its operations (and a take-over elsewhere stays
        // the headline): nothing is dropped unseen.
        let dropped = (record.discarded?.operations ?? []) + record.pending.map(\.operation)
        record.discarded = DiscardedOperations(reason: reason, operations: dropped)
        record.pending = []
        record.base = ConfirmedMatch(snapshot: outcome.snapshot, scoring: base.scoring)
        try commit(record)
        try await refetchScoring()
    }

    // MARK: Server state

    /// Adopts `fresh` with its scoring state when nothing is pending and it is newer, or its scoring
    /// differs. A newer revision always refetches: another device can reach the same score by a
    /// different sequence, which changes what undo restores.
    private func adopt(_ fresh: MatchSnapshot, serverOffset: TimeInterval) async throws {
        guard var record else { return }
        record.serverOffset = serverOffset
        try commit(record)
        guard record.pending.isEmpty, needsAdoption(fresh, base: record.base) else { return }
        let checked = record.base
        let response = try await client.scoringState(credential: credential)
        // Another call may have moved the log on while this one waited.
        guard var latest = self.record, latest.pending.isEmpty, latest.base == checked,
              response.revision == fresh.revision else { return }
        latest.base = ConfirmedMatch(snapshot: fresh, scoring: response.scoring)
        try commit(latest)
    }

    private func needsAdoption(_ fresh: MatchSnapshot, base: ConfirmedMatch?) -> Bool {
        guard let base else { return true }
        if fresh.revision > base.snapshot.revision { return true }
        return fresh.revision == base.snapshot.revision && !Self.scoringMatches(fresh, base.scoring)
    }

    /// Replaces the base's scoring with the server's when it is for the base's revision. A later
    /// revision is left for `sync`, which compares the snapshot and refetches.
    private func refetchScoring() async throws {
        let response = try await client.scoringState(credential: credential)
        guard var record, let base = record.base, response.revision == base.snapshot.revision else { return }
        record.base?.scoring = response.scoring
        try commit(record)
    }

    // MARK: Projection

    private func project(_ base: ConfirmedMatch, _ commands: [MatchCommand]) -> ConfirmedMatch {
        // Every queued command was checked against this projection when it was submitted.
        commands.reduce(base) { projected, command in (try? advance(projected, by: command.operation)) ?? projected }
    }

    /// `match` after `operation`, as the server applies it.
    private func advance(_ match: ConfirmedMatch, by operation: MatchOperation) throws -> ConfirmedMatch {
        var next = match
        next.scoring = try ScoringEngine.apply(operation, to: match.scoring, rules: match.snapshot.rules)
        next.snapshot.revision += 1
        if operation == .takeOver {
            next.snapshot.scorer = MatchScorer(deviceId: credential.deviceId, epoch: match.snapshot.scorer.epoch + 1)
        } else {
            next.snapshot.score = next.scoring.score
            next.snapshot.completedSets = next.scoring.completedSets
            next.snapshot.status = next.scoring.status
            next.snapshot.endReason = next.scoring.endReason
            next.snapshot.canUndo = next.scoring.canUndo
            next.snapshot.pendingSetEnd = ScoringEngine.pendingSetEnd(next.scoring, rules: match.snapshot.rules)
        }
        return next
    }

    private func command(_ operation: MatchOperation, on snapshot: MatchSnapshot, issuedAt: String) -> MatchCommand {
        MatchCommand(commandId: UUID().uuidString, gameId: credential.gameId, deviceId: credential.deviceId,
                     expectedRevision: snapshot.revision, scorerEpoch: snapshot.scorer.epoch,
                     issuedAt: issuedAt, operation: operation)
    }

    private func isScorer(_ snapshot: MatchSnapshot) -> Bool {
        credential.role == .score && snapshot.scorer.deviceId == credential.deviceId
    }

    private static func scoringMatches(_ snapshot: MatchSnapshot, _ scoring: ScoringState) -> Bool {
        snapshot.score == scoring.score && snapshot.completedSets == scoring.completedSets
            && snapshot.status == scoring.status && snapshot.endReason == scoring.endReason
    }

    // MARK: Storage

    /// The committed record, loading it once. A record for another scope is never used or overwritten.
    private func loaded() throws -> OperationLogRecord {
        if let record { return record }
        let stored: OperationLogRecord?
        do { stored = try store.load() } catch { throw OperationLogError.storageFailure }
        if let stored, stored.endpointScope != endpointScope || stored.gameId != credential.gameId
            || stored.deviceId != credential.deviceId {
            throw OperationLogError.scopeMismatch
        }
        let record = stored ?? OperationLogRecord(endpointScope: endpointScope, gameId: credential.gameId,
                                                  deviceId: credential.deviceId, base: nil, pending: [],
                                                  serverOffset: nil, discarded: nil)
        self.record = record
        return record
    }

    /// Saves, then updates memory: nothing is reported that is not on disk.
    private func commit(_ next: OperationLogRecord) throws {
        guard next != record else { return }
        do { try store.save(next) } catch { throw OperationLogError.storageFailure }
        record = next
    }

    private static func connection(for error: Error) -> Connection {
        error is URLError ? .offline : .failing
    }
}
