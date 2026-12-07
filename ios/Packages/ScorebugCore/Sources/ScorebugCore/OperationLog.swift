import Foundation

/// Offline-first scoring for one match. Operations apply to the projection at once, persist,
/// and go to the server one at a time in order; the server dedupes resends by command ID.
/// Use one OperationLog per store: two instances over the same store overwrite each other.
public actor OperationLog {
    private let client: any MatchScoringClient & ScoringStateClient
    private let credentials: any MatchCredentialSource
    private let gameId: String
    private let deviceId: String
    private let endpointScope: String
    private let store: any OperationLogStore
    private let now: @Sendable () -> Date
    /// Always equal to the store's committed record once loaded.
    private var record: OperationLogRecord?
    /// In memory only: asked for on the first send, and again after a 401.
    private var credential: MatchCredential?
    private var connection = Connection.offline
    private var flushing = false

    public init(client: any MatchScoringClient & ScoringStateClient, credentials: any MatchCredentialSource,
                gameId: String, deviceId: String, endpointScope: String, store: any OperationLogStore,
                now: @escaping @Sendable () -> Date = { Date() }) {
        self.client = client
        self.credentials = credentials
        self.gameId = gameId
        self.deviceId = deviceId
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
        let canUndo = projected.snapshot.status == .active && projected.scoring.canUndo
            && projected.snapshot.scorer.deviceId == deviceId
        return OperationLogState(match: projected.snapshot, canUndo: canUndo, queued: record.pending.count,
                                 connection: connection, discarded: record.discarded)
    }

    /// Seeds a log that has no base from a cached schedule snapshot so it can score offline:
    /// upcoming and active only (`not_scorable` otherwise). No-op if a base exists. `serverOffset`
    /// (server clock minus this device's, from the cached response's `serverTime`) stamps commands
    /// in server time until a sync measures it again: a fast clock would otherwise be `clock_skew`.
    public func seed(_ snapshot: MatchSnapshot, serverOffset: TimeInterval?) throws -> OperationLogState {
        var record = try loaded()
        guard record.base == nil else { return state() }
        guard snapshot.id == gameId else { throw OperationLogError.scopeMismatch }
        record.base = try LogProjection.seeded(snapshot)
        record.serverOffset = serverOffset ?? record.serverOffset
        try commit(record)
        return state()
    }

    /// Offline "New match now": records the creation, sent before any command, and a base of the
    /// match as the server will create it. `createdAt` is this device's clock; with `start` it goes
    /// to the server as `startedAt` in server time (see `seed` for `serverOffset`). Repeating the
    /// same creation is a no-op at any `createdAt`: the first start stands.
    public func create(_ creation: MatchCreation, createdAt: Date, serverOffset: TimeInterval?) throws -> OperationLogState {
        var record = try loaded()
        var creation = creation
        if let queued = record.creation {
            creation.startedAt = queued.startedAt
            if creation == queued { return state() }
        }
        let offset = serverOffset ?? record.serverOffset ?? 0
        // At the wire's millisecond precision, so a resend after relaunch is the identical request.
        let startedAt = ServerDate.parse(ServerDate.format(createdAt.addingTimeInterval(offset)))
        creation.startedAt = creation.start ? startedAt : nil
        if record.creation == creation { return state() }
        guard creation.id == gameId, creation.deviceId == deviceId else { throw OperationLogError.scopeMismatch }
        guard record.base == nil, record.pending.isEmpty else { throw ScoringError(code: "match_id_reused") }
        // The server would refuse it forever, stranding every command queued behind it.
        try ScoringEngine.validate(creation.rules)
        record.creation = creation
        record.base = LogProjection.created(creation, at: startedAt ?? createdAt.addingTimeInterval(offset))
        record.serverOffset = offset
        try commit(record)
        return state()
    }

    /// Validates against the projection, persists, then sends. Throws `ScoringError` for an
    /// operation the projection rejects (queuing nothing); transport failures only change `connection`.
    public func submit(_ operation: MatchOperation) async throws -> OperationLogState {
        var record = try loaded()
        guard let base = record.base else { throw ScoringError(code: "not_synced") }
        let projected = project(base, record.pending)
        let issuedAt = now().addingTimeInterval(record.serverOffset ?? 0)
        _ = try LogProjection.advance(projected, by: operation, deviceId: deviceId, at: issuedAt)
        record.pending.append(command(operation, on: projected.snapshot, issuedAt: ServerDate.format(issuedAt)))
        try commit(record)
        await flush()
        return state()
    }

    /// Refreshes the server clock, adopts a newer snapshot when nothing is pending, then sends the queue.
    public func sync() async -> OperationLogState {
        do {
            _ = try loaded()
            let response = try await authorized { try await self.client.snapshot(credential: $0) }
            guard response.snapshot.id == gameId,
                  let serverDate = ServerDate.parse(response.serverTime) else {
                connection = .failing
                return state()
            }
            try await adopt(response.snapshot, serverOffset: serverDate.timeIntervalSince(now()))
        } catch {
            connection = Self.connection(for: error)
            discardIfRefused(error)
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
                let outcome = try await authorized { try await self.client.execute(command, credential: $0) }
                guard outcome.commandId == command.commandId, outcome.snapshot.id == gameId else {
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
                discardIfRefused(error)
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
        let agrees = scoring.map { LogProjection.agrees(outcome.snapshot, $0) } ?? false
        if !agrees || outcome.snapshot.revision != base.snapshot.revision + 1 { try await refetchScoring() }
    }

    private func reject(_ command: MatchCommand, _ outcome: CommandOutcome) async throws {
        guard var record, let base = record.base, record.pending.first == command else { return }
        let seatKept = outcome.snapshot.scorer.epoch == command.scorerEpoch
        if outcome.error == "revision_conflict" && seatKept && outcome.snapshot.revision != command.expectedRevision
            && LogProjection.scoringMatches(outcome.snapshot, base.scoring) {
            // A metadata bump (e.g. an edit to an upcoming match): nothing queued was applied,
            // so reissue the never-sent queue on the new revision.
            var projected = ConfirmedMatch(snapshot: outcome.snapshot, scoring: base.scoring)
            record.base = projected
            record.pending = record.pending.map { old in
                let fresh = self.command(old.operation, on: projected.snapshot, issuedAt: old.issuedAt)
                projected = (try? advance(projected, by: old)) ?? projected
                return fresh
            }
            try commit(record)
            return
        }
        // Scored elsewhere: the seat moved after the command was made, a scoring command found
        // someone else in it, or a start or take-over lost to the scorer's points. A claim refused
        // for its own sake (e.g. expired) leaves the seat where it was: rejected, not scored elsewhere.
        let claimsSeat = command.operation == .takeOver || command.operation == .startMatch
        let otherScored = !claimsSeat || !LogProjection.scoringMatches(outcome.snapshot, base.scoring)
        let elsewhere = outcome.snapshot.scorer.epoch > command.scorerEpoch
            || (outcome.snapshot.scorer.deviceId != deviceId && otherScored)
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

    /// A refusal for good (`MatchClientError.permanentRefusal`) means nothing queued can ever go
    /// through: the creation and every command are discarded with the server's code, never retried
    /// forever. A refused creation, or `match_not_found` (the match is gone), leaves no base. Without a
    /// queue there is nothing to lose, so nothing changes.
    private func discardIfRefused(_ error: Error) {
        guard let refusal = error as? MatchClientError, let code = refusal.permanentRefusal,
              var record, record.creation != nil || !record.pending.isEmpty else { return }
        let reason: DiscardedOperations.Reason = record.discarded?.reason == .scoredElsewhere
            ? .scoredElsewhere : .rejected(code: code)
        record.discarded = DiscardedOperations(reason: reason,
                                               operations: (record.discarded?.operations ?? []) + record.pending.map(\.operation))
        if record.creation != nil || refusal.isMatchNotFound { record.base = nil }
        record.creation = nil
        record.pending = []
        // A failed save leaves the queue on disk and in memory: the next attempt decides again.
        try? commit(record)
    }

    // MARK: Server state

    /// Adopts `fresh` with its scoring state when nothing is pending and it is newer, or its scoring
    /// differs. A newer revision always refetches: another device can reach the same score by a
    /// different sequence, which changes what undo restores. The same revision and scoring with
    /// other details (a base made offline) takes the server's snapshot as is.
    private func adopt(_ fresh: MatchSnapshot, serverOffset: TimeInterval) async throws {
        guard var record else { return }
        record.serverOffset = serverOffset
        try commit(record)
        guard record.pending.isEmpty else { return }
        guard needsAdoption(fresh, base: record.base) else {
            if record.base?.snapshot.revision == fresh.revision { record.base?.snapshot = fresh }
            try commit(record)
            return
        }
        let checked = record.base
        let response = try await authorized { try await self.client.scoringState(credential: $0) }
        // Another call may have moved the log on while this one waited.
        guard var latest = self.record, latest.pending.isEmpty, latest.base == checked,
              response.revision == fresh.revision else { return }
        latest.base = ConfirmedMatch(snapshot: fresh, scoring: response.scoring)
        try commit(latest)
    }

    private func needsAdoption(_ fresh: MatchSnapshot, base: ConfirmedMatch?) -> Bool {
        guard let base else { return true }
        if fresh.revision > base.snapshot.revision { return true }
        return fresh.revision == base.snapshot.revision && !LogProjection.agrees(fresh, base.scoring)
    }

    /// Replaces the base's scoring with the server's when it is for the base's revision. A later
    /// revision is left for `sync`, which compares the snapshot and refetches.
    private func refetchScoring() async throws {
        let response = try await authorized { try await self.client.scoringState(credential: $0) }
        guard var record, let base = record.base, response.revision == base.snapshot.revision else { return }
        record.base?.scoring = response.scoring
        try commit(record)
    }

    // MARK: Credential

    /// Runs `call` with this device's credential, asking for one first if none is held. A 401 asks
    /// once for a fresh credential and retries; a second 401 is reported like any failure.
    private func authorized<T>(_ call: (MatchCredential) async throws -> T) async throws -> T {
        let held = try await currentCredential()
        do { return try await call(held) } catch MatchClientError.unauthorized {
            if credential == held { credential = nil }
            let fresh = try await currentCredential()
            do { return try await call(fresh) } catch MatchClientError.unauthorized {
                if credential == fresh { credential = nil }
                throw MatchClientError.unauthorized
            }
        }
    }

    /// The held credential, or a new one: creating the match first when a creation is queued.
    private func currentCredential() async throws -> MatchCredential {
        if let credential { return credential }
        let creating = try loaded().creation
        let fresh = try await credentials.credential(gameId: gameId, creating: creating)
        guard fresh.gameId == gameId, fresh.deviceId == deviceId else { throw MatchClientError.invalidResponse }
        // The server has the match now: never create it again.
        if let creating, var record, record.creation == creating {
            record.creation = nil
            try commit(record)
        }
        credential = fresh
        return fresh
    }

    // MARK: Projection

    private func project(_ base: ConfirmedMatch, _ commands: [MatchCommand]) -> ConfirmedMatch {
        // Every queued command was checked against this projection when it was submitted.
        commands.reduce(base) { projected, command in (try? advance(projected, by: command)) ?? projected }
    }

    /// `match` after `command`, as the server applies it.
    private func advance(_ match: ConfirmedMatch, by command: MatchCommand) throws -> ConfirmedMatch {
        let issuedAt = ServerDate.parse(command.issuedAt) ?? now()
        return try LogProjection.advance(match, by: command.operation, deviceId: deviceId, at: issuedAt)
    }

    private func command(_ operation: MatchOperation, on snapshot: MatchSnapshot, issuedAt: String) -> MatchCommand {
        MatchCommand(commandId: UUID().uuidString, gameId: gameId, deviceId: deviceId,
                     expectedRevision: snapshot.revision, scorerEpoch: snapshot.scorer.epoch,
                     issuedAt: issuedAt, operation: operation)
    }

    // MARK: Storage

    /// The committed record, loading it once. A record for another scope is never used or overwritten.
    private func loaded() throws -> OperationLogRecord {
        if let record { return record }
        let stored: OperationLogRecord?
        do { stored = try store.load() } catch { throw OperationLogError.storageFailure }
        if let stored, stored.endpointScope != endpointScope || stored.gameId != gameId || stored.deviceId != deviceId {
            throw OperationLogError.scopeMismatch
        }
        let record = stored ?? OperationLogRecord(endpointScope: endpointScope, gameId: gameId,
                                                  deviceId: deviceId, base: nil, pending: [],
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
