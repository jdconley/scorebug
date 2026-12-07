import Combine
import Foundation
import ScorebugCore

/// The camera phone's screen. The camera opens first; the shutter starts and stops recording.
/// While the screen shows, this phone is the team's camera: it streams whenever the team stream
/// runs, and its recording rolls over to a new file each time the match on air changes. Taps on
/// the picture score the selected match.
@MainActor final class LiveModel: ObservableObject {
    /// The status light: LIVE (viewers see this camera), REC (recording only) or OFF.
    enum Light: Equatable { case live, rec, off }

    /// A few seconds of feedback over the picture: "Saved to Photos: Eagles vs Hawks".
    struct Toast: Equatable {
        let id = UUID()
        let text: String
        var saved: Bool { text.hasPrefix("Saved to Photos") }
    }

    nonisolated static let toastDuration: Duration = .seconds(4)

    let day: MatchDayModel
    let film: FilmModel
    let camera: CameraModel
    let streaming: CameraStreamModel
    let access: TeamAccess

    /// Filmed at least once here, so taps score rather than focus.
    @Published private(set) var hasFilmed = false
    @Published private(set) var toast: Toast?

    private var bag: Set<AnyCancellable> = []
    private var boardChanges: AnyCancellable?
    private var toastTimer: Task<Void, Never>?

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
        // Another phone took the camera: this one's video is saved, named as the shutter would.
        streaming.$status.removeDuplicates().sink { [weak self] status in
            guard case .moved = status, let self, self.film.canStop else { return }
            Task { await self.stopRecording() }
        }.store(in: &bag)
        // Every new recording message shows for a moment ("Saved to Photos: …"). A failed
        // recording's message stays up as a banner instead.
        film.$message.dropFirst().sink { [weak self] message in
            guard let self, let message, self.film.state != .failed else { return }
            self.show(message)
        }.store(in: &bag)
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
        guard film.canStart, !isMoved else { return }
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

    private func show(_ text: String) {
        toast = Toast(text: text)
        toastTimer?.cancel()
        toastTimer = Task { [weak self] in
            try? await Task.sleep(for: Self.toastDuration)
            guard !Task.isCancelled else { return }
            self?.toast = nil
        }
    }

    var isRecording: Bool { film.state == .recording || film.state == .starting }
    var canPressShutter: Bool { isRecording || (film.canStart && camera.state == .ready && !isMoved) }
    /// A match in progress scores on tap; before that, a tap focuses.
    var tapsScore: Bool {
        guard let board, board.snapshot?.status == .active else { return false }
        if isRecording || hasFilmed { return true }
        guard let score = board.snapshot?.score else { return false }
        return score.set > 1 || score.points(.team1) + score.points(.team2) > 0
    }

    /// LIVE while the team stream is live and this phone is sending it; REC while it only records.
    var light: Light {
        guard isRecording || film.state == .stopping else { return .off }
        return streaming.status == .live && day.stream?.state == .live ? .live : .rec
    }

    /// The team stream in a few words beside REC or OFF ("Stream off", "Reconnecting…"); nil
    /// while LIVE, when the stream's health shows instead. `warning` when viewers miss this camera.
    var streamNote: (text: String, warning: Bool)? {
        guard let stream = day.stream else { return nil }
        switch stream.state {
        case .off, .unknown: return ("Stream off", false)
        case .starting: return ("Stream starting…", false)
        case .ending: return ("Stream ending…", false)
        case .live:
            guard isRecording else { return ("Stream live", true) }
            switch streaming.status {
            case .live: return nil
            case .reconnecting: return ("Reconnecting…", true)
            default: return ("Connecting…", false)
            }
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
        if isMoved { return nil }
        return streaming.message
    }

    /// The phone that took the camera: "Streaming moved to <phone>", with Take over.
    var movedTo: String? { if case .moved(let phone) = streaming.status { phone } else { nil } }
    var isMoved: Bool { movedTo != nil }
}
