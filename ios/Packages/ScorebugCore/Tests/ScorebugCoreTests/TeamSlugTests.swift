import Foundation
import ScorebugCore
import XCTest

/// The same rule as the server's `validSlug` (apps/control-plane/src/worker/slug.ts).
final class TeamSlugTests: XCTestCase {
    func testValidSlugs() {
        for slug in ["eagles-k3f9x", "abc", "cascade-14-black", "a1b", String(repeating: "a", count: 40)] {
            XCTAssertTrue(TeamSlug.isValid(slug), slug)
        }
    }

    func testInvalidSlugs() {
        for slug in ["", "ab", String(repeating: "a", count: 41), "Eagles", "eagles_k3", "-eagles", "eagles-", "eagles--k3",
                     "eagles k3", "éagles", "eagles/k3"] {
            XCTAssertFalse(TeamSlug.isValid(slug), slug)
        }
    }

    func testReservedPathsAreNotValid() {
        for slug in ["admin", "api", "invite", "join", "watch", "well-known", "v1", "www", "robots.txt", "favicon.ico"] {
            XCTAssertFalse(TeamSlug.isValid(slug), slug)
        }
        XCTAssertTrue(TeamSlug.isValid("watch-eagles"))
    }

    func testLinkTextDropsTheScheme() throws {
        let team = TeamMembership(id: "t1", name: "Eagles", shortName: "EAGLES", color: "#2563EB", slug: "eagles-k3f9x", role: .owner)
        XCTAssertEqual(TeamSlug.linkText(team.watchURL(base: try XCTUnwrap(URL(string: "https://scorebug.live")))),
                       "scorebug.live/eagles-k3f9x")
        XCTAssertEqual(TeamSlug.linkText(team.watchURL(base: try XCTUnwrap(URL(string: "http://127.0.0.1:8797")))),
                       "127.0.0.1:8797/eagles-k3f9x")
        XCTAssertEqual(TeamSlug.prefix(base: try XCTUnwrap(URL(string: "https://scorebug.live"))), "scorebug.live/")
    }
}
