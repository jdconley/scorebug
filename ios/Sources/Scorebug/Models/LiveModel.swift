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

    /// A few seconds of news over the picture: "Saved to Photos: Eagles vs Hawks".
    struct Toast: Equatable {
        let id = UUID()
        let text: String
        let saved: Bool
    }

    /// How long a toast shows.
    var toastDuration: Duration = .seconds(4)

    let day: MatchDayModel
    let film: FilmModel
    let camera: CameraModel
    let streaming: CameraStreamModel
    let access: TeamAccess

    /// Filmed at least once here, so taps score rather than focus.
    @Published private(set) var hasFilmed = false
    @Published private(set) var toast: Toast?
    /// A recording problem ("Couldn't start a new video. Still recording."). It stays until the
    /// recording starts or stops, or it's dismissed.
    @Published private(set) var recordingProblem: String?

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
        // A match leaving the air closes its file; the camera and the stream keep going. This
        // goes on after another phone takes the camera: only the streaming moves, and this phone
        // keeps recording until its shutter stops it.
        streaming.onAirChanged = { [weak self] from, to in
            guard let self else { return }
            if let from {
                let title = self.streaming.closingTitle(for: from)
                // A late end can arrive with the next match already on air (both made offline): then the
                // footage after the end is that match's start, and is named as its own file will be.
                let tailTitle = to.map { self.streaming.closingTitle(for: $0) } ?? self.streaming.warmupTitle
                let startsNext = to != nil
                Task {
                    await self.film.rollover(closing: title, endedAt: { [weak self] in await self?.endedAt(of: from) },
                                             tailTitle: tailTitle, startsMatchOnAir: startsNext)
                }
            } else if to != nil {
                self.film.markMatchOnAir()
            }
        }
        // News shows for a moment ("Saved to Photos: …"); a problem stays up as a banner.
        film.$notice.dropFirst().sink { [weak self] notice in
            guard let self, let notice else { return }
            switch notice.kind {
            case .problem: self.recordingProblem = notice.text
            case .progress, .saved: self.show(Toast(text: notice.text, saved: notice.kind == .saved))
            }
        }.store(in: &bag)
        // The recording starting or stopping moves on from an old problem.
        film.$state.removeDuplicates().dropFirst().sink { [weak self] state in
            if state == .starting || state == .stopping { self?.recordingProblem = nil }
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
        guard film.canStart else { return }
        await camera.settle()
        guard film.canStart, camera.state == .ready else { return }
        film.select(camera.settings.profile)
        await film.start()
        if film.state == .recording { hasFilmed = true }
    }

    /// Saves the video, named after the last match on air during it (or discards an automatic
    /// post-match rollover tail when `discardPostMatchTail` is true).
    func stopRecording(discardPostMatchTail: Bool = false) async {
        await film.stop(namedBy: streaming, discardIfPostMatchRollover: discardPostMatchTail)
    }

    /// Stops recording (discarding any short automatic post-match rollover tail) and ends the team
    /// stream in parallel, used from the post-match recap card.
    func stopRecordingAndStream() async {
        async let stoppedCamera: Void = stopRecording(discardPostMatchTail: true)
        async let endedStream: Void = day.endStream()
        _ = await (stoppedCamera, endedStream)
    }

    /// Leaves the camera: saves the video and stops being the team's camera.
    func leave() async {
        await stopRecording()
        streaming.onAirChanged = nil
        streaming.release()
    }

    func dismissProblem() { recordingProblem = nil }

    /// When a match that left the air ended, by the server: the end's own time, which for an end
    /// made offline is when it was made, maybe minutes ago. The schedule is read again when it
    /// doesn't show the end yet: twice at most, as a read already under way may predate the change.
    /// Nil for a match that left the air without ending, known as soon as a read shows it off the
    /// air but not ended. Cancelled (the rollover gave up), it reads no more.
    func endedAt(of matchID: String) async -> Date? {
        for attempt in 0...2 {
            let match = day.matches.first { $0.id == matchID }
            if let match, match.status == .ended { return match.endedAt }
            if attempt > 0, let stream = day.stream, stream.onAirMatchId != matchID { return nil }
            if Task.isCancelled { return nil }
            if attempt < 2 { await day.refresh() }
        }
        return nil
    }

    private func show(_ toast: Toast) {
        self.toast = toast
        toastTimer?.cancel()
        toastTimer = Task { [weak self, toastDuration] in
            try? await Task.sleep(for: toastDuration)
            guard !Task.isCancelled else { return }
            self?.toast = nil
        }
    }

    var isRecording: Bool { film.state == .recording || film.state == .starting }
    /// Recording, or saving what was just recorded.
    var isFilming: Bool { isRecording || film.state == .stopping }
    /// Recording an automatic post-match rollover clip with no new match on air yet.
    var hasPostMatchTail: Bool { isRecording && film.isPostMatchRollover }
    /// Moved or not: a phone that isn't the camera records only.
    var canPressShutter: Bool { isRecording || (film.canStart && camera.state == .ready) }
    /// A match in progress scores on tap; before that, a tap focuses.
    var tapsScore: Bool {
        guard let board, board.snapshot?.status == .active else { return false }
        if isRecording || hasFilmed { return true }
        guard let score = board.snapshot?.score else { return false }
        return score.set > 1 || score.points(.team1) + score.points(.team2) > 0
    }

    /// LIVE while the team stream is live and this phone is sending it; REC while it only records
    /// (or saves), including after another phone took the camera.
    var light: Light {
        guard isFilming else { return .off }
        return streaming.status == .live && day.stream?.state == .live ? .live : .rec
    }

    /// The team stream in a few words beside REC or OFF ("Stream off", "Reconnecting…"); nil
    /// while LIVE (the stream's health shows instead), while saving, and once another phone has
    /// the camera (the moved notice says so). `warning` when viewers miss this camera.
    var streamNote: (text: String, warning: Bool)? {
        guard let stream = day.stream, !isMoved else { return nil }
        switch stream.state {
        case .off, .unknown: return ("Stream off", false)
        case .starting: return ("Stream starting…", false)
        case .ending: return ("Stream ending…", false)
        case .live:
            guard isFilming else { return ("Stream live", true) }
            guard isRecording else { return nil }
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
        if let recordingProblem { return recordingProblem }
        if isMoved { return nil }
        return streaming.message
    }

    /// The phone that took the camera: "Streaming moved to <phone>", with Take over.
    var movedTo: String? { if case .moved(let phone) = streaming.status { phone } else { nil } }
    var isMoved: Bool { movedTo != nil }
}
