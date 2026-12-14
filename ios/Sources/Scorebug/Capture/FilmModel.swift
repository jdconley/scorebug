import AVFoundation
import Combine
import Foundation
import os
import ScorebugMedia

struct CurrentCapture: Sendable {
    let id: String
    let startedAt: String
    let tap: PublishingTap
    /// The camera preview frames for the team's phones; on only while someone is looking.
    let frames: PreviewFrameTap
    let profile: ArchiveProfile
    init(id: String, startedAt: String, tap: PublishingTap, frames: PreviewFrameTap = PreviewFrameTap(),
         profile: ArchiveProfile = .init()) {
        self.id = id; self.startedAt = startedAt; self.tap = tap; self.frames = frames; self.profile = profile
    }
}

/// Offline recording has no dependency on match setup, credentials or a server. One camera
/// session (start to stop) records one file, or several when it rolls over between matches.
@MainActor final class FilmModel: ObservableObject {
    enum State: String { case idle, starting, recording, stopping, failed }
    @Published private(set) var currentCapture: CurrentCapture?
    /// The camera session started or stopped; never fired at a rollover.
    var onCaptureChanged: ((CurrentCapture?) -> Void)?
    @Published private(set) var state: State = .idle
    /// What the recording last had to say, and whether it's news or a problem.
    struct Message: Equatable {
        enum Kind: Equatable {
            /// On its way: "Saving to Photos…".
            case progress
            /// "Saved to Photos: Eagles vs Hawks".
            case saved
            /// Needs attention: a video that didn't close, didn't save or didn't start.
            case problem
        }
        let text: String
        let kind: Kind
        static func problem(_ text: String) -> Message { Message(text: text, kind: .problem) }
    }
    @Published private(set) var notice: Message?
    var message: String? { notice?.text }
    @Published private(set) var recordings: [RecordingEntry] = []
    /// True when the active file started automatically from a match-end rollover with no new match
    /// on air yet. Stopping from the post-match recap discards this trailing clip instead of
    /// dumping a short warmup video into Photos.
    @Published private(set) var isPostMatchRollover = false
    /// Recordings being moved into Photos right now.
    @Published private(set) var savingIDs: Set<String> = []
    /// Recordings being deleted right now.
    @Published private(set) var deletingIDs: Set<String> = []
    /// "Eagles vs Hawks" for a recording's id, when it filmed a match. Names the file in Photos.
    var recordingTitle: ((String) -> String?)?
    /// A closed recording got its name (id, title), to keep for `recordingTitle`.
    var onRecordingTitled: ((String, String) -> Void)?
    /// Recordings deleted by the user or pruned because they were removed from Photos.
    var onRecordingsRemoved: (([String]) -> Void)?
    @Published private(set) var elapsedSeconds: Double = 0
    @Published private(set) var freeBytes: Int64?
    @Published private(set) var queueItems = 0
    @Published private(set) var queueBytes = 0
    @Published private(set) var writtenSamples = 0
    @Published private(set) var isScanning = false
    private var rescan = false
    private var rescanPrune = false
    var canStart: Bool { state == .idle || state == .failed }
    var canStop: Bool { state == .starting || state == .recording }
    private let library: RecordingLibrary
    @Published private(set) var profile: ArchiveProfile
    /// What the next recording is. Refused while one runs.
    @discardableResult func select(_ profile: ArchiveProfile) -> Bool {
        guard canStart else { return false }
        self.profile = profile
        return true
    }
    private let sourceFactory: (ArchiveProfile) throws -> any CaptureSource
    private let sinkFactory: RecordingLibrary.SinkFactory
    private let durationReader: @Sendable (any RecordingArchiveSink) -> Double?
    /// The file being recorded now.
    private var draft: RecordingDraft?
    private var rolling: RollingArchiveSink?
    private var rolloverTask: Task<Void, Never>?
    /// A rollover's title while its next file hasn't started: if it never does, recording carries
    /// on in this file, and this is still its name.
    private var pendingTitle: String?
    private var recorder: CaptureRecording?
    private var startup: Task<Void, Error>?
    private var shutdown: Task<Void, Never>?
    private var readingDuration = false
    #if DEBUG
    // Automatic diagnostics are restricted to the explicitly flagged simulator
    // fixture. Mac tests inject both dependencies without changing public factories.
    var archivePressureFactory: ((String) -> ArchivePressureDiagnostics)? = {
        #if targetEnvironment(simulator)
        guard ArchivePressureFixture.requested(environment: ProcessInfo.processInfo.environment) else { return nil }
        return { ArchivePressureDiagnostics(recordingID: $0) }
        #else
        return nil
        #endif
    }()
    var archivePressureWriter: ((ArchivePressureDiagnostics.Snapshot) async throws -> Void)? = {
        #if targetEnvironment(simulator)
        return { try await ArchivePressureFixture.writeClosed($0) }
        #else
        return nil
        #endif
    }()
    private var archivePressureDiagnostics: ArchivePressureDiagnostics?
    var fileFixtureStatisticsWriter: ((String, FileFixtureStatistics) async throws -> Void)? = {
        #if targetEnvironment(simulator)
        return { try await FileFixtureDiagnostics.writeClosed(recordingID: $0, statistics: $1) }
        #else
        return nil
        #endif
    }()
    private var fileFixtureSource: FileFixtureCameraSource?
    #endif

