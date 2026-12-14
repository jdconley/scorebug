import Combine
import Foundation
import ScorebugCore
import ScorebugMedia
import ScorebugStreaming

/// The camera phone's side of the team stream. It holds the team's camera claim and heartbeats
/// every 2 s; it publishes the camera session over SRT exactly while it is the camera, the server
/// gives it a publish URL (the stream is starting or live) and the camera session runs. When
/// another phone takes over, it stops publishing within one heartbeat.
///
/// The local recording never depends on this model: stream failures, quality changes and
/// reconnects only touch the publishing attempt attached to the camera session's tap.
@MainActor final class CameraStreamModel: ObservableObject {
    /// What the camera screen shows.
    enum Status: Equatable {
        case off, recordingOnly, starting, live, reconnecting
        /// Another phone is the camera now: "Streaming moved to <phone>".
        case moved(String)
    }
    nonisolated static let heartbeatInterval: Duration = .seconds(2)
    /// How often `pollLocalHealth()` runs: the ladder and reconnects.
    nonisolated static let localHealthInterval: Duration = .milliseconds(500)
    private static let statsInterval = 5.0
    private static let unreachable = "Can't reach Scorebug. Still recording."
    private static let refused = "Couldn't connect the camera to the team stream. Still recording."

    /// The latest claim or heartbeat answer; nil before the first and after `release()`.
    @Published private(set) var state: CameraState? { didSet { refreshStatus() } }
    @Published private(set) var status: Status = .off
    /// Live stream rung while publishing; nil otherwise.
    @Published private(set) var quality: QualityLadder.Rung?
    /// A non-blocking problem. Recording keeps going regardless.
    @Published private(set) var message: String?
    /// A heartbeat's on-air match differs from the previous one (match IDs). A change away from a
    /// match closes the recording: the caller rolls over with `closingTitle(for: from)`.
    var onAirChanged: ((_ from: String?, _ to: String?) -> Void)?

    private struct Claim { let access: TeamAccess; let epoch: Int }
    private var claim: Claim?
    /// A take-over not yet answered (offline): the poll sends it again.
    private var wantedClaim: (access: TeamAccess, deviceName: String)?
    /// Bumped by every claim and release, so an older answer is never applied.
    private var generation = 0
    private var claiming = false
    private var heartbeating = false
    /// The server refused the last heartbeat (not a network failure): don't publish until it answers.
    private var controlRefused = false
    /// Frames a second the server last asked for; nil while no one is looking.
    private var previewRate: Int? { didSet { if previewRate == nil { pendingFrame = nil } } }
    /// The newest frame not yet sent, and whether one is on its way.
    private var pendingFrame: Data?
    private var uploadingFrame = false

    private var onAirID: String?
    private var onAirTitles: [String: String] = [:]
    /// The last match on air during the file being recorded now.
    private var fileTitle: String?

    private enum LocalState { case idle, starting, publishing }
    private var localState: LocalState = .idle { didSet { refreshStatus() } }
    private var current: CurrentCapture? { didSet { refreshStatus() } }
    private struct Publishing {
        let context: CurrentCapture
        let session: PublishingSession
        /// One per SRT connection: stats are keyed by it.
        let attempt: UUID
        let url: URL
    }
    private var publishing: Publishing?
    /// One ladder per camera session; it survives reconnects and rollovers.
    private var ladder: (recordingID: String, policy: QualityLadder)?
    private var profileChange: Task<Void, Never>?
    private var teardown: (id: UUID, task: Task<Void, Never>)?
    private var lastStatsReport: Double?
    private struct Reconnect { let context: CurrentCapture; let notBefore: Double }
    private var reconnect: Reconnect? { didSet { refreshStatus() } }
    private var reconnectFailures = 0

    private let storage: any CameraClaimStorage
    private let clientFactory: (ScoringEndpoint) -> MatchHTTPClient
    private let publisherFactory: (URL, PublishingVideoProfile) throws -> any MediaPublisher
    private let thermalReader: () -> QualityLadder.Thermal
    private let clock: () -> Double
    private let healthCheckInterval: Duration

