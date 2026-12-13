import Combine
import Foundation
import ScorebugCore

/// Live scoring for one match: tap a court half to score, undo, switch sides from the menu,
/// and the set-point confirmation flow. Used by the camera screen, the scorer screen and
/// (through the phone) the Watch.
///
/// Every change goes through the match's `OperationLog`, which keeps it and sends it in order with
/// or without a connection. A tap shows before the log has it: the board applies it to what it
/// shows, as the log will (`LogProjection`), then hands it to the log in tap order.
@MainActor final class ScoreboardModel: ObservableObject {
    enum Feedback: Equatable { case point, undo, setEnded, problem }

    @Published private(set) var snapshot: MatchSnapshot?
    @Published private(set) var layout: CourtLayout
    @Published private(set) var flow = SetPointFlow()
    /// How the last exchange with the server went.
    @Published private(set) var connection = Connection.offline
    /// Changes made here that the server hasn't confirmed yet.
    @Published private(set) var queued = 0
    /// Changes the server would not take ("Scored on another device while you were offline"),
    /// shown until `acknowledgeDiscarded()`.
    @Published private(set) var discarded: DiscardedOperations?
    /// A change this board refused, like ending a set nobody has won. Never a modal.
    @Published private(set) var problem: String?
    @Published private(set) var canUndo = false

    let gameId: String
    let deviceId: String
    /// The match's log (tests wait for its flush).
    let log: OperationLog
    var onLayoutChange: (CourtLayout) -> Void = { _ in }
    /// Fires after anything the Watch mirror shows changes.
    var onChange: () -> Void = {}
    var feedback: (Feedback) -> Void = { _ in }

    private enum Work: Equatable {
        /// A change, with when it was made (an upcoming match's start time until the log answers).
        case submit(MatchOperation, at: Date)
        case refresh
        case acknowledge
    }

    private var takeOverOnStart: Bool
    private var started = false
    /// Waiting for the log, in order. One task hands them over one at a time, so changes reach the
    /// log in tap order and its states arrive in the order it made them: none is ever older than
    /// what shows.
    private var work: [Work] = []
    private var draining: Task<Void, Never>?
    private var watchingFlush: Task<Void, Never>?
    private var flushAgain = false
    /// What shows, with its scoring state: the log's state plus changes still on their way to it.
    private var projection: ConfirmedMatch?

    /// `match` is shown until the log has a projection of its own (an ended match never does).
    init(gameId: String, deviceId: String, log: OperationLog, layout: CourtLayout, showing match: MatchSnapshot? = nil,
         takeOverOnStart: Bool = false) {
        self.gameId = gameId
        self.deviceId = deviceId
        self.log = log
        self.layout = layout
        self.takeOverOnStart = takeOverOnStart
        if let match { snapshot = match; flow.observe(match) }
    }

    // MARK: What the screens show

    var ownsScoring: Bool { snapshot.map { $0.scorer.deviceId == deviceId } ?? false }
    var isUpcoming: Bool { snapshot?.status == .upcoming }
    var isActive: Bool { snapshot?.status == .active }
    var isEnded: Bool { snapshot?.status == .ended }
    var canScore: Bool { isActive && ownsScoring }
    var scoringElsewhere: Bool { isActive && snapshot != nil && !ownsScoring }

    func team(on side: CourtSide) -> TeamSlot { layout.team(on: side) }
    func info(_ slot: TeamSlot) -> MatchTeam? { snapshot?.teams[slot] }
    /// "Cascade 14 Black vs Summit 14 Red", for sharing the watch link.
    var matchTitle: String? {
        guard let team1 = info(.team1)?.name, let team2 = info(.team2)?.name else { return nil }
        return "\(team1) vs \(team2)"
    }
    func points(_ slot: TeamSlot) -> Int { snapshot?.score.points(slot) ?? 0 }
    func sets(_ slot: TeamSlot) -> Int { snapshot?.score.sets(slot) ?? 0 }

    // MARK: Lifecycle

    /// Shows what the log holds, then syncs. A phone that just joined through an invite takes over
    /// scoring once.
    func start() async {
        guard !started else { await poll(); return }
        started = true
        await show()
        await poll()
        if takeOverOnStart, isActive, !ownsScoring {
            send(.takeOver)
            await saved()
        }
        takeOverOnStart = false
    }

    /// Shows the log's state without asking the server.
    func show() async {
        enqueue(.refresh)
        await saved()
    }

    /// Catches up with the server (another phone or the Watch may have scored) and sends what is
    /// queued. An ended match with nothing waiting is final: nothing to ask.
    func poll() async {
        guard !(isEnded && queued == 0 && discarded == nil) else { return }
        _ = await log.sync()
        await show()
    }

    func acknowledgeDiscarded() { enqueue(.acknowledge) }

