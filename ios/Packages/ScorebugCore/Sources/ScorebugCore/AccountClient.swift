import Foundation

/// Accounts, sign-in, the person and their teams (`apps/control-plane/src/worker`).
///
/// Every phone gets a device account first (`createDeviceAccount`), with no sign-in. Signing in
/// with Apple or Google while holding that session links the sign-in to it; if the sign-in
/// already belongs to someone, the server signs in to them and moves the device's teams over.
/// Either way the reply is a new session token, and the old one stops working.
extension MatchHTTPClient {
    /// A short-lived, single-use challenge to attest a new App Attest key against.
    public func deviceChallenge() async throws -> String {
        struct Response: Decodable { let challenge: String }
        let response: Response = try await send(root: ["auth"], path: ["device", "challenge"], method: "POST", token: nil)
        return response.challenge
    }

    /// Makes a device account from an App Attest attestation of `keyId` (base64), whose client
    /// data hash is SHA-256 of `challenge`. A 401 means attest again with a fresh challenge.
    public func createDeviceAccount(challenge: String, keyId: String, attestation: Data, deviceName: String, enrollment: AgeEnrollment) async throws -> SignedIn {
        struct Request: Encodable { let challenge: String; let keyId: String; let attestation: String; let enrollment: AgeEnrollment; let deviceName: String? }
        return try await send(root: ["auth"], path: ["device"], method: "POST", token: nil,
                              body: JSONEncoder().encode(Request(challenge: challenge, keyId: keyId,
                                                                 attestation: attestation.base64EncodedString(), enrollment: enrollment,
                                                                 deviceName: Self.deviceLabel(deviceName))))
    }

    /// Signs in with Apple's identity token. `nonce` is the raw nonce whose hash went to Apple.
    /// With `token`, links Apple to that account (409 `identity_in_use` / `provider_linked`).
    public func signInWithApple(_ credential: AppleCredential, nonce: String, deviceName: String, token: String?) async throws -> SignedIn {
        struct Request: Encodable {
            let identityToken: String; let nonce: String; let authorizationCode: String?
            let givenName: String?; let familyName: String?; let deviceName: String?
        }
        func present(_ text: String?) -> String? {
            guard let text = text?.trimmingCharacters(in: .whitespacesAndNewlines), !text.isEmpty else { return nil }
            return text
        }
        let request = Request(identityToken: credential.identityToken, nonce: nonce,
                              authorizationCode: present(credential.authorizationCode),
                              givenName: present(credential.givenName), familyName: present(credential.familyName),
                              deviceName: Self.deviceLabel(deviceName))
        return try await send(root: ["auth"], path: ["apple"], method: "POST", token: token,
                              body: JSONEncoder().encode(request))
    }

    /// The page `ASWebAuthenticationSession` opens. It sends the person to Google and
    /// back to `scorebug://auth`.
    public func signInURL(challenge: String) -> URL {
        var components = URLComponents(url: serverURL.appendingPathComponent("v1/auth/google/start"),
                                       resolvingAgainstBaseURL: false)!
        components.queryItems = [URLQueryItem(name: "challenge", value: challenge)]
        return components.url!
    }

    /// Trades the one-time ticket from the callback, plus the PKCE verifier only this
    /// app knows, for a session token. A 401 (`ticket_invalid`) means start over. With
    /// `token`, links Google to that account, as `signInWithApple` does.
    public func createSession(ticket: String, verifier: String, deviceName: String, token: String?) async throws -> SignedIn {
        struct Request: Encodable { let ticket: String; let verifier: String; let deviceName: String? }
        return try await send(root: ["auth"], path: ["session"], method: "POST", token: token,
                              body: JSONEncoder().encode(Request(ticket: ticket, verifier: verifier,
                                                                 deviceName: Self.deviceLabel(deviceName))))
    }

    /// Sets the name teammates see, or clears it with nil.
    public func renameMe(_ name: String?, token: String) async throws -> Person {
        struct Request: Encodable {
            let name: String?
            func encode(to encoder: Encoder) throws {
                var container = encoder.container(keyedBy: CodingKeys.self)
                try container.encode(name, forKey: .name)
            }
            enum CodingKeys: String, CodingKey { case name }
        }
        struct Response: Decodable { let person: Person }
        let response: Response = try await send(root: ["me"], path: [], method: "PATCH", token: token,
                                                body: JSONEncoder().encode(Request(name: name)))
        return response.person
    }

    private static func deviceLabel(_ name: String) -> String? {
        let label = String(name.trimmingCharacters(in: .whitespacesAndNewlines).prefix(64))
        return label.isEmpty ? nil : label
    }

    /// Revokes the session token on the server.
    public func deleteSession(token: String) async throws {
        let _: NoContent = try await send(root: ["auth"], path: ["session"], method: "DELETE", token: token)
    }

