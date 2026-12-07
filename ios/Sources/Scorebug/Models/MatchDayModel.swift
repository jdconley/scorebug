import Combine
import Foundation
import ScorebugCore

/// A team's day: its schedule, its one stream, and the match being scored. Or, for a phone that
/// joined with a match code, just that match and the stream.
///
/// The selection follows the stream: the match on air, else the next one, unless the person picks
/// another. Once the selected match has started, `board` scores it.
@MainActor final class MatchDayModel: ObservableObject {
    enum Source: Equatable {
        /// A team member: the whole schedule, the stream controls their role allows.
        case team(TeamAccess, teamName: String, role: TeamRole)
        /// Match-code scoring of one match.
        case guest(MatchSession)
    }

    /// Non-ended matches in play order, then those that ended in the last day.
    @Published private(set) var matches: [MatchSnapshot] = []
    @Published private(set) var stream: TeamStreamView? { didSet { board?.stream = stream } }
    /// The format a new match starts from: the latest match's rules.
    @Published private(set) var defaultRules: MatchRules?
    /// The match picked by hand; nil follows the one on air, else the next.
    @Published private(set) var selectedID: String?
    /// Scores the selected match once it isn't upcoming.
    @Published private(set) var board: ScoreboardModel?
    /// A refusal, a connection problem, or a nudge ("Eagles vs Hawks is still going. End it?").
    @Published var problem: String?
    /// The server's clock at the last schedule read, to judge the camera's `lastSeenAt` by.
    private var serverTime: Date?
    /// Every local action counts as a change at its start and end (busy flipping), so a poll
    /// that overlaps one never overwrites what it did.
    @Published private(set) var busy = false { didSet { if busy != oldValue { localChanges += 1 } } }

    private(set) var source: Source
    /// Haptics and the Watch, for every board this model makes.
    var feedback: (ScoreboardModel.Feedback) -> Void = { _ in }
    /// Court sides changed on the board (a guest's are saved with its route).
    var onLayoutChange: (CourtLayout) -> Void = { _ in }

    private let clientFactory: AppModel.ClientFactory
    private let outbox: MatchOutbox
    /// False for the Schedule: it reads the day and starts or edits matches, but never joins one
    /// to keep a board (the scorer does).
    private let boards: Bool
    private let newID: () -> String
    private var credentials: [String: MatchCredential] = [:]
    private var layout: CourtLayout
    /// The poll under way, which a second caller waits for rather than starting another.
    private var refreshing: Task<Void, Never>?
    private var localChanges = 0
    private var sweptOutbox = false
    private var problemIsConnection = false
    /// Reused on retry so a lost reply can't create two matches.
    private var pendingCreationID: String?
    /// Bumped by every selection change, so a slow join never installs a board for an old one.
    private var selectionGeneration = 0
    private var settling: Task<Void, Never>?

    init(source: Source, clientFactory: @escaping AppModel.ClientFactory = { MatchHTTPClient(endpoint: $0) },
         outbox: MatchOutbox = .standard, boards: Bool = true,
         newID: @escaping () -> String = { UUID().uuidString.lowercased() }) {
        self.source = source
        self.clientFactory = clientFactory
        self.outbox = outbox
        self.boards = boards
        self.newID = newID
        if case .guest(let session) = source {
            layout = session.layout
            credentials[session.credential.gameId] = session.credential
        } else {
            layout = CourtLayout()
        }
    }

    // MARK: What the screens show

    var selected: MatchSnapshot? {
        if case .guest = source { return matches.first }
        if let selectedID, let match = matches.first(where: { $0.id == selectedID }) { return match }
        return onAir ?? next
    }

    var onAir: MatchSnapshot? { stream.flatMap { stream in matches.first { $0.isOnAir(in: stream) } } }
    var next: MatchSnapshot? { stream.flatMap { stream in matches.first { $0.isNext(in: stream) } } }