    convenience init() { self.init(storage: CameraClaimKeychain()) }
    init(storage: any CameraClaimStorage,
         clientFactory: @escaping (ScoringEndpoint) -> MatchHTTPClient = { MatchHTTPClient(endpoint: $0) },
         publisherFactory: @escaping (URL, PublishingVideoProfile) throws -> any MediaPublisher = {
             SRTStreamPublisher(url: $0, profile: $1)
         },
         thermalReader: @escaping () -> QualityLadder.Thermal = { QualityLadder.Thermal(ProcessInfo.processInfo.thermalState) },
         clock: @escaping () -> Double = { ProcessInfo.processInfo.systemUptime },
         healthCheckInterval: Duration = CameraStreamModel.localHealthInterval) {
        self.storage = storage; self.clientFactory = clientFactory; self.publisherFactory = publisherFactory
        self.thermalReader = thermalReader; self.clock = clock; self.healthCheckInterval = healthCheckInterval
    }

    // MARK: Naming

    /// What the file closed by an on-air change away from `matchId` is called.
    func closingTitle(for matchId: String) -> String {
        RecordingTitle.closing(lastOnAirTitle: onAirTitles[matchId], teamName: state?.teamName ?? "")
    }

    /// What footage with no match on air is called: "<Team> warmup".
    var warmupTitle: String { RecordingTitle.closing(lastOnAirTitle: nil, teamName: state?.teamName ?? "") }

    /// What the file being recorded now is called if it closes now (the shutter).
    var currentTitle: String { RecordingTitle.closing(lastOnAirTitle: fileTitle, teamName: state?.teamName ?? "") }

    // MARK: Claim and heartbeat

    /// Makes this phone the team's camera (the take-over: the previous camera hears `moved`).
    /// Offline, the poll keeps trying; until then a claim already held for `access` carries on.
    func claim(access: TeamAccess, deviceName: String) async {
        generation += 1
        if claim?.access != access {
            claim = nil
            reconcile()
        }
        wantedClaim = (access, deviceName)
        await sendClaim()
    }

    /// After a relaunch: carries on with this phone's saved claim for `access`, without taking the
    /// camera back if another phone has it now. False when there is no such claim.
    func resume(access: TeamAccess) async -> Bool {
        guard let saved = try? storage.load(), saved.matches(access) else { return false }
        generation += 1
        wantedClaim = nil
        claim = Claim(access: access, epoch: saved.epoch)
        await poll()
        return true
    }

    /// Stops being the camera on this phone: no more heartbeats or publishing, and the saved
    /// claim is forgotten. The recording is untouched.
    func release() {
        generation += 1
        claim = nil; wantedClaim = nil; controlRefused = false
        previewRate = nil; pendingFrame = nil; current?.frames.fps = nil
        try? storage.save(nil)
        cancelReconnect()
        detachPublisher()
        state = nil
        onAirID = nil; onAirTitles = [:]; fileTitle = nil
        lastStatsReport = nil
        message = nil
    }

    /// One heartbeat (every 2 s, `heartbeatInterval`), with the stream's stats at most every 5 s
    /// while publishing. Sends a claim that hasn't been answered yet instead.
    func poll() async {
        if wantedClaim != nil {
            guard !claiming else { return }
            await sendClaim()
            return
        }
        guard let claim, !heartbeating else { return }
        heartbeating = true
        defer { heartbeating = false }
        let sent = generation
        let stats = statsIfDue()
        let beat = CameraHeartbeat(deviceId: claim.access.deviceId, epoch: claim.epoch, stats: stats)
        let sentAt = clock()
        do {
            let answer = try await client(claim.access).heartbeat(beat, token: claim.access.token)
            // Stats count as delivered only once answered: a lost report goes out with the next beat.
            if stats != nil { lastStatsReport = sentAt }
            guard sent == generation else { return }
            apply(answer)
        } catch {
            guard sent == generation else { return }
            controlFailed(error)
        }
    }

    private func sendClaim() async {
        guard let wanted = wantedClaim else { return }
        let sent = generation
        claiming = true
        defer { claiming = false }
        do {
            let answer = try await client(wanted.access).claimCamera(deviceId: wanted.access.deviceId,
                                                                     deviceName: wanted.deviceName, token: wanted.access.token)
            guard sent == generation else { return }
            wantedClaim = nil
            claim = Claim(access: wanted.access, epoch: answer.epoch)
            // Only a relaunch convenience: a claim that can't be saved is claimed again next time.
            try? storage.save(SavedCameraClaim(endpoint: wanted.access.endpoint, sessionToken: wanted.access.token,
                                               teamId: wanted.access.teamId, deviceId: wanted.access.deviceId, epoch: answer.epoch))
            apply(answer)
        } catch {
            guard sent == generation else { return }
            controlFailed(error)
        }
    }

