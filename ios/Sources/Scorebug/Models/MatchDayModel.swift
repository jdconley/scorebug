import Combine
import Foundation
import ScorebugCore

/// A team's day: its schedule, its one stream, and the match being scored. Or, for a phone that
/// joined with a match code, just that match and the stream.
///
/// The selection follows the stream: the match on air, else the next one, unless the person picks
/// another. Once the selected match has started, `board` scores it.
///
/// Scoring works offline: the team's last schedule is kept on disk, every change goes through the
/// match's operation log (`MatchOutbox`), and what the server hasn't heard yet shows over what it
/// says until it has.
@MainActor final class MatchDayModel: ObservableObject {
    enum Source: Equatable {
        /// A team member: the whole schedule, the stream controls their role allows.
        case team(TeamAccess, teamName: String, role: TeamRole)
        /// Match-code scoring of one match.
        case guest(MatchSession)
    }

    enum PaywallPrompt: Equatable, Identifiable {
        case subscribe
        case upgradeToPro
        var id: Self { self }
    }

    /// Non-ended matches in play order, then those that ended in the last day.
    @Published private(set) var matches: [MatchSnapshot] = []
    @Published private(set) var stream: TeamStreamView? { didSet { board?.stream = stream } }
    /// The team's streaming plan; nil on older servers or before the first schedule read.
    @Published private(set) var plan: TeamPlanView?
    /// Set when an owner tries to start a stream that requires a subscription or Pro upgrade.
    @Published var paywallPrompt: PaywallPrompt?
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
    /// The server's clock minus this phone's, for changes made before the next read.
    private var serverOffset: TimeInterval?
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
    private var layout: CourtLayout
    /// Made on first use, for every request this model and its logs make.
    private var guestSession: String?
    private var scoringToken: String? {
        if case .team(let access, _, _) = source { return access.token }
        return guestSession
    }
    private lazy var matchClient: MatchHTTPClient = clientFactory(
        (try? ScoringEndpoint(endpoint)) ?? (try! ScoringEndpoint(ScorebugService.url.absoluteString))).scoringSession(scoringToken)
    /// The team's day as last shown, on disk too.
    private var remembered: ScheduleCache.Day?
    /// The poll under way, which a second caller waits for rather than starting another.
    private var refreshing: Task<Void, Never>?
    private var localChanges = 0
    /// True when `problem` came from a failed schedule/snapshot fetch (offline), so screens that
    /// already show an offline badge don't repeat it as a separate error banner.
    @Published private(set) var problemIsConnection = false
    /// Reused on retry so a lost reply can't create two matches.
    private var pendingCreationID: String?
    /// Bumped by every selection change, so a slow join never installs a board for an old one.
    private var selectionGeneration = 0
    private var settling: Task<Void, Never>?
    /// A match pinned automatically when it ended remotely (e.g. from Apple Watch or another
    /// scorer), so the post-match recap card stays visible until dismissed or a new match starts.
    private var autoPinnedEndedID: String?

    init(source: Source, guestSession: String? = nil, clientFactory: @escaping AppModel.ClientFactory = { MatchHTTPClient(endpoint: $0) },
         outbox: MatchOutbox = .standard, boards: Bool = true,
         newID: @escaping () -> String = { UUID().uuidString.lowercased() }) {
        self.source = source
        self.guestSession = guestSession
        self.clientFactory = clientFactory
        self.outbox = outbox
        self.boards = boards
        self.newID = newID
        if case .guest(let session) = source {
            layout = session.layout
        } else {
            layout = CourtLayout()
        }
    }

    // MARK: What the screens show

    var selected: MatchSnapshot? {
        if case .guest = source { return matches.first }
        if let selectedID, let match = matches.first(where: { $0.id == selectedID }) { return match }
        // A phone that has never read the stream (offline since install) scores what it started.
        guard stream != nil else { return matches.first { $0.status != .ended } }
        return onAir ?? next
    }