    var role: TeamRole? { if case .team(_, _, let role) = source { role } else { nil } }
    var teamName: String? { if case .team(_, let name, _) = source { name } else { nil } }
    var isOwner: Bool { role == .owner }
    /// Another phone is the camera while the stream runs: Camera asks before taking it over
    /// ("JD's iPhone is the camera. Take over?"). Nil when this phone is the camera, when no
    /// phone is (or none was heard from lately), and while the stream is off.
    var cameraToTakeOver: TeamCamera? {
        guard case .team(let access, _, _) = source else { return nil }
        return stream?.cameraInUse(otherThan: access.deviceId, at: serverTime ?? Date())
    }

    /// Owners end a stream that is starting or live.
    var canEndStream: Bool { isOwner && (stream?.state == .starting || stream?.state == .live) }

    /// The name and role arrive with `/v1/me`, after a relaunch restored the route.
    func updateTeam(name: String, role: TeamRole) {
        guard case .team(let access, _, _) = source else { return }
        source = .team(access, teamName: name, role: role)
    }

    // MARK: Reading

    /// The schedule and stream (or the guest's one match), then the selected match's board.
    /// Screens call this every 2 s while they show.
    func refresh() async {
        if let refreshing { await refreshing.value; return }
        let task = Task {
            await load()
            refreshing = nil
        }
        refreshing = task
        await task.value
    }

    /// A refresh that reads the server after now: one already under way may predate a change.
    private func refreshAfterNow() async {
        if let refreshing { await refreshing.value }
        await refresh()
    }

    private func load() async {
        if !sweptOutbox { sweptOutbox = true; outbox.sweep() }
        let issued = localChanges
        do {
            switch source {
            case .team(let access, _, _):
                let schedule = try await team(access).schedule(token: access.token)
                // Read before a local change finished: what it shows may undo that change.
                guard issued == localChanges else { return }
                apply(schedule)
            case .guest(let session):
                let response = try await client(session.endpoint).snapshot(credential: session.credential)
                guard issued == localChanges else { return }
                matches = [response.snapshot]
                stream = response.stream
                if response.snapshot.status == .ended { outbox.clear([response.snapshot.id]) }
            }
            if problemIsConnection { problem = nil; problemIsConnection = false }
        } catch {
            if problem == nil || problemIsConnection {
                problem = FriendlyError.message(error)
                problemIsConnection = true
            }
        }
        await settle()
    }

    func select(_ id: String?) {
        guard id != selectedID else { return }
        selectedID = id
        selectionGeneration += 1
        chainSettle()
    }

    /// Settles the board after any settle already under way, so a refresh never returns while a
    /// selection's board is still loading.
    private func settle() async { await chainSettle().value }

    @discardableResult private func chainSettle() -> Task<Void, Never> {
        let previous = settling
        let task = Task { [weak self] in
            await previous?.value
            await self?.settleBoard()
        }
        settling = task
        return task
    }

    private func apply(_ schedule: ScheduleResponse) {
        matches = schedule.matches
        stream = schedule.stream
        serverTime = schedule.serverTime
        defaultRules = schedule.defaultRules
        // An ended match's unsent command can't change it now: the server's score is final.
        outbox.clear(schedule.matches.filter { $0.status == .ended }.map(\.id))
        if let selectedID, !matches.contains(where: { $0.id == selectedID }) { self.selectedID = nil }
    }

    /// The board follows the selection: none for an upcoming match, the same one while the match
    /// stays selected, a new one (joining first) when another started match is picked.
    private func settleBoard() async {
        let generation = selectionGeneration
        guard boards, let match = selected, match.status != .upcoming else { board = nil; return }
        if let board, board.session.credential.gameId == match.id {
            board.stream = stream
            await board.start()
            return
        }
        guard let credential = await credential(for: match.id), generation == selectionGeneration,
              selected?.id == match.id, board?.session.credential.gameId != match.id else { return }
        let board = makeBoard(credential)
        self.board = board
        await board.start()
    }