    /// Returns once every change made so far is in the log (or refused), and shows its state. The
    /// log never waits on the network for that.
    func saved() async {
        while let draining { await draining.value }
    }

    // MARK: Scoring

    func tap(_ side: CourtSide) { point(layout.team(on: side)) }

    func point(_ team: TeamSlot) {
        guard canScore else {
            if scoringElsewhere { problem = "Another device is scoring. Tap Take over to score here." }
            return
        }
        feedback(.point)
        send(.awardPoint(side: team.side))
    }

    func undo() {
        guard canScore else { return }
        feedback(.undo)
        send(.undo)
    }

    func takeOver() {
        guard scoringElsewhere else { return }
        send(.takeOver)
    }

    /// Starts an upcoming match from this phone: it takes the seat, and the match goes on air.
    /// Returns once the board shows it started (or why not); the server hears when it can.
    func startMatch() async {
        guard snapshot == nil || isUpcoming else { return }
        send(.startMatch)
        await saved()
    }

    func swapSides() {
        layout.swap()
        onLayoutChange(layout)
        onChange()
    }

    // MARK: Set point

    /// "End set" (or "End match" when this set decides it).
    func confirmSetEnd() {
        guard let prompt = flow.prompt, canScore else { return }
        flow.decline() // hide at once; a refusal shows it again
        send(.endSet(winner: nil, overrideReason: nil))
        if prompt.decidesMatch { send(.endMatch(reason: "Match complete")) }
        onChange()
    }

    /// Keep playing: hide this set point until the score changes.
    func declineSetEnd() {
        flow.decline()
        onChange()
    }

    func undoFromPrompt() {
        flow.decline()
        undo()
        onChange()
    }

    func answerSwap(_ switching: Bool) {
        if switching { layout.swap(); onLayoutChange(layout) }
        flow.answerSwap()
        onChange()
    }

    /// Ends the set now, from the Watch: the team ahead wins it, even short of the target score
    /// (a time cap, or a tournament's own rules). A set the rules already decide ends as usual.
    func endSetNow() {
        guard canScore, let snapshot else { return }
        let home = snapshot.score.points(.team1), away = snapshot.score.points(.team2)
        guard home != away else { return }
        let winner: TeamSlot = home > away ? .team1 : .team2
        flow.decline()
        let decided = snapshot.pendingSetEnd != nil
        send(.endSet(winner: decided ? nil : winner.side, overrideReason: decided ? nil : "Ended by scorer"))
        if snapshot.score.sets(winner) + 1 >= (snapshot.rules.bestOf + 1) / 2 { send(.endMatch(reason: "Match complete")) }
        onChange()
    }

    /// Ends the match from the End button, taking over first if another device scores it.
    /// Returns once the board shows it ended; the server hears when it can.
    func endMatch(reason: String = "Ended by scorer") async {
        guard isActive else { return }
        if !ownsScoring { send(.takeOver) }
        send(.endMatch(reason: reason))
        await saved()
    }

    func handle(_ intent: WatchRemote.Intent) {
        switch intent {
        case .hello: onChange()
        case .point(let team): point(team)
        case .heldPoint: break // WatchBridge checks the original score before awarding the point.
        case .undo: if flow.prompt != nil { undoFromPrompt() } else { undo() }
        case .swapSides: swapSides()
        case .confirmSetEnd: confirmSetEnd()
        case .declineSetEnd: declineSetEnd()
        case .answerSwap(let switching): answerSwap(switching)
        case .endSet: endSetNow()
        case .endMatch: Task { await endMatch() }
        case .watchCamera: break // PhoneWatchLink answers this with camera frames; it never reaches scoring.
        case .acknowledgeDiscarded: acknowledgeDiscarded()
        case .startMatch: break // WatchBridge handles match selection & starting on MatchDayModel.
        case .takeOver: takeOver()
        }
    }

    // MARK: Sending

    /// Shows `operation` at once, applied to what shows as the log will apply it, then queues it
    /// for the log. One the rules refuse (`ScoringError`) shows why and is never queued. Before the
    /// log has shown a match it can score, the log decides alone.
    private func send(_ operation: MatchOperation) {
        problem = nil
        let at = Date()
        if let projection {
            do {
                let next = try LogProjection.advance(projection, by: operation, deviceId: deviceId, at: at)
                present(next, queued: queued + 1)
            } catch {
                refused(error)
                return
            }
        }
        work.append(.submit(operation, at: at))
        drain()
    }

    private func enqueue(_ next: Work) {
        if next == .refresh, work.last == .refresh { return }
        work.append(next)
        drain()
    }