    convenience init(library: RecordingLibrary = RecordingLibrary(), profile: ArchiveProfile = ArchiveProfile(),
         sourceFactory: @escaping () throws -> any CaptureSource,
         sinkFactory: @escaping RecordingLibrary.SinkFactory = RecordingLibrary.defaultSinkFactory,
         durationReader: @escaping @Sendable (any RecordingArchiveSink) -> Double? = {
             ($0 as? SegmentedArchiveSink)?.writer.acceptedDuration
         }) {
        self.init(library: library, profile: profile, configuredSourceFactory: { _ in try sourceFactory() },
                  sinkFactory: sinkFactory, durationReader: durationReader)
    }

    init(library: RecordingLibrary = RecordingLibrary(), profile: ArchiveProfile = ArchiveProfile(),
         configuredSourceFactory: @escaping (ArchiveProfile) throws -> any CaptureSource,
         sinkFactory: @escaping RecordingLibrary.SinkFactory = RecordingLibrary.defaultSinkFactory,
         durationReader: @escaping @Sendable (any RecordingArchiveSink) -> Double? = {
             ($0 as? SegmentedArchiveSink)?.writer.acceptedDuration
         }) {
        self.library = library
        self.profile = profile
        self.sourceFactory = configuredSourceFactory
        self.sinkFactory = sinkFactory
        self.durationReader = durationReader
    }

    func start() async {
        guard canStart else { return }
        state = .starting
        notice = nil
        isPostMatchRollover = false
        elapsedSeconds = 0
        queueItems = 0
        queueBytes = 0
        writtenSamples = 0
        shutdown = nil
        let pending = Task {
            let created = try await library.begin(profile: profile, sinkFactory: sinkFactory)
            draft = created
            let source: any CaptureSource
            do {
                // Do not construct a source after cancellation during archive setup.
                guard state == .starting else { throw RecordingSessionError.cancelled }
                source = try sourceFactory(profile)
            } catch {
                // No RecordingSession has taken ownership of this sink yet.
                created.sink.cancel()
                throw error
            }
            // The stream is 30 frames a second at most, whatever is recorded.
            let tap = PublishingTap(maxVideoRate: profile.framesPerSecond > 30 ? 30 : nil)
            let rolling = RollingArchiveSink(first: created.sink)
            self.rolling = rolling
            let session = try RecordingSession(sink: rolling, maxItems: 96 * max(1, profile.framesPerSecond / 30),
                                               maxBytes: 24 * 1024 * 1024 * profile.captureQueueScale, dropsVideoWhenBusy: true)
            #if DEBUG
            fileFixtureSource = source as? FileFixtureCameraSource
            if let owner = archivePressureFactory?(created.id), owner.snapshot.recordingID == created.id {
                archivePressureDiagnostics = owner
                session.attachArchivePressureDiagnostics(owner)
                (source as? FixtureCameraSource)?.attachArchivePressureDiagnostics(owner)
                fileFixtureSource?.attachArchivePressureDiagnostics(owner)
                (created.sink as? SegmentedArchiveSink)?.writer.attachArchivePressureDiagnostics(owner)
            }
            #endif
            let frames = PreviewFrameTap()
            let capture = CaptureRecording(source: source, session: session, publishingTap: tap, frameTap: frames)
            recorder = capture
            try await capture.start()
            guard state == .starting else { throw RecordingSessionError.cancelled }
            let context = CurrentCapture(id: created.id, startedAt: ISO8601DateFormatter().string(from: Date()), tap: tap, frames: frames, profile: profile)
            currentCapture = context
            onCaptureChanged?(context)
        }
        startup = pending
        let result = await pending.result
        guard state == .starting else { return }
        switch result {
        case .success:
            state = .recording
            await pollHealth()
        case .failure:
            await stop()
        }
    }