    // MARK: Starting

    /// The match still going that starting the selected one would leave active: the scorer asks
    /// first ("End Eagles vs Hawks first?").
    var stillGoing: MatchSnapshot? {
        guard let selected, selected.status == .upcoming else { return nil }
        return matches.first { $0.status == .active && $0.id != selected.id }
    }

    /// Starts the selected upcoming match on this phone: it scores it, and it goes on air.
    /// `ending` another match ends that one first, and nothing starts if it doesn't end. The
    /// scorer asks before it starts, so this never nudges about a match left going.
    func startMatch(ending other: String? = nil) async {
        guard !busy, let match = selected, match.status == .upcoming else { return }
        if let other, let going = matches.first(where: { $0.id == other }), going.status == .active {
            await endMatch(other)
            guard matches.first(where: { $0.id == other })?.status != .active else {
                if problem == nil { problem = "Couldn't end \(going.title). Try again." }
                return
            }
            guard selected?.id == match.id else { return }
        }
        busy = true; problem = nil; problemIsConnection = false
        defer { busy = false }
        guard let credential = await credential(for: match.id) else { return }
        let board = board?.session.credential.gameId == match.id ? board! : makeBoard(credential)
        self.board = board
        await board.startMatch()
        guard let started = board.snapshot, started.status != .upcoming else {
            problem = board.problem ?? "Couldn't start the match. Try again."
            self.board = nil
            return
        }
        replace(started)
        busy = false
        await refreshAfterNow()
    }

    /// "Start now": a new match, created started on this phone.
    @discardableResult func newMatchNow(_ draft: NewMatchDraft, court: String? = nil, tournament: String? = nil) async -> Bool {
        guard case .team(let access, _, _) = source, !busy else { return false }
        guard draft.isValid else { problem = draft.issues.first?.message; return false }
        busy = true; problem = nil; problemIsConnection = false
        defer { busy = false }
        guard let created = await create(draft, access: access, start: true, court: court, tournament: tournament) else { return false }
        credentials[created.snapshot.id] = created.credential
        selectedID = nil
        selectionGeneration += 1
        matches.removeAll { $0.id == created.snapshot.id }
        matches.insert(created.snapshot, at: 0)
        if boards { board = makeBoard(created.credential) }
        await afterStarting(created.snapshot.id)
        return true
    }

    private func afterStarting(_ id: String) async {
        busy = false
        await refreshAfterNow()
        if let other = matches.first(where: { $0.status == .active && $0.id != id }) {
            problem = "\(other.title) is still going. End it?"
        }
    }

    /// Ends another match still going (the nudge's "End it").
    func endMatch(_ id: String) async {
        guard !busy, let match = matches.first(where: { $0.id == id }), match.status == .active else { return }
        if let board, board.session.credential.gameId == id {
            await board.endMatch()
            await refresh()
            return
        }
        busy = true; problem = nil; problemIsConnection = false
        defer { busy = false }
        guard let credential = await credential(for: id), let endpoint = endpoint else { return }
        let coordinator = MatchCommandCoordinator(client: client(endpoint), credential: credential,
                                                  endpointScope: "\(endpoint)|end", store: MemoryPendingCommandStore())
        do {
            var state = try await coordinator.refresh()
            if state.snapshot?.scorer.deviceId != credential.deviceId { state = try await coordinator.submit(.takeOver) }
            if state.snapshot?.status == .active { state = try await coordinator.submit(.endMatch(reason: "Ended by scorer")) }
            if let outcome = state.outcome, !outcome.accepted { problem = FriendlyError.message(code: outcome.error, status: 409) }
        } catch {
            problem = FriendlyError.message(error)
        }
        busy = false
        await refresh()
    }

    // MARK: Schedule

