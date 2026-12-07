import Foundation
import os
import ScorebugCore

/// This phone's score credential for a match, asked for by its operation log the first time it
/// sends: a team member joins the match, or creates it first for an offline "New match now" (both
/// are idempotent for this device); a guest already holds its code's credential. Calls for one
/// match that overlap (a sync and a tap's send, right as a board opens) share one request.
///
/// `MatchOutbox` makes one per log and hands it the latest access on every use, so a sign-in that
/// changes the session token mid-session is used from the next request on.
///
/// Errors pass through untouched: the log tells a refusal for good (`MatchClientError`) from a
/// dropped connection (`URLError`) by their type, discarding a queue only for the first.
actor ScoringCredentials: MatchCredentialSource {
    enum Source: Equatable, Sendable {
        case team(TeamAccess)
        case guest(MatchCredential)
    }

    private let client: MatchHTTPClient
    private let current: OSAllocatedUnfairLock<Source>
    private var asking: [String: Task<MatchCredential, Error>] = [:]

    init(_ source: Source, client: MatchHTTPClient) {
        self.client = client
        current = OSAllocatedUnfairLock(initialState: source)
    }

    /// The access to ask with from now on.
    nonisolated func use(_ source: Source) { current.withLock { $0 = source } }

    func credential(gameId: String, creating: MatchCreation?) async throws -> MatchCredential {
        if let asking = asking[gameId] { return try await asking.value }
        let source = current.withLock { $0 }
        let client = client
        let request = Task {
            switch source {
            case .guest(let credential):
                return credential
            case .team(let access):
                let team = client.team(access.teamId)
                if let creating { return try await team.create(creating, token: access.token).credential }
                return try await team.join(gameId, deviceId: access.deviceId, token: access.token).credential
            }
        }
        asking[gameId] = request
        defer { asking[gameId] = nil }
        return try await request.value
    }
}