    public func me(token: String) async throws -> Me {
        try await send(root: ["me"], path: [], token: token)
    }

    /// Syncs StoreKit 2 signed transactions (JWS) with the server and returns the active entitlement.
    public func syncSubscription(signedTransactions: [String], token: String) async throws -> EntitlementView {
        struct Request: Encodable { let signedTransactions: [String] }
        struct Response: Decodable { let entitlement: EntitlementView }
        let response: Response = try await send(root: ["me"], path: ["subscription", "sync"], method: "POST", token: token,
                                                body: JSONEncoder().encode(Request(signedTransactions: signedTransactions)))
        return response.entitlement
    }

    /// Deletes the account for good: the person, every session, their YouTube connections, and
    /// teams no one else is on. Teams with other people keep going without them.
    public func deleteAccount(token: String) async throws {
        let _: NoContent = try await send(root: ["me"], path: [], method: "DELETE", token: token)
    }

    // MARK: Teams

    public func createTeam(name: String, token: String) async throws -> TeamJoined {
        struct Request: Encodable { let name: String }
        return try await send(root: ["teams"], path: [], method: "POST", token: token,
                              body: JSONEncoder().encode(Request(name: name)))
    }

    public func teamDetail(_ teamId: String, token: String) async throws -> TeamDetail {
        try await send(root: ["teams"], path: [teamId], token: token)
    }

    /// Owner only.
    public func renameTeam(_ teamId: String, name: String, token: String) async throws -> Team {
        struct Request: Encodable { let name: String }
        struct Response: Decodable { let team: Team }
        let response: Response = try await send(root: ["teams"], path: [teamId], method: "PATCH", token: token,
                                                body: JSONEncoder().encode(Request(name: name)))
        return response.team
    }

    /// Owner only: the team's watch-link name. 409 `slug_taken`; 400 when it isn't a valid name.
    public func setTeamSlug(_ teamId: String, slug: String, token: String) async throws -> Team {
        struct Request: Encodable { let slug: String }
        struct Response: Decodable { let team: Team }
        let response: Response = try await send(root: ["teams"], path: [teamId], method: "PATCH", token: token,
                                                body: JSONEncoder().encode(Request(slug: slug)))
        return response.team
    }

    /// Owner only. With an email, only that Google account can accept it.
    public func createTeamInvite(_ teamId: String, email: String?, token: String) async throws -> TeamInviteIssued {
        struct Request: Encodable { let email: String? }
        return try await send(root: ["teams"], path: [teamId, "invites"], method: "POST", token: token,
                              body: JSONEncoder().encode(Request(email: email)))
    }

    /// Owner only.
    public func revokeTeamInvite(_ teamId: String, inviteId: String, token: String) async throws {
        let _: NoContent = try await send(root: ["teams"], path: [teamId, "invites", inviteId], method: "DELETE", token: token)
    }

    /// Owners remove anyone; a member removes only themself (leaving). 409 `last_owner` keeps one owner.
    public func removeMember(_ teamId: String, personId: String, token: String) async throws {
        let _: NoContent = try await send(root: ["teams"], path: [teamId, "members", personId], method: "DELETE", token: token)
    }

    /// Joins the team the invite belongs to. 403 `invite_email_mismatch` when it was for another email.
    public func acceptTeamInvite(code: String, token: String) async throws -> TeamJoined {
        struct Request: Encodable { let code: String }
        return try await send(root: ["team-invites"], path: ["accept"], method: "POST", token: token,
                              body: JSONEncoder().encode(Request(code: code)))
    }
}

extension MatchHTTPClient {
    public func confirmAccess(_ enrollment: AgeEnrollment, token: String) async throws -> Person {
        struct Response: Decodable { let person: Person }
        let response: Response = try await send(root: ["me"], path: ["access"], method: "POST", token: token,
                                                body: JSONEncoder().encode(enrollment))
        return response.person
    }

    public func guardianCode(token: String) async throws -> String {
        struct Response: Decodable { let code: String }
        let response: Response = try await send(root: ["me"], path: ["approvals", "code"], method: "POST", token: token,
                                                body: JSONEncoder().encode(["guardianConsent": true]))
        return response.code
    }

    public func approvals(token: String) async throws -> [TeenApproval] {
        struct Response: Decodable { let teens: [TeenApproval] }
        let response: Response = try await send(root: ["me"], path: ["approvals", "teens"], token: token)
        return response.teens
    }

    public func withdrawApproval(teen: String?, token: String) async throws {
        let path = teen.map { ["approvals", "teens", $0] } ?? ["approvals", "code"]
        let _: NoContent = try await send(root: ["me"], path: path, method: "DELETE", token: token)
    }
}