    private func client(_ access: TeamAccess) throws -> MatchHTTPClient.TeamClient {
        clientFactory(try ScoringEndpoint(access.endpoint)).team(access.teamId)
    }

    private func apply(_ answer: CameraState) {
        controlRefused = false
        if message == Self.unreachable || message == Self.refused { message = nil }
        let previous = onAirID
        let onAir = answer.onAir?.matchId
        if let match = answer.onAir { onAirTitles[match.matchId] = match.title }
        // A change away from a match closes the file; the next one has no match yet.
        if onAir != previous, previous != nil { fileTitle = nil }
        if let match = answer.onAir { fileTitle = match.title }
        onAirID = onAir
        state = answer
        previewRate = answer.role == .camera ? answer.preview?.fps : nil
        reconcile()
        if onAir != previous { onAirChanged?(previous, onAir) }
    }

    /// The control plane failing never stops the SRT stream: it keeps going on the last answer.
    /// A refusal (signed out, not a member) stops publishing until a heartbeat is answered.
    private func controlFailed(_ error: Error) {
        if Self.isTransient(error) {
            message = Self.unreachable
            return
        }
        controlRefused = true
        message = Self.refused
        reconcile()
    }

    private static func isTransient(_ error: Error) -> Bool {
        if error is URLError { return true }
        if case let MatchClientError.http(status, _) = error { return status == 408 || status == 429 || (500...599).contains(status) }
        return false
    }

    // MARK: Preview frames

    /// Keeps only the newest frame while one is uploading. Errors are never shown: the preview
    /// is a courtesy, and the next heartbeat says what the server wants.
    private func frameReady(_ jpeg: Data) {
        guard claim != nil, state?.role == .camera, previewRate != nil else { return }
        pendingFrame = jpeg
        guard !uploadingFrame else { return }
        uploadingFrame = true
        Task { await uploadFrames() }
    }

    private func uploadFrames() async {
        defer { uploadingFrame = false }
        while previewRate != nil, let jpeg = pendingFrame, let claim {
            pendingFrame = nil
            let sent = generation
            do {
                let preview = try await client(claim.access).uploadFrame(jpeg, deviceId: claim.access.deviceId,
                                                                         epoch: claim.epoch, token: claim.access.token)
                guard sent == generation else { return }
                previewRate = preview?.fps
            } catch {
                guard sent == generation else { return }
                if case MatchClientError.http(409, "not_camera") = error { previewRate = nil }
            }
            reconcile()
        }
    }

    // MARK: Publishing

    /// Where to publish now: this phone is the camera and the stream is starting or live.
    private var publishURL: URL? {
        guard claim != nil, !controlRefused, let state, state.role == .camera else { return nil }
        return state.publishURL
    }

    /// Called in the same MainActor turn that FilmModel's camera session starts or stops. A stop
    /// detaches at once; a rollover doesn't call this.
    func captureChanged(_ context: CurrentCapture?) {
        if context?.frames !== current?.frames {
            current?.frames.fps = nil; current?.frames.onFrame = nil
            pendingFrame = nil
            if let frames = context?.frames {
                frames.onFrame = { [weak self, weak frames] jpeg in
                    Task { @MainActor in
                        guard let self, let frames, self.current?.frames === frames else { return }
                        self.frameReady(jpeg)
                    }
                }
            }
        }
        if context?.id != current?.id || context?.tap !== current?.tap {
            cancelReconnect()
            detachPublisher()
            // A new camera session is a new file.
            fileTitle = state?.onAir?.title
        }
        current = context
        if context?.id != ladder?.recordingID { ladder = nil }
        reconcile()
    }