    /// Closes the current file, saves it to Photos as `title`, and keeps recording into the next
    /// one: the camera, its tap and `currentCapture` keep running. One rollover at a time. If the
    /// next file can't start, recording carries on in this one, which keeps `title`.
    ///
    /// `endedAt` says when the match really ended (nil: it didn't). An end made offline reaches this
    /// phone late, so the closed file also holds what was filmed after it: the file is cut at the
    /// segment nearest that time, and the rest is saved as its own video, `tailTitle` (the match
    /// on air now, else "Eagles warmup"), named for it. An end heard within `lateEnd` is an
    /// ordinary rollover. Finding out may take a server read: it runs alongside the switch, and
    /// only the save waits for it, so neither the switch nor a stop does. It is cancelled when the
    /// rollover gives up.
    /// A new match went on air while this file records, so it now holds match footage and must be
    /// saved rather than discarded as a post-match tail.
    func markMatchOnAir() {
        isPostMatchRollover = false
    }

    func rollover(closing title: String, endedAt: @escaping @MainActor () async -> Date?, tailTitle: String,
                  startsMatchOnAir: Bool = false) async {
        while let running = rolloverTask {
            await running.value
            if rolloverTask == running { rolloverTask = nil }
        }
        guard state == .recording, let rolling, let old = draft else { return }
        let task = Task {
            await self.roll(rolling, from: old, closing: title, endedAt: endedAt, tailTitle: tailTitle,
                            startsMatchOnAir: startsMatchOnAir)
        }
        rolloverTask = task
        await task.value
        if rolloverTask == task { rolloverTask = nil }
    }

    /// How late an end can be heard and still close the file whole. Heartbeats come every 2 s, so an
    /// end made online arrives a few seconds late; cutting for that would leave a clip of a few
    /// seconds in Photos after every match.
    static let lateEnd: TimeInterval = 10
    /// The phone's clock, for how late an end was heard (tests set it).
    var now: () -> Date = { Date() }
    private static let log = Logger(subsystem: "live.scorebug", category: "recordings")

    private func roll(_ rolling: RollingArchiveSink, from old: RecordingDraft, closing title: String,
                      endedAt: @escaping @MainActor () async -> Date?, tailTitle: String,
                      startsMatchOnAir: Bool) async {
        pendingTitle = title
        let ended = Task { await endedAt() }
        // The next file's folder is made only now, and removed if the switch doesn't happen.
        let next: RecordingDraft
        do { next = try await library.begin(profile: profile, sinkFactory: sinkFactory) }
        catch { ended.cancel(); notice = .problem(Self.rolloverFailed); return }
        // The switch comes at the next frame, so the closed file ends now: how long ago the match
        // ended is how far before its end to cut.
        let switchedAt = now()
        do { _ = try await rolling.roll(to: next.sink) }
        catch RollingArchiveError.previousFileFailed {
            // The switch happened: the next file is recording. The old one keeps what it got and
            // is left in Recordings to recover.
            ended.cancel()
            adopt(next, closing: old, title: title, startsMatchOnAir: startsMatchOnAir)
            try? await library.finish(id: old.id, failure: "This video didn't close properly. Recover what was recorded.")
            notice = .problem("\(title) didn't close properly. Recover it in Recordings.")
            return
        } catch {
            // No switch (the next file didn't start, or the camera stopped first): the old file
            // is still recording.
            ended.cancel()
            next.sink.cancel()
            await library.discard(id: next.id)
            if state == .recording { notice = .problem(Self.rolloverFailed) }
            return
        }
        adopt(next, closing: old, title: title, startsMatchOnAir: startsMatchOnAir)
        do { try await library.finish(id: old.id, failure: nil) }
        catch { ended.cancel(); notice = .problem("\(title) wasn't saved: \(error.localizedDescription)"); return }
        savingIDs.insert(old.id)
        Task {
            var tail: String?
            if let endedAt = await ended.value, switchedAt.timeIntervalSince(endedAt) > Self.lateEnd {
                // Not cut (no room for the copy, say): the match's video keeps the end; nothing is
                // lost.
                do {
                    tail = try await library.splitTail(id: old.id, endedSecondsBeforeEnd: switchedAt.timeIntervalSince(endedAt),
                                                       startedAt: endedAt)
                } catch {
                    Self.log.error("Not cut at the match's end, saved whole: \(String(describing: error), privacy: .public)")
                }
            }
            if let tail {
                self.onRecordingTitled?(tail, tailTitle)
                self.savingIDs.insert(tail)
                // The short tail first, so the news that stays up names the match.
                await self.moveToPhotos(id: tail, title: tailTitle)
            }
            await self.moveToPhotos(id: old.id, title: title)
        }
    }
    private static let rolloverFailed = "Couldn't start a new video. Still recording."