    /// Adds a match to the schedule (`editing` nil) or changes an upcoming one.
    @discardableResult func save(_ draft: NewMatchDraft, scheduledAt: Date?, court: String?, tournament: String?,
                                 editing id: String?) async -> Bool {
        guard case .team(let access, _, _) = source, !busy else { return false }
        guard draft.isValid else { problem = draft.issues.first?.message; return false }
        busy = true; problem = nil; problemIsConnection = false
        defer { busy = false }
        if let id {
            do {
                let edited = try await team(access).edit(id, draft.edit(scheduledAt: scheduledAt, tournament: tournament, court: court),
                                                         token: access.token)
                replace(edited)
            } catch {
                problem = FriendlyError.message(error)
                return false
            }
        } else {
            guard await create(draft, access: access, start: false, scheduledAt: scheduledAt, court: court,
                               tournament: tournament) != nil else { return false }
        }
        busy = false
        await refresh()
        return true
    }

    func delete(_ id: String) async {
        await run { access, team in
            try await team.delete(id, token: access.token)
            self.matches.removeAll { $0.id == id }
            if self.selectedID == id { self.select(nil) }
        }
    }

    /// Puts these upcoming matches in this order, after the others.
    func move(_ ids: [String]) async {
        await run { access, team in self.apply(try await team.reorder(ids, token: access.token)) }
    }

    private func create(_ draft: NewMatchDraft, access: TeamAccess, start: Bool, scheduledAt: Date? = nil,
                        court: String? = nil, tournament: String? = nil) async -> MatchSessionResponse? {
        let id = pendingCreationID ?? newID()
        pendingCreationID = id
        let creation = draft.creation(id: id, deviceId: access.deviceId, start: start, scheduledAt: scheduledAt,
                                      tournament: tournament, court: court)
        do {
            let response = try await team(access).create(creation, token: access.token)
            guard response.credential.gameId == id, response.snapshot.id == id,
                  response.credential.deviceId == access.deviceId else { throw MatchClientError.invalidResponse }
            pendingCreationID = nil
            return response
        } catch {
            if case MatchClientError.http(let status, _) = error, (400..<500).contains(status) { pendingCreationID = nil }
            problem = FriendlyError.message(error)
            return nil
        }
    }

    // MARK: Stream

    /// Any member. Needs no camera and no YouTube channel.
    func startStream() async {
        await run { access, team in
            do {
                self.stream = try await team.startStream(token: access.token)
            } catch let refusal as StreamRefusal {
                if refusal.code == "stream_live" { await self.reload(access, team); return }
                self.problem = self.message(refusal)
            }
        }
    }

    func endStream() async {
        guard canEndStream else { return }
        await run { access, team in self.stream = try await team.endStream(token: access.token) }
    }

    /// Two more hours past the safety cap. Owners only.
    func extendStream() async {
        guard isOwner else { return }
        await run { access, team in
            do {
                self.stream = try await team.extendStream(token: access.token)
            } catch MatchClientError.http(409, "stream_off") {
                await self.reload(access, team)
            }
        }
    }

    /// The camera, rather than the dead-time background, between matches. Owners only.
    func setShowCamera(_ on: Bool) async {
        guard isOwner else { return }
        await run { access, team in self.stream = try await team.setShowCamera(on, token: access.token) }
    }

    private func message(_ refusal: StreamRefusal) -> String {
        switch refusal.code {
        case "busy": "Scorebug is busy. Try again in a minute."
        case "youtube_needs_reconnect": isOwner ? "YouTube needs reconnecting." : "Ask your team owner to reconnect YouTube."
        case "youtube_live_disabled": "This YouTube channel can't stream yet."
        default: "Couldn't start the stream. Try again."
        }
    }

    private func reload(_ access: TeamAccess, _ team: MatchHTTPClient.TeamClient) async {
        if let schedule = try? await team.schedule(token: access.token) { apply(schedule) }
    }

    // MARK: Plumbing