    /// Publishes exactly when it should: attaches, detaches or moves to a new publish URL.
    private func reconcile() {
        // Frames are taken only for a camera that the server is answering and that someone is watching.
        let wanted = claim != nil && !controlRefused && state?.role == .camera ? previewRate : nil
        if current?.frames.fps != wanted { current?.frames.fps = wanted }
        if wanted == nil { pendingFrame = nil }
        guard let url = publishURL, let context = current else {
            cancelReconnect()
            detachPublisher()
            return
        }
        if let publishing, publishing.url != url || publishing.context.tap !== context.tap {
            cancelReconnect()
            detachPublisher()
        }
        if let publishing {
            enforceMaximumRung(for: publishing)
            return
        }
        guard reconnect == nil, teardown == nil else { return }
        startPublishing(url: url, context: context, reconnecting: false)
    }

    /// Maximum rung allowed by both the recording profile and the team stream's plan (`maxVideoHeight`).
    private func maximumRung(for context: CurrentCapture) -> QualityLadder.Rung {
        let captureHeight = context.profile.height
        let effectiveHeight = state?.maxVideoHeight.map { min(captureHeight, $0) } ?? captureHeight
        return .fitting(height: effectiveHeight)
    }

    /// If the server's `maxVideoHeight` cap changed while publishing (e.g. a 720p stream), rebuild
    /// the ladder with the tighter cap and step down the encoder immediately if above it.
    private func enforceMaximumRung(for publishing: Publishing) {
        let maxRung = maximumRung(for: publishing.context)
        guard let existing = ladder, existing.recordingID == publishing.context.id, existing.policy.maximum != maxRung else { return }
        let updated = QualityLadder(maximum: maxRung)
        ladder = (publishing.context.id, updated)
        guard localState == .publishing, let currentQuality = quality, currentQuality > maxRung, profileChange == nil else { return }
        let session = publishing.session, attempt = publishing.attempt
        profileChange = Task { [weak self] in
            let applied = (try? await session.setVideoProfile(PublishingVideoProfile(maxRung))) != nil
            guard let self else { return }
            self.profileChange = nil
            if applied, self.publishing?.attempt == attempt { self.quality = maxRung }
        }
    }

    private func startPublishing(url: URL, context: CurrentCapture, reconnecting: Bool) {
        let maxRung = maximumRung(for: context)
        var policy = (ladder?.recordingID == context.id && ladder?.policy.maximum == maxRung)
            ? ladder!.policy
            : QualityLadder(maximum: maxRung)
        if reconnecting { policy.connectionLost(at: clock()) }
        ladder = (context.id, policy)
        let profile = PublishingVideoProfile(policy.current)
        let session: PublishingSession
        do {
            session = try PublishingSession(publisher: publisherFactory(url, profile), profile: profile,
                maxBytes: 12 * 1024 * 1024 * context.profile.captureQueueScale, healthCheckInterval: healthCheckInterval)
        } catch {
            scheduleReconnect(context: context)
            return
        }
        // The camera session ended under us.
        guard context.tap.attach(session) else { session.cancel(); return }
        let attempt = UUID()
        publishing = Publishing(context: context, session: session, attempt: attempt, url: url)
        localState = .starting
        let rung = policy.current
        Task { [weak self] in
            do { try await session.start() } catch {
                guard let self, self.publishing?.attempt == attempt else { return }
                self.detachPublisher()
                self.scheduleReconnect(context: context)
                return
            }
            guard let self, self.publishing?.attempt == attempt else { return }
            self.localState = .publishing
            self.quality = rung
            self.reconnect = nil
            self.reconnectFailures = 0
        }
    }

    /// Due when none has been delivered in the last 5 s.
    private func statsIfDue() -> StreamStatsReport? {
        guard let publishing, localState == .publishing, let rung = quality,
              let stats = publishing.session.snapshot.transportStatistics,
              lastStatsReport.map({ clock() - $0 >= Self.statsInterval }) ?? true else { return nil }
        return StreamStatsReport(
            publishingAttemptId: publishing.attempt, rung: rung, thermal: thermalReader(),
            rttMs: stats.rttMilliseconds, sendRateMbps: stats.sendRateMbps,
            senderBufferMs: stats.senderBufferMilliseconds, sentPackets: stats.sentPackets,
            retransmittedPackets: stats.retransmittedPackets, droppedPackets: stats.droppedPackets,
            queueDropped: publishing.session.snapshot.queue.droppedCount)
    }

