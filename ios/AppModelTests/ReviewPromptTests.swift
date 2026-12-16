import Foundation
import XCTest

@MainActor
final class ReviewPromptTests: XCTestCase {
    private var suiteName: String!
    private var defaults: UserDefaults!
    private var preferences: AppPreferences!

    override func setUp() {
        super.setUp()
        suiteName = "ReviewPromptTests.\(UUID().uuidString)"
        defaults = UserDefaults(suiteName: suiteName)!
        preferences = AppPreferences(defaults: defaults)
    }

    override func tearDown() {
        defaults.removePersistentDomain(forName: suiteName)
        super.tearDown()
    }

    func testWaitsForTwoDistinctMilestonesBeforePrompting() {
        var now = Date(timeIntervalSince1970: 1_700_000_000)
        let controller = ReviewPromptController(
            preferences: preferences,
            now: { now },
            appVersion: { "1.0.2" },
            suppressed: { false }
        )

        controller.record(.matchCompleted(id: "m1"))
        XCTAssertFalse(controller.isReadyToPrompt)
        XCTAssertFalse(controller.consumeIfReady())

        // Duplicate event for the same match does not double-count.
        controller.record(.matchCompleted(id: "m1"))
        XCTAssertFalse(controller.isReadyToPrompt)
        XCTAssertEqual(preferences.reviewPromptState.completedCount, 1)

        // Second distinct milestone makes the prompt ready.
        controller.record(.recordingSaved(id: "Saved to Photos: Wildcats vs Mustangs"))
        XCTAssertEqual(preferences.reviewPromptState.completedCount, 2)
        XCTAssertTrue(controller.isReadyToPrompt)
        XCTAssertTrue(controller.consumeIfReady())
        XCTAssertFalse(controller.isReadyToPrompt)
        XCTAssertFalse(controller.consumeIfReady())
        XCTAssertEqual(preferences.reviewPromptState.lastPromptedVersion, "1.0.2")
        XCTAssertEqual(preferences.reviewPromptState.lastPromptedAt, now)
        now.addTimeInterval(10)
    }

    func testBlocksSameVersionAndEnforcesNinetyDayCooldown() {
        var now = Date(timeIntervalSince1970: 1_700_000_000)
        var version = "1.0.2"
        let controller = ReviewPromptController(
            preferences: preferences,
            now: { now },
            appVersion: { version },
            suppressed: { false }
        )

        controller.record(.matchCompleted(id: "m1"))
        controller.record(.matchCompleted(id: "m2"))
        XCTAssertTrue(controller.consumeIfReady())

        // Same version even after 100 days does not prompt again.
        now.addTimeInterval(100 * 24 * 60 * 60)
        controller.record(.matchCompleted(id: "m3"))
        XCTAssertFalse(controller.isReadyToPrompt)

        // New version within 90 days of the last prompt is still blocked by cooldown.
        now = Date(timeIntervalSince1970: 1_700_000_000 + 30 * 24 * 60 * 60)
        version = "1.1.0"
        controller.record(.streamEnded(id: "team1:1"))
        XCTAssertFalse(controller.isReadyToPrompt)

        // New version past 90 days prompts on the next milestone.
        now = Date(timeIntervalSince1970: 1_700_000_000 + 91 * 24 * 60 * 60)
        controller.record(.matchCompleted(id: "m4"))
        XCTAssertTrue(controller.isReadyToPrompt)
        XCTAssertTrue(controller.consumeIfReady())
        XCTAssertEqual(preferences.reviewPromptState.lastPromptedVersion, "1.1.0")
    }

    func testSuppressedDuringAutomatedTests() {
        let controller = ReviewPromptController(
            preferences: preferences,
            now: Date.init,
            appVersion: { "1.0.2" },
            suppressed: { true }
        )

        controller.record(.matchCompleted(id: "m1"))
        controller.record(.matchCompleted(id: "m2"))
        XCTAssertFalse(controller.isReadyToPrompt)
        XCTAssertFalse(controller.consumeIfReady())
        XCTAssertEqual(preferences.reviewPromptState.completedCount, 0)
    }
}
