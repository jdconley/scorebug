import Foundation

extension OperationLog {
    // MARK: Credential

    /// Runs `call` with this device's credential, asking for one first if none is held. A 401 asks
    /// once for a fresh credential and retries; a second 401 is reported like any failure.
    func authorized<T>(_ call: (MatchCredential) async throws -> T) async throws -> T {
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

    // MARK: Refusal

    /// A refusal for good (`MatchClientError.permanentRefusal`) means nothing queued can ever go
    /// through: the creation and every command are discarded with the server's code, never retried
    /// forever. A refused creation, or `match_not_found` (the match is gone), leaves no base. Without a
    /// queue there is nothing to lose, so nothing changes.
    func discardIfRefused(_ error: Error) {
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
}
