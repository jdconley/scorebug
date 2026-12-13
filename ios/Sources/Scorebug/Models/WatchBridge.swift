import Combine
import Foundation
import ScorebugCore

/// Phone-side bridge between `MatchDayModel` / `ScoreboardModel` and the Apple Watch.
///
/// Kept apart from `WCSession` (like `WatchFrameRelay`) so envelope assembly, deduplication,
/// identity-checked unfollow, and intent routing are unit-tested on macOS in `ScorebugModelTests`.
@MainActor final class WatchBridge {
    private let sendEnvelope: (WatchRemote.Envelope) -> Bool
    private let onCameraRequested: () -> Void
    private let onStopCamera: () -> Void
    private let now: () -> Date

    private(set) weak var day: MatchDayModel?
    private(set) weak var board: ScoreboardModel?
    private var latestMatches: [MatchSnapshot] = []
    private var latestStream: TeamStreamView?
    private var cancellables: Set<AnyCancellable> = []
    private var lastSent: WatchRemote.Payload?

    /// `sendEnvelope` delivers an envelope to WatchConnectivity and returns true when a Watch
    /// is installed or reachable (so `lastSent` only caches delivered payloads).
    init(sendEnvelope: @escaping (WatchRemote.Envelope) -> Bool,
         onCameraRequested: @escaping () -> Void = {},
         onStopCamera: @escaping () -> Void = {},
         now: @escaping () -> Date = Date.init) {
        self.sendEnvelope = sendEnvelope
        self.onCameraRequested = onCameraRequested
        self.onStopCamera = onStopCamera
        self.now = now
    }

    /// Follows a scorer or camera screen's day; nil when the screen goes.
    func follow(_ day: MatchDayModel?) {
        onStopCamera()
        cancellables.removeAll()
        board?.onChange = {}
        board = nil
        self.day = day
        latestMatches = day?.matches ?? []
        latestStream = day?.stream

        guard let day else {
            pushIfChanged()
            return
        }

        // Combine `@Published` publishers fire on `willSet`; capture incoming values directly
        // so `envelope()` never reads stale properties.
        day.$matches.dropFirst().sink { [weak self] matches in
            self?.latestMatches = matches
            self?.pushIfChanged()
        }.store(in: &cancellables)

        day.$stream.dropFirst().sink { [weak self] stream in
            self?.latestStream = stream
            self?.pushIfChanged()
        }.store(in: &cancellables)

        day.$board.dropFirst().sink { [weak self] board in
            self?.attach(board)
        }.store(in: &cancellables)

        attach(day.board)
    }

    /// Detaches only if `day` is still the followed model, so an outgoing screen's `onDisappear`
    /// never clobbers an incoming screen's `follow(_:)`.
    func unfollow(_ day: MatchDayModel) {
        guard self.day === day else { return }
        follow(nil)
    }

    /// Re-sends the current envelope regardless of deduplication (e.g. after WCSession activation
    /// or reachability change).
    func forcePush() {
        lastSent = nil
        pushIfChanged()
    }

    /// Snapshot of everything the Watch currently needs: active board (if any), stream summary,
    /// and today's non-ended matches.
    func envelope() -> WatchRemote.Envelope {
        guard let day else {
            return WatchRemote.Envelope(state: nil, stream: nil, matches: [], hasDay: false,
                                        sentAt: now().timeIntervalSince1970)
        }
        let isTeam: Bool = if case .team = day.source { true } else { false }
        let streamInfo = WatchRemote.StreamInfo(stream: latestStream, canWatchCamera: isTeam)
        let matchItems: [WatchRemote.MatchItem]
        if isTeam {
            let nonEnded = latestMatches.filter { $0.status != .ended }
            let nextId = latestStream?.nextMatchId ?? nonEnded.first(where: { $0.status == .upcoming })?.id
            matchItems = nonEnded.prefix(20).map {
                WatchRemote.MatchItem(snapshot: $0, stream: latestStream, isNext: $0.id == nextId)
            }
        } else {
            matchItems = []
        }
        return WatchRemote.Envelope(state: board?.watchState, stream: streamInfo, matches: matchItems,
                                    hasDay: true, sentAt: now().timeIntervalSince1970)
    }

    /// Routes an intent from the Watch and returns the immediate envelope reply.
    @discardableResult
    func handle(_ intent: WatchRemote.Intent) -> WatchRemote.Envelope {
        switch intent {
        case .heldPoint(let point):
            let before = board?.watchState
            if point.matches(before) { board?.point(point.team) }
            var reply = envelope()
            // The board projects a successful award synchronously, even while offline.
            if let before, let after = reply.state {
                reply.heldPointAccepted = after.team(for: point.team).points == before.team(for: point.team).points + 1
            } else {
                reply.heldPointAccepted = false
            }
            return reply
        case .watchCamera:
            onCameraRequested()
        case .startMatch(let matchId):
            handleStartMatch(matchId)
        case .hello:
            board?.handle(.hello)
        default:
            board?.handle(intent)
        }
        return envelope()
    }

    private func handleStartMatch(_ matchId: String) {
        guard let day else { return }
        let match = latestMatches.first(where: { $0.id == matchId }) ?? day.matches.first(where: { $0.id == matchId })
        guard let match, match.status != .ended else { return }
        day.select(matchId)
        if match.status == .upcoming {
            Task { @MainActor [weak day] in
                await day?.startMatch(ending: nil)
            }
        }
    }

    private func attach(_ board: ScoreboardModel?) {
        if board !== self.board {
            self.board?.onChange = {}
            self.board = board
            board?.onChange = { [weak self] in self?.pushIfChanged() }
        }
        pushIfChanged()
    }

    private func pushIfChanged() {
        let env = envelope()
        guard env.payload != lastSent else { return }
        if sendEnvelope(env) { lastSent = env.payload }
    }
}
