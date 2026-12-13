import CryptoKit
import Foundation

/// The hosted service. The app always talks to it; a Debug build can point elsewhere.
public enum ScorebugService {
    public static let url = URL(string: "https://scorebug.live")!
    /// Universal links (`/invite/…`, `/join/…`) come from here.
    public static let linkHost = "scorebug.live"
    /// Sign-in finishes on `scorebug://auth?status=…`.
    public static let callbackScheme = "scorebug"
}

/// The person behind a session (`/v1/me`, `/v1/auth/…`). A device account starts with no
/// name and no email; signing in with Apple or Google fills them in.
public struct Person: Codable, Equatable, Sendable {
    public var id: String
    public var email: String?
    public var name: String?
    public var picture: String?
    public var access: AccountAccess?

    public init(id: String, email: String?, name: String?, picture: String?, access: AccountAccess? = nil) {
        self.id = id; self.email = email; self.name = name; self.picture = picture; self.access = access
    }

    /// Their name, else their email; nil for a device account no one has named yet.
    public var displayName: String? {
        if let name, !name.isEmpty { return name }
        if let email, !email.isEmpty { return email }
        return nil
    }
}

/// What teammates see for this phone (the camera on the Schedule, "Streaming moved to …"):
/// the person's first name and the model, like "JD's iPhone", or the model alone ("iPhone")
/// until the person has a name. iOS 16 and later no longer give apps the phone's own name.
public enum PhoneName {
    /// The server keeps camera names up to 60 characters.
    public static let maxLength = 60

    public static func make(personName: String?, model: String) -> String {
        let model = model.trimmingCharacters(in: .whitespacesAndNewlines)
        let device = model.isEmpty ? "iPhone" : String(model.prefix(maxLength))
        let first = personName?.split(whereSeparator: \.isWhitespace).first.map(String.init) ?? ""
        guard !first.isEmpty else { return device }
        let owner = first.prefix(max(0, maxLength - device.count - 3))
        return owner.isEmpty ? device : "\(owner)'s \(device)"
    }
}

public enum IdentityProvider: String, Codable, Equatable, Sendable, CaseIterable { case apple, google }

/// A sign-in linked to the person. Apple's email may be a private relay address, or missing.
public struct LinkedIdentity: Codable, Equatable, Sendable {
    public var provider: IdentityProvider
    public var email: String?

    public init(provider: IdentityProvider, email: String?) {
        self.provider = provider; self.email = email
    }
}

public enum TeamRole: String, Codable, Equatable, Sendable { case owner, member }

public struct Team: Codable, Equatable, Sendable, Identifiable {
    public var id: String
    public var name: String
    public var shortName: String
    public var color: String
    /// The team's watch-link name: scorebug.live/<slug>.
    public var slug: String

    public init(id: String, name: String, shortName: String, color: String, slug: String) {
        self.id = id; self.name = name; self.shortName = shortName; self.color = color; self.slug = slug
    }
}

/// One of the person's teams, with their role on it.
public struct TeamMembership: Codable, Equatable, Sendable, Identifiable {
    public var id: String
    public var name: String
    public var shortName: String
    public var color: String
    public var slug: String
    public var role: TeamRole

    public init(id: String, name: String, shortName: String, color: String, slug: String, role: TeamRole) {
        self.id = id; self.name = name; self.shortName = shortName; self.color = color; self.slug = slug; self.role = role
    }
    public init(team: Team, role: TeamRole) {
        self.init(id: team.id, name: team.name, shortName: team.shortName, color: team.color, slug: team.slug, role: role)
    }
    public var team: Team { Team(id: id, name: name, shortName: shortName, color: color, slug: slug) }

    /// The page anyone can watch the team on: `base/<slug>`.
    public func watchURL(base: URL) -> URL { base.appendingPathComponent(slug) }
    /// The bare player, for embedding: `base/<slug>/player`.
    public func watchPlayerURL(base: URL) -> URL { watchURL(base: base).appendingPathComponent("player") }
    public var isOwner: Bool { role == .owner }
}

/// `GET /v1/me`.
public struct Me: Codable, Equatable, Sendable {
    public var person: Person
    public var identities: [LinkedIdentity]
    public var teams: [TeamMembership]
    /// Present on servers that support Team Streaming subscriptions.
    public var entitlement: EntitlementView?

    public init(person: Person, identities: [LinkedIdentity] = [], teams: [TeamMembership],
                entitlement: EntitlementView? = nil) {
        self.person = person; self.identities = identities; self.teams = teams; self.entitlement = entitlement
    }

    /// Only this phone's device account: nothing to sign back in with elsewhere.
    public var isDeviceOnly: Bool { identities.isEmpty }
    public func identity(_ provider: IdentityProvider) -> LinkedIdentity? {
        identities.first { $0.provider == provider }
    }
}

