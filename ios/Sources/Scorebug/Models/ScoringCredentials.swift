import Foundation
import ScorebugCore

/// This phone's score credential for a match, asked for by its operation log the first time it
/// sends: a team member joins the match, or creates it first for an offline "New match now" (both
/// are idempotent for this device); a guest already holds its code's credential. Calls that
/// overlap (a sync and a tap's send, right as a board opens) share one request.
///
/// Errors pass through untouched: the log tells a refusal for good (`MatchClientError`) from a
/// dropped connection (`URLError`) by their type, discarding a queue only for the first.
actor ScoringCredentials: MatchCredentialSource {
    enum Source: Sendable {
        case team(TeamAccess, MatchHTTPClient.TeamClient)
        case guest(MatchCredential)
    }

    private let source: Source
    private var asking: Task<MatchCredential, Error>?

    init(_ source: Source) { self.source = source }

    func credential(gameId: String, creating: MatchCreation?) async throws -> MatchCredential {
        if let asking { return try await asking.value }
        let source = source
        let request = Task {
            switch source {
            case .guest(let credential):
                return credential
            case .team(let access, let team):
                if let creating { return try await team.create(creating, token: access.token).credential }
                return try await team.join(gameId, deviceId: access.deviceId, token: access.token).credential
            }
        }
        asking = request
        defer { asking = nil }
        return try await request.value
    }
}
