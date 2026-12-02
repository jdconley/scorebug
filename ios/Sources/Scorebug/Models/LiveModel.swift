import Combine
import Foundation
import ScorebugCore

/// The filming phone's live screen. The camera opens first; recording and the stream start
/// together with the shutter, and the stream can fail, reconnect or be skipped without
/// touching the recording.
@MainActor final class LiveModel: ObservableObject {
    let scoreboard: ScoreboardModel
    let film: FilmModel
    let camera: CameraModel
    let streaming: CaptureStreamingModel
    let session: MatchSession

    /// Filmed at least once here, so taps score rather than focus.
    @Published private(set) var hasFilmed = false
    @Published private(set) var finishing = false

    /// Nil on a phone that joined with a code: it records but doesn't stream.
    private let access: TeamAccess?
    private let preferences: AppPreferences
    private var bag: Set<AnyCancellable> = []

    init(session: MatchSession, access: TeamAccess?, scoreboard: ScoreboardModel, film: FilmModel, camera: CameraModel,
         streaming: CaptureStreamingModel, preferences: AppPreferences) {
        self.session = session
        self.access = access
        self.scoreboard = scoreboard
        self.film = film
        self.camera = camera
        self.streaming = streaming
        self.preferences = preferences
        // Re-publish engine changes so one observed object drives the screen.
        film.objectWillChange.sink { [weak self] in self?.objectWillChange.send() }.store(in: &bag)
        camera.objectWillChange.sink { [weak self] in self?.objectWillChange.send() }.store(in: &bag)
        streaming.objectWillChange.sink { [weak self] in self?.objectWillChange.send() }.store(in: &bag)
        scoreboard.objectWillChange.sink { [weak self] in self?.objectWillChange.send() }.store(in: &bag)
    }

    /// The shutter: starts recording, then (unless record only) the stream.
    func startRecording() async {
        guard film.canStart, !finishing else { return }
        await camera.settle()
        guard film.canStart, !finishing, camera.state == .ready else { return }
        film.select(camera.settings.profile)
        await film.start()
        noteRecording()
        guard film.state == .recording else { return }
        hasFilmed = true
        // The stream rides on the recording, never the other way round.
        guard !session.recordOnly, let access else { return }
        streaming.endpoint = access.endpoint
        streaming.sessionToken = access.token
        streaming.teamId = access.teamId
        await streaming.connect()
        streaming.requestStartStreaming()
    }

    /// Saves the video and stops the stream; the match stays open and can be filmed again.
    func stopRecording() async {
        guard film.canStop, !finishing else { return }
        noteRecording()
        scoreboard.isLiveForWatch = false
        let stream = Task { [streaming] in await streaming.stopStreaming() }
        await film.stop()
        await stream.value
    }

    /// Back to Home with the match left open. Only while nothing is recording.
    func leave() -> Task<Void, Never>? {
        guard !finishing, film.canStart else { return nil }
        scoreboard.isLiveForWatch = false
        return Task { [streaming] in
            await streaming.stopStreaming()
            await streaming.releaseMatch()
        }
    }

    var isRecording: Bool { film.state == .recording || film.state == .starting }
    var isLive: Bool { streaming.status == .live || streaming.status == .reconnecting }
    var canPressShutter: Bool { !finishing && (isRecording || (film.canStart && camera.state == .ready)) }
    /// A match in progress scores on tap; before that, a tap focuses.
    var tapsScore: Bool {
        if isRecording || hasFilmed { return true }
        guard let score = scoreboard.snapshot?.score else { return false }
        return score.set > 1 || score.points(.team1) + score.points(.team2) > 0
    }
    /// The stream got through, but at low quality.
    var streamIsWeak: Bool {
        guard streaming.status == .live, let rung = streaming.streamQuality else { return false }
        return rung < .p720
    }

    /// The stream in words, for VoiceOver and tests.
    var streamLabel: String {
        guard !session.recordOnly else { return "Record only" }
        switch streaming.status {
        case .live: return streaming.streamQuality.map { "Live, \($0.label)" } ?? "Live"
        case .reconnecting: return "Reconnecting"
        case .starting: return "Going live"
        case .recordingOnly, .off: return "Not streaming"
        }
    }

    /// A non-blocking stream problem. Recording keeps going regardless.
    var banner: String? {
        switch camera.state {
        case .denied: return "Scorebug needs the camera and microphone."
        case .failed: return "The camera didn't start."
        default: break
        }
        if film.state == .failed { return film.message }
        guard !session.recordOnly, streaming.status != .live else { return nil }
        return streaming.message
    }

    var canRetryStream: Bool {
        !session.recordOnly && film.state == .recording && streaming.status == .recordingOnly && streaming.canStart
    }

    func retryStream() {
        guard canRetryStream else { return }
        Task { await streaming.pollControl(); streaming.requestStartStreaming() }
    }

    /// Tie the recording to this match for the Recordings list.
    func noteRecording() {
        guard let id = film.currentCapture?.id, let snapshot = scoreboard.snapshot else { return }
        var map = preferences.recordingMatches
        map[id] = MatchRecap(snapshot: snapshot, date: session.startedAt)
        preferences.recordingMatches = map
    }

    /// The video is saved, so the screen can close.
    var isSaved: Bool { finishing && !film.canStop && film.state != .stopping }

    /// End: saves the video at once. Closing the match (when still open) and its stream needs the
    /// network, so that runs on its own; the returned task is done when both are closed.
    @discardableResult func finish(endMatch: Bool) -> Task<Void, Never>? {
        guard !finishing else { return nil }
        finishing = true
        noteRecording()
        scoreboard.isLiveForWatch = false
        let saving = Task { [film] in await film.stop() }
        return Task { [scoreboard, streaming] in
            if endMatch { await scoreboard.endMatch() }
            await streaming.stopStreaming()
            await saving.value
            await streaming.releaseMatch()
        }
    }
}