/// A long-lived, revocable session token for this phone, from `POST /v1/auth/device`,
/// `/v1/auth/apple` or `/v1/auth/session`.
public struct SignedIn: Codable, Equatable, Sendable {
    public var token: String
    public var person: Person
}

public struct TeamMember: Codable, Equatable, Sendable, Identifiable {
    public var personId: String
    public var name: String?
    public var email: String?
    public var role: TeamRole
    public var id: String { personId }
    public var displayName: String {
        if let name, !name.isEmpty { return name }
        if let email, !email.isEmpty { return email }
        return "Unnamed"
    }

    public init(personId: String, name: String?, email: String?, role: TeamRole) {
        self.personId = personId; self.name = name; self.email = email; self.role = role
    }
}

public struct TeamInvite: Codable, Equatable, Sendable, Identifiable {
    public var id: String
    public var teamId: String
    /// Only this Google account can accept it; nil for a link anyone can use.
    public var email: String?
    public var createdAt: String
    public var expiresAt: String
    public var revokedAt: String?

    public init(id: String, teamId: String, email: String?, createdAt: String, expiresAt: String, revokedAt: String?) {
        self.id = id; self.teamId = teamId; self.email = email
        self.createdAt = createdAt; self.expiresAt = expiresAt; self.revokedAt = revokedAt
    }

    /// Not revoked and not expired.
    public func isLive(now: Date = Date()) -> Bool {
        guard revokedAt == nil else { return false }
        guard let expiry = ServerDate.parse(expiresAt) else { return true }
        return expiry > now
    }
}

/// `GET /v1/teams/:id`. Invites are only sent to owners.
public struct TeamDetail: Codable, Equatable, Sendable {
    public var team: Team
    public var role: TeamRole
    public var members: [TeamMember]
    public var invites: [TeamInvite]?
    /// The team's YouTube channel; nil when none is set (Go Live is off, recording still works).
    public var youtube: TeamYouTube?
    /// The team's streaming plan; nil on older servers.
    public var plan: TeamPlanView?

    public init(team: Team, role: TeamRole, members: [TeamMember], invites: [TeamInvite]?,
                youtube: TeamYouTube? = nil, plan: TeamPlanView? = nil) {
        self.team = team; self.role = role; self.members = members; self.invites = invites
        self.youtube = youtube; self.plan = plan
    }
}

/// `POST /v1/teams/:id/invites`. `code` is grouped (`ABCD-EFGH`); `link` is `https://scorebug.live/invite/…`.
public struct TeamInviteIssued: Codable, Equatable, Sendable {
    public var invite: TeamInvite
    public var code: String
    public var link: String
}

/// `POST /v1/teams` and `POST /v1/team-invites/accept`.
public struct TeamJoined: Codable, Equatable, Sendable {
    public var team: Team
    public var role: TeamRole
}

enum ServerDate {
    static func parse(_ text: String) -> Date? {
        let fractional = ISO8601DateFormatter()
        fractional.formatOptions = [.withInternetDateTime, .withFractionalSeconds]
        return fractional.date(from: text) ?? ISO8601DateFormatter().date(from: text)
    }

    /// The server's own form (`toISOString`): UTC with milliseconds.
    static func format(_ date: Date) -> String {
        let formatter = ISO8601DateFormatter()
        formatter.formatOptions = [.withInternetDateTime, .withFractionalSeconds]
        return formatter.string(from: date)
    }
}

// Wire dates are ISO 8601 strings, with or without fractional seconds.
extension KeyedDecodingContainer {
    func decodeServerDate(forKey key: Key) throws -> Date {
        let text = try decode(String.self, forKey: key)
        guard let date = ServerDate.parse(text) else {
            throw DecodingError.dataCorruptedError(forKey: key, in: self, debugDescription: "Not an ISO 8601 date")
        }
        return date
    }

    /// Missing or null is nil; anything else must be a date.
    func decodeServerDateIfPresent(forKey key: Key) throws -> Date? {
        guard contains(key), try !decodeNil(forKey: key) else { return nil }
        return try decodeServerDate(forKey: key)
    }

    /// Missing or null is nil; decodes an ISO 8601 string or epoch milliseconds.
    func decodeFlexibleDateIfPresent(forKey key: Key) throws -> Date? {
        guard contains(key), try !decodeNil(forKey: key) else { return nil }
        if let text = try? decode(String.self, forKey: key) {
            guard let date = ServerDate.parse(text) else {
                throw DecodingError.dataCorruptedError(forKey: key, in: self, debugDescription: "Not an ISO 8601 date")
            }
            return date
        }
        let ms = try decode(Double.self, forKey: key)
        return Date(timeIntervalSince1970: ms / 1000.0)
    }
}