    private func adopt(_ next: RecordingDraft, closing old: RecordingDraft, title: String, startsMatchOnAir: Bool) {
        pendingTitle = nil
        draft = next
        elapsedSeconds = 0
        isPostMatchRollover = !startsMatchOnAir
        onRecordingTitled?(old.id, title)
    }

    /// One shutdown joins startup, source quiescence, draining and durable status.
    /// A stop while permission/capture preparation is pending cancels that start.
    /// The last file is saved to Photos as `title` (else the name `recordingTitle` knows), unless
    /// `discardIfPostMatchRollover` is true and the active file is an automatic post-match tail.
    func stop(title: String? = nil, discardIfPostMatchRollover: Bool = false) async {
        if let shutdown { await shutdown.value; return }
        guard canStop else { return }
        let wasStarting = state == .starting
        state = .stopping
        currentCapture = nil
        onCaptureChanged?(nil)
        if wasStarting { recorder?.cancel() }
        let pending = Task {
            let setup = await startup?.result
            var failure: String?
            if case .failure(let error) = setup { failure = describe(error) }
            if wasStarting, failure == nil { failure = "Recording stopped before capture was ready." }
            #if DEBUG
            var closedDiagnostics: ArchivePressureDiagnostics.Snapshot?
            var closedFileStatistics: FileFixtureStatistics?
            #endif
            if let recorder {
                do { _ = try await recorder.stop() }
                catch { failure = describe(error) }
                #if DEBUG
                // Freeze before metrics/storage reads can wait on unrelated I/O.
                closedDiagnostics = archivePressureDiagnostics?.close(snapshot: recorder.snapshot)
                closedFileStatistics = fileFixtureSource?.statistics
                #endif
                await updateCounters(recorder)
            }
            // The session has finished, so a rollover in flight has switched files or given up.
            await rolloverTask?.value
            let discardingTail = discardIfPostMatchRollover && isPostMatchRollover && failure == nil
            if let draft {
                if discardingTail {
                    await library.discard(id: draft.id)
                } else {
                    do { try await library.finish(id: draft.id, failure: failure) }
                    catch { failure = error.localizedDescription }
                }
            }
            #if DEBUG
            if !discardingTail, let closedDiagnostics, closedDiagnostics.recordingID == draft?.id,
               let writer = archivePressureWriter {
                // Export remains part of this joined stop. A diagnostic I/O error
                // must never replace the recording outcome or permit early restart.
                try? await writer(closedDiagnostics)
            }
            if !discardingTail, let closedFileStatistics, closedFileStatistics.closed, let id = draft?.id,
               let writer = fileFixtureStatisticsWriter {
                try? await writer(id, closedFileStatistics)
            }
            fileFixtureSource = nil
            archivePressureDiagnostics = nil
            #endif
            self.recorder = nil
            let finishedID = draft?.id
            let finishedTitle = finishedID.flatMap { pendingTitle ?? title ?? recordingTitle?($0) }
            if !discardingTail, let finishedID, let finishedTitle { onRecordingTitled?(finishedID, finishedTitle) }
            draft = nil
            rolling = nil
            rolloverTask = nil
            pendingTitle = nil
            startup = nil
            isPostMatchRollover = false
            state = failure == nil ? .idle : .failed
            if !discardingTail {
                notice = failure.map(Message.problem) ?? Message(text: "Saving to Photos…", kind: .progress)
                // Into Photos on its own, so the stop (and the screen waiting on it) never waits for it.
                if failure == nil, let finishedID {
                    savingIDs.insert(finishedID)
                    Task { await self.moveToPhotos(id: finishedID, title: finishedTitle) }
                }
            }
            await refreshRecordings()
        }
        shutdown = pending
        await pending.value
    }

    func refreshRecordings(pruneMissingPhotos: Bool = false) async {
        // Cached rows while the camera runs: the list can't change until it stops.
        guard state == .idle || state == .failed else { return }
        // One scan at a time; a request during it (a recording just finished) scans once more.
        guard !isScanning else {
            rescan = true
            rescanPrune = rescanPrune || pruneMissingPhotos
            return
        }
        isScanning = true
        var shouldPrune = pruneMissingPhotos
        repeat {
            rescan = false
            rescanPrune = false
            if shouldPrune {
                let pruned = await library.pruneMissingPhotos(excludingID: draft?.id)
                if !pruned.isEmpty { onRecordingsRemoved?(pruned) }
            }
            do { recordings = try await library.list(excludingID: draft?.id) }
            catch { notice = .problem("Recordings could not be read: \(error.localizedDescription)") }
            shouldPrune = rescanPrune
        } while rescan
        isScanning = false
        await readFreeSpace()
    }

