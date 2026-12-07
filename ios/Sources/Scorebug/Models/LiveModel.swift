import Combine
import Foundation
import ScorebugCore

/// The camera phone's screen. The camera opens first; the shutter starts and stops recording.
/// While the screen shows, this phone is the team's camera: it streams whenever the team stream
/// runs, and its recording rolls over to a new file each time the match on air changes. Taps on
/// the picture score the selected match.
@MainActor final class LiveModel: ObservableObject {
    let day: MatchDayModel
    let film: FilmModel
    let camera: CameraModel
    let streaming: CameraStreamModel
    let access: TeamAccess

    /// Filmed at least once here, so taps score rather than focus.
    @Published private(set) var hasFilmed = false

    private var bag: Set<AnyCancellable> = []
    private var boardChanges: AnyCancellable?

    init(access: TeamAccess, day: MatchDayModel, film: FilmModel, camera: CameraModel, streaming: CameraStreamModel) {
        self.access = access
        self.day = day
        self.film = film
        self.camera = camera
        self.streaming = streaming
        // Re-publish engine changes so one observed object drives the screen.
        for publisher in [film.objectWillChange.eraseToAnyPublisher(), camera.objectWillChange.eraseToAnyPublisher(),
                          streaming.objectWillChange.eraseToAnyPublisher(), day.objectWillChange.eraseToAnyPublisher()] {
            publisher.sink { [weak self] _ in self?.objectWillChange.send() }.store(in: &bag)
        }
        day.$board.sink { [weak self] board in
            self?.boardChanges = board?.objectWillChange.sink { [weak self] _ in self?.objectWillChange.send() }
        }.store(in: &bag)
        // A match leaving the air closes its file; the camera and the stream keep going.
        streaming.onAirChanged = { [weak self] from, _ in
            guard let self, let from else { return }
            let title = self.streaming.closingTitle(for: from)
            Task { await self.film.rollover(closing: title) }
        }
    }

    var board: ScoreboardModel? { day.board }

    /// Makes this phone the team's camera. After a relaunch it resumes its claim, never taking the
    /// camera back from a phone that took over meanwhile; otherwise (and for Take over) it claims.
    func claimCamera(deviceName: String, resume: Bool) async {
        if resume, await streaming.resume(access: access) { return }
        await streaming.claim(access: access, deviceName: deviceName)
    }

    /// The shutter: starts recording. The stream follows the camera session on its own.
    func startRecording() async {
        guard film.canStart else { return }
        await camera.settle()
        guard film.canStart, camera.state == .ready else { return }
        film.select(camera.settings.profile)
        await film.start()
        if film.state == .recording { hasFilmed = true }
    }

    /// Saves the video, named after the last match on air during it.
    func stopRecording() async {
        guard film.canStop else { return }
        await film.stop(title: streaming.currentTitle)
    }

    /// Leaves the camera: saves the video and stops being the team's camera.
    func leave() async {
        await stopRecording()
        streaming.onAirChanged = nil
        streaming.release()
    }

    var isRecording: Bool { film.state == .recording || film.state == .starting }
    var isLive: Bool { streaming.status == .live || streaming.status == .reconnecting }
    var canPressShutter: Bool { isRecording || (film.canStart && camera.state == .ready) }
    /// A match in progress scores on tap; before that, a tap focuses.
    var tapsScore: Bool {
        guard let board, board.snapshot?.status == .active else { return false }
        if isRecording || hasFilmed { return true }
        guard let score = board.snapshot?.score else { return false }
        return score.set > 1 || score.points(.team1) + score.points(.team2) > 0
    }
    /// The stream got through, but at low quality.
    var streamIsWeak: Bool {
        guard streaming.status == .live, let rung = streaming.quality else { return false }
        return rung < .p720
    }

    /// The stream in words, for VoiceOver and tests.
    var streamLabel: String {
        switch streaming.status {
        case .live: return streaming.quality.map { "Live, \($0.label)" } ?? "Live"
        case .reconnecting: return "Reconnecting"
        case .starting: return "Going live"
        case .recordingOnly, .off: return "Not streaming"
        case .moved(let phone): return "Streaming moved to \(phone)"
        }
    }

    /// A non-blocking problem. Recording keeps going regardless.
    var banner: String? {
        switch camera.state {
        case .denied: return "Scorebug needs the camera and microphone."
        case .failed: return "The camera didn't start."
        default: break
        }
        if film.state == .failed { return film.message }
        if case .moved(let phone) = streaming.status { return "Streaming moved to \(phone)" }
        return streaming.message
    }

    /// Another phone took the camera: Take over brings it back here.
    var isMoved: Bool { if case .moved = streaming.status { true } else { false } }
}
