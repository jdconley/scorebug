import Foundation

/// App Store subscription product identifiers for Scorebug Team Streaming.
public enum SubscriptionProductID {
    public static let teamHDMonthly = "live.scorebug.app.team.hd.monthly"
    public static let teamHDYearly = "live.scorebug.app.team.hd.yearly"
    public static let teamProMonthly = "live.scorebug.app.team.pro.monthly"
    public static let teamProYearly = "live.scorebug.app.team.pro.yearly"

    public static let all: [String] = [
        teamHDMonthly,
        teamHDYearly,
        teamProMonthly,
        teamProYearly,
    ]

    public static func isPro(_ productId: String) -> Bool {
        productId == teamProMonthly || productId == teamProYearly
    }

    public static func isYearly(_ productId: String) -> Bool {
        productId == teamHDYearly || productId == teamProYearly
    }
}

/// Output video quality profile for a team live stream (`packages/protocol/src/billing.ts`).
public enum StreamVideoProfile: String, Codable, Equatable, Sendable, CaseIterable {
    case hd720 = "720p30"
    case fullHD1080 = "1080p30"

    public var height: Int {
        switch self {
        case .hd720: 720
        case .fullHD1080: 1080
        }
    }

    public var shortLabel: String {
        switch self {
        case .hd720: "720p"
        case .fullHD1080: "1080p"
        }
    }
}

/// The person's App Store streaming subscription entitlement, returned on `GET /v1/me` and
/// `POST /v1/me/subscription/sync` (mirroring `EntitlementView` in `packages/protocol/src/billing.ts`).
public struct EntitlementView: Codable, Equatable, Sendable {
    public enum Tier: String, Codable, Equatable, Sendable {
        case free, hd, pro
        /// A tier from a newer server.
        case unknown

        public init(from decoder: Decoder) throws {
            self = Self(rawValue: try decoder.singleValueContainer().decode(String.self)) ?? .unknown
        }
    }

    public enum Status: String, Codable, Equatable, Sendable {
        case active
        case grace
        case billingRetry = "billing_retry"
        case expired
        case revoked
        /// A status from a newer server.
        case unknown

        public init(from decoder: Decoder) throws {
            self = Self(rawValue: try decoder.singleValueContainer().decode(String.self)) ?? .unknown
        }
    }

    public enum Source: String, Codable, Equatable, Sendable {
        case apple, stripe, comp
        /// A source from a newer server.
        case unknown

        public init(from decoder: Decoder) throws {
            self = Self(rawValue: try decoder.singleValueContainer().decode(String.self)) ?? .unknown
        }
    }

    public var active: Bool
    public var tier: Tier
    public var status: Status?
    public var productId: String?
    public var expiresAt: Date?
    public var willRenew: Bool
    public var maxVideoProfile: StreamVideoProfile?
    public var source: Source?
    public var maxConcurrentStreams: Int?
    public var maxTeams: Int?
    public var planKey: String?

    public init(active: Bool, tier: Tier, status: Status? = nil, productId: String? = nil,
                expiresAt: Date? = nil, willRenew: Bool = false,
                maxVideoProfile: StreamVideoProfile? = nil, source: Source? = nil,
                maxConcurrentStreams: Int? = nil, maxTeams: Int? = nil, planKey: String? = nil) {
        self.active = active
        self.tier = tier
        self.status = status ?? (active ? .active : nil)
        self.productId = productId
        self.expiresAt = expiresAt
        self.willRenew = willRenew
        self.maxVideoProfile = maxVideoProfile ?? (tier == .pro ? .fullHD1080 : (tier == .hd ? .hd720 : nil))
        self.source = source
        self.maxConcurrentStreams = maxConcurrentStreams
        self.maxTeams = maxTeams
        self.planKey = planKey
    }

    /// True when this entitlement is an active App Store subscription managed in Apple Account settings.
    public var isAppleManaged: Bool {
        guard active else { return false }
        if let source { return source == .apple }
        return productId != nil
    }

    public var shortLabel: String {
        guard active else { return "Free" }
        let isClub = planKey?.lowercased().contains("club") == true
        switch tier {
        case .pro: return isClub ? "Club Pro · 1080p" : "Pro · 1080p"
        case .hd: return isClub ? "Club HD · 720p" : "HD · 720p"
        case .free, .unknown: return isClub ? "Club" : "Free"
        }
    }

    private enum CodingKeys: String, CodingKey {
        case active, tier, status, productId, expiresAt, autoRenew, willRenew, maxVideoProfile, source,
             maxConcurrentStreams, maxTeams, planKey
    }

    public init(from decoder: Decoder) throws {
        let container = try decoder.container(keyedBy: CodingKeys.self)
        tier = try container.decode(Tier.self, forKey: .tier)
        status = try container.decodeIfPresent(Status.self, forKey: .status)
        productId = try container.decodeIfPresent(String.self, forKey: .productId)
        expiresAt = try container.decodeFlexibleDateIfPresent(forKey: .expiresAt)
        willRenew = try container.decodeIfPresent(Bool.self, forKey: .autoRenew)
            ?? container.decodeIfPresent(Bool.self, forKey: .willRenew)
            ?? false
        maxVideoProfile = try container.decodeIfPresent(String.self, forKey: .maxVideoProfile)
            .flatMap(StreamVideoProfile.init(rawValue:))
        source = try container.decodeIfPresent(Source.self, forKey: .source)
        maxConcurrentStreams = try container.decodeIfPresent(Int.self, forKey: .maxConcurrentStreams)
        maxTeams = try container.decodeIfPresent(Int.self, forKey: .maxTeams)
        planKey = try container.decodeIfPresent(String.self, forKey: .planKey)
        if let explicit = try container.decodeIfPresent(Bool.self, forKey: .active) {
            active = explicit
        } else {
            let statusAllows = status == nil || status == .active || status == .grace
            active = (tier == .hd || tier == .pro) && statusAllows
        }
    }

