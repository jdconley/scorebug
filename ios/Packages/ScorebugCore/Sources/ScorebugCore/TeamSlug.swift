import Foundation

/// A team's watch-link name, the part after `scorebug.live/`. The rule is the server's
/// `validSlug` (apps/control-plane/src/worker/slug.ts): keep the two in step.
public enum TeamSlug {
    public static let minLength = 3
    public static let maxLength = 40

    /// Paths the site serves; a team can never take one.
    public static let reserved: Set<String> = [
        "admin", "api", "app", "assets", "auth", "favicon.ico", "fonts", "healthz", "help", "invite", "join", "live",
        "login", "mcp", "media", "oauth", "privacy", "robots.txt", "signin", "static", "support", "team", "teams",
        "terms", "v1", "vendor", "watch", "well-known", "www",
    ]

    /// 3 to 40 lowercase letters and digits in words joined by single hyphens, not a reserved path.
    public static func isValid(_ slug: String) -> Bool {
        guard (minLength...maxLength).contains(slug.count), !reserved.contains(slug) else { return false }
        return slug.split(separator: "-", omittingEmptySubsequences: false).allSatisfy { word in
            !word.isEmpty && word.unicodeScalars.allSatisfy { ("a"..."z").contains($0) || ("0"..."9").contains($0) }
        }
    }

    /// The link as people read it: "scorebug.live/eagles-k3f9x".
    public static func linkText(_ url: URL) -> String {
        prefix(base: url) + url.path.drop { $0 == "/" }
    }

    /// The part before the slug: "scorebug.live/".
    public static func prefix(base: URL) -> String {
        (base.host ?? "") + (base.port.map { ":\($0)" } ?? "") + "/"
    }
}