    /// One team action at a time; any error becomes `problem`.
    private func run(_ work: (TeamAccess, MatchHTTPClient.TeamClient) async throws -> Void) async {
        guard case .team(let access, _, _) = source, !busy else { return }
        busy = true; problem = nil; problemIsConnection = false
        defer { busy = false }
        do {
            try await work(access, team(access))
        } catch MatchClientError.forbidden {
            problem = "Only a team owner can do that."
        } catch {
            problem = FriendlyError.message(error)
        }
    }

    private var endpoint: String? {
        switch source {
        case .team(let access, _, _): access.endpoint
        case .guest(let session): session.endpoint
        }
    }

    private func client(_ endpoint: String) -> MatchHTTPClient {
        clientFactory((try? ScoringEndpoint(endpoint)) ?? (try! ScoringEndpoint(ScorebugService.url.absoluteString)))
    }

    private func team(_ access: TeamAccess) -> MatchHTTPClient.TeamClient { client(access.endpoint).team(access.teamId) }

    /// This phone's score credential for a match: joined once per match. Nil (with `problem`) when that failed.
    private func credential(for id: String) async -> MatchCredential? {
        if let known = credentials[id] { return known }
        guard case .team(let access, _, _) = source else { return nil }
        do {
            let joined = try await team(access).join(id, deviceId: access.deviceId, token: access.token)
            guard joined.credential.gameId == id, joined.credential.deviceId == access.deviceId else {
                throw MatchClientError.invalidResponse
            }
            credentials[id] = joined.credential
            return joined.credential
        } catch {
            problem = FriendlyError.message(error)
            return nil
        }
    }

    private func makeBoard(_ credential: MatchCredential) -> ScoreboardModel {
        let endpoint = endpoint ?? ScorebugService.url.absoluteString
        var takeOver = false
        var startedAt = Date()
        if case .guest(let session) = source {
            // Take over once, right after joining with the code; a relaunch never steals scoring back.
            takeOver = Date().timeIntervalSince(session.startedAt) < 60
            startedAt = session.startedAt
        }
        let session = MatchSession(endpoint: endpoint, credential: credential, layout: layout, startedAt: startedAt)
        let board = ScoreboardModel(session: session, client: client(endpoint), pendingStore: outbox.store(for: credential.gameId), takeOverOnStart: takeOver)
        board.stream = stream
        board.feedback = { [weak self] in self?.feedback($0) }
        board.onLayoutChange = { [weak self] layout in
            self?.layout = layout
            self?.onLayoutChange(layout)
        }
        return board
    }

    private func replace(_ snapshot: MatchSnapshot) {
        if let index = matches.firstIndex(where: { $0.id == snapshot.id }) { matches[index] = snapshot }
    }
}

extension NewMatchDraft {
    /// The editor's starting point: the last match's opponent, colors and style, Team 1 as this
    /// team, and the team's latest format.
    static func next(for team: Team, last: NewMatchDraft?, defaultRules: MatchRules?) -> NewMatchDraft {
        var draft = last ?? NewMatchDraft()
        if draft.team1.trimmedName != team.name {
            // A different team than last time: Team 1 is this team, and the old Team 1 isn't its opponent.
            if draft.team2.trimmedName == team.name { draft.team2 = TeamDraft(color: TeamPalette.swatches[1].hex) }
            draft.team1 = TeamDraft(name: team.name, shortName: team.shortName, color: team.color.lowercased())
        }
        if let defaultRules { draft.format = MatchFormat(rules: defaultRules) }
        return draft
    }
}

/// In-memory scoring outbox for one-off commands (ending another match).
final class MemoryPendingCommandStore: PendingCommandStore, @unchecked Sendable {
    private let lock = NSLock()
    private var value: PendingMatchCommand?
    func load() throws -> PendingMatchCommand? { lock.withLock { value } }
    func save(_ pending: PendingMatchCommand?) throws { lock.withLock { value = pending } }
}