    /// Local tick (every 500 ms): feeds SRT sender stats and thermal state to the ladder, applies
    /// rung changes, and drives reconnects. No network I/O.
    func pollLocalHealth() {
        if let retry = reconnect, publishing == nil {
            guard let url = publishURL, current?.tap === retry.context.tap else { cancelReconnect(); return }
            if clock() >= retry.notBefore, teardown == nil {
                startPublishing(url: url, context: retry.context, reconnecting: true)
            }
            return
        }
        guard let publishing, localState == .publishing else { return }
        let snapshot = publishing.session.snapshot
        if snapshot.failure != nil || snapshot.state == .stopped || snapshot.state == .failed {
            detachPublisher()
            scheduleReconnect(context: publishing.context)
            return
        }
        guard var entry = ladder, entry.recordingID == publishing.context.id,
              let stats = snapshot.transportStatistics else { return }
        let sample = QualityLadder.Sample(time: stats.sampledAt, senderBufferMilliseconds: stats.senderBufferMilliseconds,
            sentPackets: stats.sentPackets, retransmittedPackets: stats.retransmittedPackets, droppedPackets: stats.droppedPackets)
        // Hold the policy still while an encoder swap is in flight.
        guard profileChange == nil else { return }
        guard let rung = entry.policy.observe(sample, thermal: thermalReader()) else { ladder = entry; return }
        ladder = entry
        let session = publishing.session, attempt = publishing.attempt
        profileChange = Task { [weak self] in
            // A failure ends the session; the next tick reconnects.
            let applied = (try? await session.setVideoProfile(PublishingVideoProfile(rung))) != nil
            guard let self else { return }
            self.profileChange = nil
            if applied, self.publishing?.attempt == attempt { self.quality = rung }
        }
    }

    private func cancelReconnect() {
        reconnect = nil; reconnectFailures = 0
    }

    private func scheduleReconnect(context: CurrentCapture) {
        guard publishURL != nil, current?.tap === context.tap else { return }
        reconnectFailures += 1
        reconnect = .init(context: context, notBefore: clock() + StreamReconnectBackoff.delay(afterFailures: reconnectFailures))
    }

    private func detachPublisher() {
        profileChange?.cancel(); profileChange = nil
        // Runs on every heartbeat that doesn't publish: publish only real changes.
        if quality != nil { quality = nil }
        if let publishing {
            publishing.context.tap.detach(publishing.session)
            publishing.session.cancel()
            let session = publishing.session
            let id = UUID()
            // A new SRT connection waits for this one to close.
            teardown = (id, Task { [weak self] in
                await session.stop()
                guard let self, self.teardown?.id == id else { return }
                self.teardown = nil
                self.reconcile()
            })
        }
        publishing = nil
        if localState != .idle { localState = .idle }
    }

    private func refreshStatus() {
        let next: Status
        if let state, state.role == .moved {
            next = .moved(state.movedTo ?? "another phone")
        } else if reconnect != nil {
            next = .reconnecting
        } else {
            switch localState {
            case .publishing: next = .live
            case .starting: next = .starting
            case .idle: next = current == nil ? .off : .recordingOnly
            }
        }
        if status != next { status = next }
    }
}

extension PublishingVideoProfile {
    init(_ rung: QualityLadder.Rung) {
        switch rung {
        case .p360: self = .low360
        case .p540: self = .sd540
        case .p720: self = .hd720
        case .p1080: self = .hd1080
        }
    }
}

extension FilmModel {
    /// Saves the video under way, named after the last match on air during it (else
    /// "<Team> warmup"). The shutter, leaving the camera and the app going to the background
    /// all save this way. When `discardIfPostMatchRollover` is true, an automatic post-match
    /// rollover tail with no new match on air is discarded instead of saved to Photos.
    func stop(namedBy streaming: CameraStreamModel, discardIfPostMatchRollover: Bool = false) async {
        guard canStop else { return }
        await stop(title: streaming.currentTitle, discardIfPostMatchRollover: discardIfPostMatchRollover)
    }
}

extension QualityLadder.Thermal {
    init(_ state: ProcessInfo.ThermalState) {
        switch state {
        case .nominal: self = .nominal
        case .fair: self = .fair
        case .serious: self = .serious
        case .critical: self = .critical
        @unknown default: self = .serious
        }
    }
}
