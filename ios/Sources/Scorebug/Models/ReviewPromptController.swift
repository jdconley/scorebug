import Foundation

/// Persisted App Store review-prompt counters and cooldown state.
struct ReviewPromptState: Codable, Equatable {
    var completedEventKeys: [String] = []
    var completedCount: Int = 0
    var lastPromptedAt: Date?
    var lastPromptedVersion: String?
}

/// Decides when to ask the user for an App Store rating via StoreKit's `requestReview`.
///
/// Positive moments (completing a match, saving a match recording to Photos, or cleanly ending a
/// live stream) are recorded immediately, but the prompt is only surfaced once the user returns to
/// an idle Home screen — never mid-match, mid-recording, or over an error.
@MainActor final class ReviewPromptController: ObservableObject {
    enum Milestone: Equatable {
        case matchCompleted(id: String)
        case recordingSaved(id: String)
        case streamEnded(id: String)

        var eventKey: String {
            switch self {
            case .matchCompleted(let id): "match:\(id)"
            case .recordingSaved(let id): "recording:\(id)"
            case .streamEnded(let id): "stream:\(id)"
            }
        }
    }

    static let appStoreID = "6835267544"
    static let writeReviewURL = URL(string: "https://apps.apple.com/app/id\(appStoreID)?action=write-review")!
    static let minimumMilestones = 2
    static let cooldownInterval: TimeInterval = 90 * 24 * 60 * 60
    private static let maxTrackedKeys = 50

    @Published private(set) var hasPendingOpportunity = false

    private let preferences: AppPreferences
    private let now: () -> Date
    private let appVersion: () -> String
    private let suppressed: () -> Bool

    init(
        preferences: AppPreferences,
        now: @escaping () -> Date = Date.init,
        appVersion: @escaping () -> String = {
            Bundle.main.object(forInfoDictionaryKey: "CFBundleShortVersionString") as? String ?? "1.0"
        },
        suppressed: @escaping () -> Bool = ReviewPromptController.defaultSuppressed
    ) {
        self.preferences = preferences
        self.now = now
        self.appVersion = appVersion
        self.suppressed = suppressed
    }

    /// Never show system review sheets during automated UI tests or App Store media capture.
    nonisolated static func defaultSuppressed() -> Bool {
        let env = ProcessInfo.processInfo.environment
        let keys = ["SCOREBUG_STORE_MEDIA", "SCOREBUG_STORE_PREVIEW", "SCOREBUG_TEST_TOUR",
                    "SCOREBUG_TEST_RESET", "XCTestConfigurationFilePath"]
        return keys.contains { key in
            guard let value = env[key] else { return false }
            return !value.isEmpty
        }
    }

    /// Records a completed positive moment. Deduplicates repeated notifications for the same match
    /// or recording so reopening an ended match never double-counts.
    func record(_ milestone: Milestone) {
        guard !suppressed() else { return }
        let key = milestone.eventKey
        guard !key.hasSuffix(":") else { return }
        var state = preferences.reviewPromptState
        guard !state.completedEventKeys.contains(key) else { return }
        state.completedEventKeys.append(key)
        if state.completedEventKeys.count > Self.maxTrackedKeys {
            state.completedEventKeys.removeFirst(state.completedEventKeys.count - Self.maxTrackedKeys)
        }
        state.completedCount += 1
        preferences.reviewPromptState = state
        if isEligible(state) {
            hasPendingOpportunity = true
        }
    }

    /// True when a fresh milestone happened and neither the version gate nor the 90-day cooldown blocks prompting.
    var isReadyToPrompt: Bool {
        guard hasPendingOpportunity, !suppressed() else { return false }
        return isEligible(preferences.reviewPromptState)
    }

    /// Marks the prompt as consumed and returns `true` if the caller should invoke `requestReview()`.
    @discardableResult func consumeIfReady() -> Bool {
        guard isReadyToPrompt else { return false }
        hasPendingOpportunity = false
        var state = preferences.reviewPromptState
        state.lastPromptedAt = now()
        state.lastPromptedVersion = appVersion()
        preferences.reviewPromptState = state
        return true
    }

    private func isEligible(_ state: ReviewPromptState) -> Bool {
        guard state.completedCount >= Self.minimumMilestones else { return false }
        let version = appVersion()
        if state.lastPromptedVersion == version { return false }
        if let last = state.lastPromptedAt, now().timeIntervalSince(last) < Self.cooldownInterval {
            return false
        }
        return true
    }
}
