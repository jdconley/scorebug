import AVFoundation
import Combine
import Foundation
import ScorebugMedia

struct CurrentCapture: Sendable {
    let id: String
    let startedAt: String
    let tap: PublishingTap
    let profile: ArchiveProfile
    init(id: String, startedAt: String, tap: PublishingTap, profile: ArchiveProfile = .init()) {
        self.id = id; self.startedAt = startedAt; self.tap = tap; self.profile = profile
    }
}

/// Offline recording has no dependency on match setup, credentials or a server.
@MainActor final class FilmModel: ObservableObject {
    enum State: String { case idle, starting, recording, stopping, failed }
    @Published private(set) var currentCapture: CurrentCapture?
    var onCaptureChanged: ((CurrentCapture?) -> Void)?
    var onCaptureFinished: ((CurrentCapture, Bool) -> Void)?
    @Published private(set) var state: State = .idle
    @Published private(set) var message: String?
    @Published private(set) var recordings: [RecordingEntry] = []
    /// Recordings being moved into Photos right now.
    @Published private(set) var savingIDs: Set<String> = []
    /// "Eagles vs Hawks" for a recording's id, when it filmed a match. Names the file in Photos.
    var recordingTitle: ((String) -> String?)?
    @Published private(set) var elapsedSeconds: Double = 0
    @Published private(set) var freeBytes: Int64?
    @Published private(set) var queueItems = 0
    @Published private(set) var queueBytes = 0
    @Published private(set) var writtenSamples = 0
    @Published private(set) var isScanning = false
    private var rescan = false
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
    private var draft: RecordingDraft?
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
        message = nil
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
            let session = try RecordingSession(sink: created.sink, maxItems: 96 * max(1, profile.framesPerSecond / 30),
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
            let capture = CaptureRecording(source: source, session: session, publishingTap: tap)
            recorder = capture
            try await capture.start()
            guard state == .starting else { throw RecordingSessionError.cancelled }
            let context = CurrentCapture(id: created.id, startedAt: ISO8601DateFormatter().string(from: Date()), tap: tap, profile: profile)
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

    /// One shutdown joins startup, source quiescence, draining and durable status.
    /// A stop while permission/capture preparation is pending cancels that start.
    func stop() async {
        if let shutdown { await shutdown.value; return }
        guard canStop else { return }
        let wasStarting = state == .starting
        state = .stopping
        let endedCapture = currentCapture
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
            if let draft {
                do { try await library.finish(id: draft.id, failure: failure) }
                catch { failure = error.localizedDescription }
            }
            #if DEBUG
            if let closedDiagnostics, closedDiagnostics.recordingID == draft?.id,
               let writer = archivePressureWriter {
                // Export remains part of this joined stop. A diagnostic I/O error
                // must never replace the recording outcome or permit early restart.
                try? await writer(closedDiagnostics)
            }
            if let closedFileStatistics, closedFileStatistics.closed, let id = draft?.id,
               let writer = fileFixtureStatisticsWriter {
                try? await writer(id, closedFileStatistics)
            }
            fileFixtureSource = nil
            archivePressureDiagnostics = nil
            #endif
            self.recorder = nil
            let finishedID = draft?.id
            draft = nil
            startup = nil
            if let endedCapture { onCaptureFinished?(endedCapture, failure != nil) }
            state = failure == nil ? .idle : .failed
            message = failure ?? "Saving to Photos…"
            // Into Photos on its own, so the stop (and the screen waiting on it) never waits for it.
            if failure == nil, let finishedID {
                savingIDs.insert(finishedID)
                Task { await self.moveToPhotos(id: finishedID) }
            }
            await refreshRecordings()
        }
        shutdown = pending
        await pending.value
    }

    func refreshRecordings() async {
        // Cached rows while the camera runs: the list can't change until it stops.
        guard state == .idle || state == .failed else { return }
        // One scan at a time; a request during it (a recording just finished) scans once more.
        guard !isScanning else { rescan = true; return }
        isScanning = true
        repeat {
            rescan = false
            do { recordings = try await library.list(excludingID: draft?.id) }
            catch { message = "Recordings could not be read: \(error.localizedDescription)" }
        } while rescan
        isScanning = false
        await readFreeSpace()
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
        await moveToPhotos(id: id)
    }

    /// The id is already in `savingIDs`; this takes it out when done.
    private func moveToPhotos(id: String) async {
        if !recordings.contains(where: { $0.id == id }) { await refreshRecordings() }
        let title = recordingTitle?(id)
        let startedAt = recordings.first { $0.id == id }?.createdAt ?? Date()
        do {
            _ = try await library.saveToPhotos(id: id, fileName: RecordingName.fileName(startedAt: startedAt, title: title))
            message = "Saved to Photos: \(title ?? "Scorebug")"
        } catch PhotoImportError.accessDenied {
            message = "Not saved to Photos. Allow Scorebug to add photos in Settings, then tap Save."
        } catch {
            message = "Not saved to Photos: \(error.localizedDescription) The video is still in Scorebug."
        }
        savingIDs.remove(id)
        await refreshRecordings()
    }

    /// Ready to play at once; nil (with a message) when the recording can't be read.
    func playback(id: String) async -> ArchivePlayback? {
        do { return try await library.playback(id: id) }
        catch { message = "Couldn't play that video: \(error.localizedDescription)"; return nil }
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
