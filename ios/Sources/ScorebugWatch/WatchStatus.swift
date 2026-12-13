import ScorebugCore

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

/// The score page surfaces stream failures even during a brief score sync.
struct WatchStatus {
    let showsPhoneAway: Bool
    let showsLinkIssues: Bool

    enum Footer: Equatable {
        case stream(String), warning(String), noSignal, phoneAway, discarded(String)
    }

    func footer(for state: WatchRemote.State, stream: WatchRemote.StreamInfo?) -> Footer {
        if showsPhoneAway { return .phoneAway }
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