extension KeyedEncodingContainer {
    /// Nil is sent as null.
    mutating func encodeServerDate(_ date: Date?, forKey key: Key) throws {
        if let date { try encode(ServerDate.format(date), forKey: key) } else { try encodeNil(forKey: key) }
    }
}

// MARK: Sign in

/// Proof Key for Code Exchange. The app keeps the verifier; only the challenge
/// travels through the browser, so an intercepted ticket is useless on its own.
public struct PKCE: Equatable, Sendable {
    public let verifier: String
    public let challenge: String

    /// 32 random bytes → a 43-character base64url verifier.
    public static func make() -> PKCE {
        var generator = SystemRandomNumberGenerator()
        return make(bytes: (0..<32).map { _ in UInt8.random(in: .min ... .max, using: &generator) })
    }

    public static func make(bytes: [UInt8]) -> PKCE {
        let verifier = base64url(Data(bytes))
        return PKCE(verifier: verifier, challenge: challenge(for: verifier))
    }

    public static func challenge(for verifier: String) -> String {
        base64url(Data(SHA256.hash(data: Data(verifier.utf8))))
    }

    static func base64url(_ data: Data) -> String {
        data.base64EncodedString()
            .replacingOccurrences(of: "+", with: "-")
            .replacingOccurrences(of: "/", with: "_")
            .replacingOccurrences(of: "=", with: "")
    }
}

/// The nonce Sign in with Apple binds into its identity token. Apple gets the SHA-256
/// hex; the server gets the raw value and checks the token's claim against its hash.
public enum AppleNonce {
    public static func make() -> (raw: String, hashed: String) {
        let raw = PKCE.make().verifier
        return (raw, hash(raw))
    }

    public static func hash(_ raw: String) -> String {
        SHA256.hash(data: Data(raw.utf8)).map { String(format: "%02x", $0) }.joined()
    }
}

/// What the app passes on from `ASAuthorizationAppleIDCredential`. Apple sends the name
/// only the first time someone signs in to the app.
public struct AppleCredential: Equatable, Sendable {
    public var identityToken: String
    public var authorizationCode: String?
    public var givenName: String?
    public var familyName: String?

    public init(identityToken: String, authorizationCode: String?, givenName: String?, familyName: String?) {
        self.identityToken = identityToken; self.authorizationCode = authorizationCode
        self.givenName = givenName; self.familyName = familyName
    }
}

/// Where Google sign-in lands: `scorebug://auth?status=ok&ticket=…`.
public enum SignInCallback: Equatable, Sendable {
    case ok(ticket: String)
    case cancelled
    case error

    public init?(url: URL) {
        guard let components = URLComponents(url: url, resolvingAgainstBaseURL: false),
              components.scheme?.lowercased() == ScorebugService.callbackScheme,
              components.host?.lowercased() == "auth" else { return nil }
        let items = components.queryItems ?? []
        func value(_ name: String) -> String? {
            let matches = items.filter { $0.name == name }
            return matches.count == 1 ? matches[0].value : nil
        }
        // Connecting a YouTube channel lands on the same URL with purpose=youtube.
        guard items.first(where: { $0.name == "purpose" }) == nil else { return nil }
        switch value("status") {
        case "ok":
            guard let ticket = value("ticket"), Self.isTicket(ticket) else { self = .error; return }
            self = .ok(ticket: ticket)
        case "cancelled": self = .cancelled
        default: self = .error
        }
    }

    /// The server issues 32 random bytes as base64url.
    static func isTicket(_ text: String) -> Bool {
        text.count == 43 && text.unicodeScalars.allSatisfy { base64url.contains($0) }
    }

    private static let base64url = CharacterSet(charactersIn: "ABCDEFGHIJKLMNOPQRSTUVWXYZabcdefghijklmnopqrstuvwxyz0123456789-_")
}

/// Eight-character team invite codes, the same alphabet as match codes.
public enum TeamInviteCode {
    public static let length = 8

    public static func normalize(_ input: String) -> String? {
        let code = input.uppercased().filter { !$0.isWhitespace && $0 != "-" }
        guard code.count == length, code.allSatisfy({ InviteCode.alphabet.contains($0) }) else { return nil }
        return code
    }
}

public enum AccountAccess: String, Codable, Sendable {
    case adult, teen, revoked, suspended
}

public struct AgeEnrollment: Encodable, Sendable {
    public let band: String
    public let code: String?
    public let accept = true
    public static let adult = Self(band: "adult", code: nil)
    public static func teen(code: String) -> Self { Self(band: "teen", code: code) }
}

public struct TeenApproval: Decodable, Identifiable, Sendable {
    public let id: String
    public let name: String?
    public let approvedAt: Double
}