    /// Hands the work to the log one item at a time, applying each answer as it comes. Never
    /// waits on the network: a submit only commits, and the flush runs in the log.
    private func drain() {
        guard draining == nil, !work.isEmpty else { return }
        let log = log
        draining = Task(priority: .userInitiated) {
            while !work.isEmpty {
                let next = work.removeFirst()
                var state: OperationLogState?
                do {
                    switch next {
                    case .submit(let operation, _):
                        state = try await log.submit(operation)
                        watchFlush()
                    case .refresh: state = await log.state()
                    case .acknowledge: state = try await log.acknowledgeDiscarded()
                    }
                } catch {
                    refused(error)
                    state = await log.state()
                }
                if let state { apply(state) }
            }
            draining = nil
        }
    }

    /// Shows the server's answer once the log's flush ends, and again after any flush that a later
    /// change started meanwhile.
    private func watchFlush() {
        guard watchingFlush == nil else { flushAgain = true; return }
        let log = log
        watchingFlush = Task {
            repeat {
                flushAgain = false
                await log.flushed()
                enqueue(.refresh)
            } while flushAgain
            watchingFlush = nil
        }
    }

    /// A state from the log, with the changes it doesn't have yet applied over it.
    private func apply(_ state: OperationLogState) {
        if connection != state.connection { connection = state.connection }
        if discarded != state.discarded {
            if state.discarded != nil { feedback(.problem) }
            discarded = state.discarded
        }
        guard let match = state.match, let scoring = state.scoring else {
            // Nothing the log can score (an ended match it never held): what shows stays.
            projection = nil
            if canUndo != state.canUndo { canUndo = state.canUndo }
            if queued != state.queued { queued = state.queued }
            onChange()
            return
        }
        var projected = ConfirmedMatch(snapshot: match, scoring: scoring)
        var unsaved = 0
        for case .submit(let operation, let at) in work {
            guard let next = try? LogProjection.advance(projected, by: operation, deviceId: deviceId, at: at) else { continue }
            projected = next
            unsaved += 1
        }
        present(projected, queued: state.queued + unsaved)
    }

    private func present(_ projected: ConfirmedMatch, queued: Int) {
        projection = projected
        show(projected.snapshot)
        let undoable = projected.snapshot.status == .active && projected.scoring.canUndo
            && projected.snapshot.scorer.deviceId == deviceId
        if canUndo != undoable { canUndo = undoable }
        if self.queued != queued { self.queued = queued }
        onChange()
    }

    /// Haptics fire on a real change only: a set more than what showed.
    private func show(_ match: MatchSnapshot) {
        guard match != snapshot else { return }
        let previousSets = snapshot?.completedSets.count
        snapshot = match
        flow.observe(match)
        if let previousSets, match.completedSets.count > previousSets { feedback(.setEnded) }
    }

    /// The rules refused the change (or this phone couldn't save it): nothing was queued.
    private func refused(_ error: Error) {
        feedback(.problem)
        if let refusal = error as? ScoringError {
            problem = FriendlyError.message(code: refusal.code, status: 409)
            if let snapshot, refusal.code == "set_not_won" || refusal.code == "tied_set" { flow.forgetDecline(snapshot) }
        } else {
            problem = FriendlyError.message(error)
        }
        onChange()
    }

    /// Plain-English summary of discarded offline changes, using the match's team short names.
    var discardedSummary: WatchRemote.DiscardedSummary? {
        guard let discarded else { return nil }
        let home = info(.team1)?.shortName ?? "Home"
        let away = info(.team2)?.shortName ?? "Away"
        return WatchRemote.DiscardedSummary(
            title: discarded.headline,
            detail: discarded.summary(home: home, away: away),
            count: discarded.operations.count,
            scoredElsewhere: discarded.reason == .scoredElsewhere
        )
    }

    /// What the paired Watch shows.
    var watchState: WatchRemote.State? {
        guard let snapshot else { return nil }
        let discardedSummary = discardedSummary
        let note: String? = if let discardedSummary {
            discardedSummary.scoredElsewhere ? "Scored elsewhere · check iPhone" : discardedSummary.title
        } else if scoringElsewhere {
            "Scoring on another device"
        } else if connection != .online {
            queued > 0 ? "Offline · \(queued) to sync" : "Offline"
        } else if queued > 0 {
            "Syncing · \(queued)"
        } else {
            nil
        }
        return WatchRemote.State(snapshot: snapshot, layout: layout, flow: flow, stream: stream,
                                 canScore: canScore, busy: queued > 0, note: note,
                                 connection: connection, queuedCount: queued, discarded: discardedSummary)
    }

    /// The team stream, for the Watch's live state and health.
    var stream: TeamStreamView? {
        didSet {
            if oldValue?.state != stream?.state || oldValue?.health != stream?.health
                || oldValue?.camera?.deviceName != stream?.camera?.deviceName {
                onChange()
            }
        }
    }
}