    public func encode(to encoder: Encoder) throws {
        var container = encoder.container(keyedBy: CodingKeys.self)
        try container.encode(tier, forKey: .tier)
        try container.encode(status, forKey: .status)
        try container.encode(productId, forKey: .productId)
        try container.encodeServerDate(expiresAt, forKey: .expiresAt)
        try container.encode(willRenew, forKey: .autoRenew)
        try container.encode(maxVideoProfile?.rawValue, forKey: .maxVideoProfile)
        try container.encodeIfPresent(source, forKey: .source)
        try container.encodeIfPresent(maxConcurrentStreams, forKey: .maxConcurrentStreams)
        try container.encodeIfPresent(maxTeams, forKey: .maxTeams)
        try container.encodeIfPresent(planKey, forKey: .planKey)
    }
}

/// A team's effective streaming plan, returned on `GET /v1/teams/:teamId` and
/// `GET /v1/teams/:teamId/schedule` (mirroring `TeamPlanView` in `packages/protocol/src/billing.ts`).
public struct TeamPlanView: Codable, Equatable, Sendable {
    public enum Tier: String, Codable, Equatable, Sendable {
        case free, trial, hd, pro
        /// A tier from a newer server.
        case unknown

        public init(from decoder: Decoder) throws {
            self = Self(rawValue: try decoder.singleValueContainer().decode(String.self)) ?? .unknown
        }
    }

    public enum Source: String, Codable, Equatable, Sendable {
        case subscription, comp, trial, free
        /// A source from a newer server.
        case unknown

        public init(from decoder: Decoder) throws {
            self = Self(rawValue: try decoder.singleValueContainer().decode(String.self)) ?? .unknown
        }
    }

    public var tier: Tier
    public var source: Source?
    public var canStream: Bool
    public var maxVideoProfile: StreamVideoProfile
    public var trialAvailable: Bool
    public var compUntil: Date?
    public var expiresAt: Date?
    public var maxConcurrentStreams: Int?
    public var maxTeams: Int?
    public var planKey: String?

    public init(tier: Tier, source: Source? = nil, canStream: Bool, maxVideoProfile: StreamVideoProfile,
                trialAvailable: Bool, compUntil: Date? = nil, expiresAt: Date? = nil,
                maxConcurrentStreams: Int? = nil, maxTeams: Int? = nil, planKey: String? = nil) {
        self.tier = tier
        self.source = source
        self.canStream = canStream
        self.maxVideoProfile = maxVideoProfile
        self.trialAvailable = trialAvailable
        self.compUntil = compUntil
        self.expiresAt = expiresAt
        self.maxConcurrentStreams = maxConcurrentStreams
        self.maxTeams = maxTeams
        self.planKey = planKey
    }

    private enum CodingKeys: String, CodingKey {
        case tier, source, canStream, maxVideoProfile, trialAvailable, compUntil, expiresAt,
             maxConcurrentStreams, maxTeams, planKey
    }

    public init(from decoder: Decoder) throws {
        let container = try decoder.container(keyedBy: CodingKeys.self)
        tier = try container.decode(Tier.self, forKey: .tier)
        source = try container.decodeIfPresent(Source.self, forKey: .source)
        canStream = try container.decode(Bool.self, forKey: .canStream)
        maxVideoProfile = try container.decodeIfPresent(String.self, forKey: .maxVideoProfile)
            .flatMap(StreamVideoProfile.init(rawValue:)) ?? .hd720
        trialAvailable = try container.decodeIfPresent(Bool.self, forKey: .trialAvailable) ?? false
        compUntil = try container.decodeFlexibleDateIfPresent(forKey: .compUntil)
        expiresAt = try container.decodeFlexibleDateIfPresent(forKey: .expiresAt)
        maxConcurrentStreams = try container.decodeIfPresent(Int.self, forKey: .maxConcurrentStreams)
        maxTeams = try container.decodeIfPresent(Int.self, forKey: .maxTeams)
        planKey = try container.decodeIfPresent(String.self, forKey: .planKey)
    }

    public func encode(to encoder: Encoder) throws {
        var container = encoder.container(keyedBy: CodingKeys.self)
        try container.encode(tier, forKey: .tier)
        try container.encodeIfPresent(source, forKey: .source)
        try container.encode(canStream, forKey: .canStream)
        try container.encode(maxVideoProfile.rawValue, forKey: .maxVideoProfile)
        try container.encode(trialAvailable, forKey: .trialAvailable)
        try container.encodeServerDate(compUntil, forKey: .compUntil)
        try container.encodeServerDate(expiresAt, forKey: .expiresAt)
        try container.encodeIfPresent(maxConcurrentStreams, forKey: .maxConcurrentStreams)
        try container.encodeIfPresent(maxTeams, forKey: .maxTeams)
        try container.encodeIfPresent(planKey, forKey: .planKey)
    }
}