    var onAir: MatchSnapshot? { stream.flatMap { stream in matches.first { $0.isOnAir(in: stream) } } }
    var next: MatchSnapshot? { stream.flatMap { stream in matches.first { $0.isNext(in: stream) } } }
    /// The next scheduled match to play, even while `selected` is pinned to a finished match.
    var nextUpcoming: MatchSnapshot? { next ?? matches.first { $0.status == .upcoming } }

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
        outbox.sweepOnce()
        let issued = localChanges
        // Without a connection the read below takes a while to fail: the last day shows meanwhile.
        if matches.isEmpty {
            await showCachedDay(issued)
            if !matches.isEmpty { chainSettle() }
        }
        var ended: [MatchSnapshot] = []
        do {
            switch source {
            case .team(let access, _, _):
                let schedule = try await team(access).schedule(token: access.token)
                // Read before a local change finished: what it shows may undo that change.
                guard await show(schedule, unless: issued) else { return }
                remember()
                ended = schedule.matches.filter { $0.status == .ended }
            case .guest(let session):
                let response = try await matchClient.snapshot(credential: session.credential)
                guard issued == localChanges else { return }
                matches = [response.snapshot]
                stream = response.stream
                serverOffset = Self.date(response.serverTime)?.timeIntervalSinceNow
                ended = [response.snapshot].filter { $0.status == .ended }
            }
            if problemIsConnection { problem = nil; problemIsConnection = false }
        } catch {
            if problem == nil || problemIsConnection {
                problem = FriendlyError.message(error)
                problemIsConnection = true
            }
        }
        await settle()
        // After the board has seen the end, so it has nothing more to write.
        outbox.clear(ended: ended.map(\.id))
    }

    /// Before the server answers (and without a connection), a relaunch still shows the team's day
    /// as this phone last showed it, or a guest's match as its log holds it.
    private func showCachedDay(_ issued: Int) async {
        switch source {
        case .team(let access, _, _):
            guard let day = cachedDay(access) else { return }
            let shown = await withLocalWork(day.matches, stream: day.stream, syncing: false)
            guard issued == localChanges, matches.isEmpty else { return }
            apply(shown, defaultRules: day.defaultRules, serverTime: nil, serverOffset: day.serverOffset)
        case .guest(let session):
            guard outbox.hasLog(session.credential.gameId),
                  let match = await openLog(session.credential.gameId).state().match,
                  issued == localChanges, matches.isEmpty else { return }
            matches = [match]
        }
    }

    private static func date(_ serverTime: String) -> Date? {
        let formatter = ISO8601DateFormatter()
        formatter.formatOptions = [.withInternetDateTime, .withFractionalSeconds]
        if let date = formatter.date(from: serverTime) { return date }
        formatter.formatOptions = [.withInternetDateTime]
        return formatter.date(from: serverTime)
    }

    private func cachedDay(_ access: TeamAccess) -> ScheduleCache.Day? {
        if remembered == nil { remembered = outbox.schedules.load(teamId: access.teamId) }
        return remembered
    }

    /// Keeps the team's day on disk for a relaunch without a connection. The camera and stream
    /// health are left out: they mean nothing offline.
    private func remember() {
        guard case .team(let access, _, _) = source else { return }
        var kept = stream
        kept?.camera = nil
        kept?.health = nil
        let day = ScheduleCache.Day(matches: matches, stream: kept, defaultRules: defaultRules, serverOffset: serverOffset)
        guard day != remembered else { return }
        remembered = day
        outbox.schedules.save(day, teamId: access.teamId)
    }

    /// The day as this phone knows it: `server`'s matches, with what this phone did that the server
    /// hasn't confirmed yet in place of theirs. That is a match with queued changes, or one started
    /// here that the server doesn't know yet (`also` names this team's matches the server may not
    /// have). A start or end the server hasn't heard moves the air as the server will.
    /// `syncing` also sends the waiting logs no board polls.
    private func withLocalWork(_ server: [MatchSnapshot], stream: TeamStreamView?, also: [String] = [],
                               syncing: Bool) async -> (matches: [MatchSnapshot], stream: TeamStreamView?) {
        var matches = server
        var stream = stream
        var seen = Set<String>()
        for id in server.map(\.id) + also where seen.insert(id).inserted && outbox.hasLog(id) {
            let log = openLog(id)
            var state = await log.state()
            let unknownToServer = !server.contains { $0.id == id }
            guard state.queued > 0 || (unknownToServer && state.match?.status == .active) else { continue }
            if syncing, board?.gameId != id { state = await log.sync() }
            guard let local = state.match else { continue }
            let known = server.first { $0.id == id }
            if let index = matches.firstIndex(where: { $0.id == id }) { matches[index] = local } else { matches.insert(local, at: 0) }
            if local.status == .active, known?.status != .active { stream?.onAirMatchId = id }
            if local.status == .ended, stream?.onAirMatchId == id { stream?.onAirMatchId = nil }
        }
        return (matches, stream)
    }

    func select(_ id: String?) {
        autoPinnedEndedID = nil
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

    /// Shows the server's schedule with this phone's local work over it. A poll (`unless` the local
    /// changes it started after) also sends waiting logs, and shows nothing if a local change
    /// started meanwhile; a team action's own reply always shows.
    @discardableResult private func show(_ schedule: ScheduleResponse, unless issued: Int? = nil) async -> Bool {
        let offset = schedule.serverTime.timeIntervalSinceNow
        var also: [String] = []
        if case .team(let access, _, _) = source { also = cachedDay(access)?.matches.map(\.id) ?? [] }
        guard issued.map({ $0 == localChanges }) ?? true else { return false }
        let shown = await withLocalWork(schedule.matches, stream: schedule.stream, also: also, syncing: issued != nil)
        guard issued.map({ $0 == localChanges }) ?? true else { return false }
        apply(shown, defaultRules: schedule.defaultRules, plan: schedule.plan, serverTime: schedule.serverTime, serverOffset: offset)
        return true
    }

    private func apply(_ shown: (matches: [MatchSnapshot], stream: TeamStreamView?), defaultRules: MatchRules?,
                       plan: TeamPlanView? = nil, serverTime: Date?, serverOffset: TimeInterval?) {
        if let pinned = autoPinnedEndedID, let onAir = shown.stream?.onAirMatchId, onAir != pinned {
            if selectedID == pinned { selectedID = nil }
            autoPinnedEndedID = nil
        }
        if boards, selectedID == nil, let activeID = board?.gameId, board?.isEnded == false,
           shown.stream?.onAirMatchId == nil,
           shown.matches.first(where: { $0.id == activeID })?.status == .ended {
            selectedID = activeID
            autoPinnedEndedID = activeID
        }
        matches = shown.matches
        stream = shown.stream
        if let plan { self.plan = plan }
        self.serverTime = serverTime
        self.serverOffset = serverOffset
        self.defaultRules = defaultRules
        if let selectedID, !matches.contains(where: { $0.id == selectedID }) {
            self.selectedID = nil
            autoPinnedEndedID = nil
        }
    }

    /// The board follows the selection: none for an upcoming match (or one in a status this build
    /// doesn't know), the same one while the match stays selected, a new one when another started
    /// match is picked. A board needs no connection: it scores from the match's log.
    private func settleBoard() async {
        let generation = selectionGeneration
        guard boards, let match = selected, match.status == .active || match.status == .ended else { board = nil; return }
        if let board, board.gameId == match.id {
            board.stream = stream
            await board.start()
            return
        }
        let board = await makeBoard(for: match)
        guard generation == selectionGeneration, selected?.id == match.id, self.board?.gameId != match.id else { return }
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
        let board = board?.gameId == match.id ? board! : await makeBoard(for: match)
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

    /// "Start now": a new match, created started on this phone. It starts here at once; the server
    /// creates it when it hears.
    @discardableResult func newMatchNow(_ draft: NewMatchDraft, court: String? = nil, tournament: String? = nil) async -> Bool {
        guard case .team(let access, _, _) = source, !busy else { return false }
        guard draft.isValid else { problem = draft.issues.first?.message; return false }
        busy = true; problem = nil; problemIsConnection = false
        defer { busy = false }
        let creation = draft.creation(id: newID(), deviceId: access.deviceId, start: true, scheduledAt: nil,
                                      tournament: tournament, court: court)
        let log = openLog(creation.id)
        let created: MatchSnapshot
        do {
            guard let match = try await log.create(creation, createdAt: Date(), serverOffset: serverOffset).match else { return false }
            created = match
        } catch {
            problem = FriendlyError.message(error)
            return false
        }
        Task { _ = await log.sync() }
        selectedID = nil
        selectionGeneration += 1
        matches.removeAll { $0.id == created.id }
        matches.insert(created, at: 0)
        // On air as soon as the server hears, as every new match started now is.
        stream?.onAirMatchId = created.id
        remember()
        if boards { board = await makeBoard(for: created) }
        await afterStarting(created.id)
        return true
    }

    private func afterStarting(_ id: String) async {
        busy = false
        await refreshAfterNow()
        if let other = matches.first(where: { $0.status == .active && $0.id != id }) {
            problem = "\(other.title) is still going. End it?"
        }
    }

    /// Ends another match still going (the nudge's "End it"), taking it over first if another
    /// device scores it. It ends here at once; the server hears when it can.
    func endMatch(_ id: String) async {
        guard !busy, let match = matches.first(where: { $0.id == id }), match.status == .active else { return }
        busy = true; problem = nil; problemIsConnection = false
        defer { busy = false }
        let board = board?.gameId == id ? board! : await makeBoard(for: match)
        await board.endMatch()
        if let refusal = board.problem { problem = refusal }
        if let ended = board.snapshot { replace(ended) }
        busy = false
        await refresh()
    }

    // MARK: Schedule

    /// One scheduled match in a batch creation request, with a stable client ID for idempotent retries.
    struct ScheduledDraft: Equatable {
        var id: String
        var draft: NewMatchDraft
        var scheduledAt: Date?
        var court: String?
        var tournament: String?
    }

    /// Adds one or more matches to the schedule in order. Returns the IDs that were created on
    /// the server so the caller can retain only unsaved items if a later creation fails.
    @discardableResult func saveBatch(_ items: [ScheduledDraft]) async -> Set<String> {
        guard case .team(let access, _, _) = source, !busy, !items.isEmpty else { return [] }
        for item in items {
            guard item.draft.isValid else {
                problem = item.draft.issues.first?.message
                return []
            }
        }
        busy = true; problem = nil; problemIsConnection = false
        defer { busy = false }
        var saved: Set<String> = []
        for item in items {
            let creation = item.draft.creation(id: item.id, deviceId: access.deviceId, start: false,
                                               scheduledAt: item.scheduledAt, tournament: item.tournament,
                                               court: item.court)
            do {
                let response = try await team(access).create(creation, token: access.token)
                guard response.credential.gameId == item.id, response.snapshot.id == item.id,
                      response.credential.deviceId == access.deviceId else { throw MatchClientError.invalidResponse }
                saved.insert(item.id)
            } catch {
                problem = FriendlyError.message(error)
                break
            }
        }
        busy = false
        if !saved.isEmpty { await refresh() }
        return saved
    }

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
            guard await create(draft, access: access, scheduledAt: scheduledAt, court: court, tournament: tournament) else {
                return false
            }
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
        await run { access, team in await self.show(try await team.reorder(ids, token: access.token)) }
    }

    /// Schedules a match (not started).
    private func create(_ draft: NewMatchDraft, access: TeamAccess, scheduledAt: Date?, court: String?,
                        tournament: String?) async -> Bool {
        let id = pendingCreationID ?? newID()
        pendingCreationID = id
        let creation = draft.creation(id: id, deviceId: access.deviceId, start: false, scheduledAt: scheduledAt,
                                      tournament: tournament, court: court)
        do {
            let response = try await team(access).create(creation, token: access.token)
            guard response.credential.gameId == id, response.snapshot.id == id,
                  response.credential.deviceId == access.deviceId else { throw MatchClientError.invalidResponse }
            pendingCreationID = nil
            return true
        } catch {
            if case MatchClientError.http(let status, _) = error, (400..<500).contains(status) { pendingCreationID = nil }
            problem = FriendlyError.message(error)
            return false
        }
    }

    // MARK: Stream

    /// Any member. Needs no camera and no YouTube channel.
    func startStream(videoProfile: StreamVideoProfile? = nil) async {
        await run { access, team in
            do {
                self.stream = try await team.startStream(videoProfile: videoProfile, token: access.token)
            } catch let refusal as StreamRefusal {
                if refusal.code == "stream_live" { await self.reload(access, team); return }
                if refusal.requiresSubscription {
                    if self.isOwner { self.paywallPrompt = .subscribe }
                    else { self.problem = "Ask your team owner to enable streaming." }
                    return
                }
                if refusal.requiresUpgrade {
                    if self.isOwner { self.paywallPrompt = .upgradeToPro }
                    else { self.problem = "Ask your team owner to upgrade to Team Pro for 1080p streaming." }
                    return
                }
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
        if refusal.isStreamLimitReached {
            return "Your plan allows one live stream at a time. End your other team's stream first."
        }
        if refusal.isTeamLimitReached {
            return "Your plan covers up to 3 active teams. Manage plans or add another owner to stream more teams."
        }
        switch refusal.code {
        case "busy": return "Scorebug is busy. Try again in a minute."
        case "youtube_needs_reconnect": return isOwner ? "YouTube needs reconnecting." : "Ask your team owner to reconnect YouTube."
        case "youtube_live_disabled": return "This YouTube channel can't stream yet."
        default: return "Couldn't start the stream. Try again."
        }
    }

    private func reload(_ access: TeamAccess, _ team: MatchHTTPClient.TeamClient) async {
        if let schedule = try? await team.schedule(token: access.token) { await show(schedule) }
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

    private var endpoint: String {
        switch source {
        case .team(let access, _, _): access.endpoint
        case .guest(let session): session.endpoint
        }
    }

    private func team(_ access: TeamAccess) -> MatchHTTPClient.TeamClient { matchClient.team(access.teamId) }

    private var deviceId: String {
        switch source {
        case .team(let access, _, _): access.deviceId
        case .guest(let session): session.credential.deviceId
        }
    }

    /// The match's log for this phone: one per match in the process, whichever model asks.
    private func openLog(_ id: String) -> OperationLog {
        let credentials: ScoringCredentials.Source
        switch source {
        case .team(let access, _, _): credentials = .team(access)
        case .guest(let session): credentials = .guest(session.credential)
        }
        return outbox.log(for: id, endpoint: endpoint, deviceId: deviceId, source: credentials, client: matchClient)
    }

    /// A board for `match`, showing what its log holds. An upcoming or active match's log starts
    /// from the schedule's snapshot when it has nothing yet, so it scores without a connection;
    /// no other match is ever scored offline.
    private func makeBoard(for match: MatchSnapshot) async -> ScoreboardModel {
        let log = openLog(match.id)
        if match.status == .upcoming || match.status == .active { _ = try? await log.seed(match, serverOffset: serverOffset) }
        var takeOver = false
        if case .guest(let session) = source {
            // Take over once, right after joining with the code; a relaunch never steals scoring back.
            takeOver = Date().timeIntervalSince(session.startedAt) < 60
        }
        let board = ScoreboardModel(gameId: match.id, deviceId: deviceId, log: log, layout: layout, showing: match,
                                    takeOverOnStart: takeOver)
        board.stream = stream
        board.feedback = { [weak self] in self?.feedback($0) }
        board.onLayoutChange = { [weak self] layout in
            self?.layout = layout
            self?.onLayoutChange(layout)
        }
        await board.show()
        return board
    }

    private func replace(_ snapshot: MatchSnapshot) {
        if let index = matches.firstIndex(where: { $0.id == snapshot.id }) { matches[index] = snapshot }
        remember()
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
