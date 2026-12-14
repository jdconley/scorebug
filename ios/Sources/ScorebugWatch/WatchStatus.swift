import Foundation
import ScorebugCore

/// Persists the last live envelope this Watch actually received so relaunches show the Watch's
/// own last-known state while updating, instead of stale WatchConnectivity applicationContext
/// or an empty idle screen.
struct WatchEnvelopeCache {
    private struct Record: Codable {
        var envelope: WatchRemote.Envelope
        var savedAt: Date
    }

    static let defaultKey = "scorebug.watch.lastEnvelope.v1"
    static let defaultMaxAge: TimeInterval = 12 * 60 * 60

    private let defaults: UserDefaults
    private let key: String
    private let maxAge: TimeInterval

    init(defaults: UserDefaults = .standard, key: String = defaultKey, maxAge: TimeInterval = defaultMaxAge) {
        self.defaults = defaults
        self.key = key
        self.maxAge = maxAge
    }

    func load(now: Date = Date()) -> WatchRemote.Envelope? {
        guard let data = defaults.data(forKey: key),
              let record = try? JSONDecoder().decode(Record.self, from: data) else { return nil }
        guard now.timeIntervalSince(record.savedAt) <= maxAge else { return nil }
        guard record.envelope.state.map({ $0.version == WatchRemote.version }) ?? true else { return nil }
        var envelope = record.envelope
        envelope.heldPointAccepted = nil
        return envelope
    }

    func save(_ envelope: WatchRemote.Envelope, now: Date = Date()) {
        var clean = envelope
        clean.heldPointAccepted = nil
        guard let data = try? JSONEncoder().encode(Record(envelope: clean, savedAt: now)) else { return }
        defaults.set(data, forKey: key)
    }

    func clear() {
        defaults.removeObject(forKey: key)
    }
}

/// At most one point can wait for reachability. The deadline belongs to the tap,
/// independent of the scene phase or how many times the Watch wakes.
struct WatchPointBuffer {
    enum Result: Equatable { case waiting, expired, send(WatchRemote.HeldPoint) }
    private var point: WatchRemote.HeldPoint?
    private(set) var deadline: ContinuousClock.Instant?

    mutating func hold(_ point: WatchRemote.HeldPoint, at now: ContinuousClock.Instant) {
        guard self.point == nil else { return }
        self.point = point
        deadline = now + .seconds(4)
    }

    mutating func take(reachable: Bool, at now: ContinuousClock.Instant) -> Result {
        guard let point, let deadline, reachable || now >= deadline else { return .waiting }
        // Consume before dispatch. A lost reply must never trigger a second award.
        self.point = nil
        self.deadline = nil
        return now < deadline ? .send(point) : .expired
    }
}

/// The score page surfaces stream failures even during a brief score sync, and shows
/// `Updating…` while waking or loading until the iPhone confirms the current state.
struct WatchStatus {
    let showsPhoneAway: Bool
    let showsLinkIssues: Bool
    let isUpdating: Bool

    init(showsPhoneAway: Bool, showsLinkIssues: Bool, isUpdating: Bool = false) {
        self.showsPhoneAway = showsPhoneAway
        self.showsLinkIssues = showsLinkIssues
        self.isUpdating = isUpdating
    }

    enum Footer: Equatable {
        case updating, stream(String), warning(String), noSignal, phoneAway, discarded(String)
    }

    func footer(for state: WatchRemote.State, stream: WatchRemote.StreamInfo?) -> Footer {
        if showsPhoneAway { return .phoneAway }
        if isUpdating { return .updating }
        if let discarded = state.discarded {
            return .discarded(discarded.scoredElsewhere ? "Scored elsewhere" : discarded.title)
        }
        let phase = stream?.state ?? (state.isLive ? .live : .off)
        if phase == .live {
            switch stream?.health ?? state.streamHealth {
            case .offline, nil: return .noSignal
            case .poor: return .warning("Poor stream")
            case .good, .fair: break
            case .unknown: return .stream("Signal unknown")
            }
        }
        if !state.canScore { return .warning("Other device scoring") }
        if showsLinkIssues {
            if state.queuedCount > 0 { return .warning("\(state.queuedCount) to sync") }
            if state.connection != .online { return .warning("Score sync offline") }
        }
        switch phase {
        case .live: return .stream("Live")
        case .starting: return .stream("Stream starting")
        case .ending: return .stream("Stream ending")
        case .off, .unknown: return .stream("Stream off")
        }
    }
}