    /// Deletes a recording from Scorebug (and from Photos when it was already saved there).
    func delete(id: String) async {
        guard canStart, !savingIDs.contains(id), !deletingIDs.contains(id) else { return }
        deletingIDs.insert(id)
        defer { deletingIDs.remove(id) }
        do {
            try await library.delete(id: id)
            notice = nil
            onRecordingsRemoved?([id])
            await refreshRecordings()
        } catch PhotoDeleteError.cancelled {
            // User cancelled the Photos confirmation sheet; leave the row and stay quiet.
        } catch let error as PhotoDeleteError {
            notice = .problem(error.localizedDescription)
        } catch {
            notice = .problem("Couldn't delete that video: \(error.localizedDescription)")
        }
    }

    /// Publishes only a change worth redrawing for; this runs twice a second.
    private func readFreeSpace() async {
        let bytes = await library.availableBytes()
        if bytes.map({ $0 / 50_000_000 }) != freeBytes.map({ $0 / 50_000_000 }) { freeBytes = bytes }
    }

    /// Puts a recording in Photos: the Save button, and Recover for an interrupted one.
    func save(id: String) async {
        guard !savingIDs.contains(id) else { return }
        savingIDs.insert(id)
        await moveToPhotos(id: id, title: recordingTitle?(id))
    }

    /// The id is already in `savingIDs`; this takes it out when done.
    private func moveToPhotos(id: String, title: String?) async {
        do {
            _ = try await library.saveToPhotos(id: id, title: title)
            notice = Message(text: "Saved to Photos: \(title ?? "Scorebug")", kind: .saved)
        } catch PhotoImportError.accessDenied {
            notice = .problem("Not saved to Photos. Allow Scorebug to add photos in Settings, then tap Save.")
        } catch {
            notice = .problem("Not saved to Photos: \(error.localizedDescription) The video is still in Scorebug.")
        }
        savingIDs.remove(id)
        await refreshRecordings()
    }

    /// Ready to play at once; nil (with a message) when the recording can't be read.
    func playback(id: String) async -> ArchivePlayback? {
        do { return try await library.playback(id: id) }
        catch { notice = .problem("Couldn't play that video: \(error.localizedDescription)"); return nil }
    }

    func thumbnail(id: String) async -> URL? { await library.thumbnail(id: id) }

    /// The whole video as one file, for Share before it's in Photos; nil when there isn't one yet.
    func shareableFile(id: String) async -> URL? { try? await library.shareableFile(id: id) }

    /// Called at a modest UI cadence; no per-sample MainActor tasks are created.
    func pollHealth() async {
        if let recorder {
            await updateCounters(recorder)
            if self.recorder === recorder, recorder.snapshot.failure != nil, state == .recording { await stop() }
        }
        await readFreeSpace()
    }

    private func updateCounters(_ recording: CaptureRecording) async {
        guard recorder === recording else { return }
        // Session/mailbox counters use only short locks; they do not access disk.
        let snapshot = recording.snapshot
        queueItems = snapshot.queue.currentItems
        queueBytes = snapshot.queue.currentBytes
        writtenSamples = snapshot.writtenSamples
        guard !readingDuration, let draft else { return }
        readingDuration = true
        let recordingID = draft.id
        let sink = draft.sink
        let readDuration = durationReader
        // Scalar duration reads avoid segment storage but still share the writer's
        // lifecycle lock. Keep native writer waits off MainActor, with at most one
        // read outstanding across all recordings.
        let duration = await Task.detached(priority: .utility) { readDuration(sink) }.value
        readingDuration = false
        guard recorder === recording, self.draft?.id == recordingID else { return }
        if let duration, duration.isFinite, duration >= 0 { elapsedSeconds = duration }
    }

    private func describe(_ error: Error) -> String {
        guard let error = error as? RecordingSessionError else { return error.localizedDescription }
        switch error {
        case .captureFailed(let reason): return "\(reason). Any video already saved was kept. Check Recordings for recovery options."
        case .overflow: return "The recording queue filled. Any video already saved was kept. Check Recordings for recovery options."
        case .backpressureTimedOut: return "Storage could not keep up with capture. Any video already saved was kept. Check Recordings for recovery options."
        case .cancelled: return "Recording was interrupted before completion. Any video already saved was kept. Check Recordings for recovery options."
        default: return "Recording failed (\(error)). Any video already saved was kept. Check Recordings for recovery options."
        }
    }
}
