import AVFoundation
import Foundation
import ScorebugMedia
import ScorebugCore
import XCTest

private let uhd = ArchiveProfile(CameraFormat(resolution: .uhd2160, framesPerSecond: 60))

@MainActor final class FilmModelTests: XCTestCase {
    func testProfileConfiguresSourceAndArchiveAndLocksDuringCapture() async throws {
        let root = testRecordingRoot()
        defer { try? FileManager.default.removeItem(at: root) }
        var sourceProfiles: [ArchiveProfile] = []
        let model = FilmModel(library: RecordingLibrary(rootDirectory: root, importer: FakeImporter()), configuredSourceFactory: { profile in
            sourceProfiles.append(profile)
            return FilmTestSource()
        }, sinkFactory: testArchiveSink)
        XCTAssertEqual(model.profile, ArchiveProfile())
        XCTAssertTrue(model.select(uhd))
        await model.start()
        XCTAssertEqual(model.state, .recording)
        XCTAssertFalse(model.select(ArchiveProfile()))
        XCTAssertEqual(model.currentCapture?.profile, uhd)
        let id = try XCTUnwrap(model.currentCapture?.id)
        XCTAssertEqual(sourceProfiles, [uhd])
        let archive = try ArchiveSegmentStore.recover(directory: root.appendingPathComponent(id))
        XCTAssertEqual(archive.profile, uhd)
        await model.stop()
        XCTAssertTrue(model.select(ArchiveProfile()))
        await model.start()
        XCTAssertEqual(sourceProfiles, [uhd, ArchiveProfile()])
        await model.stop()
    }

    private func savingFilm() -> (FilmModel, FakeImporter) {
        let root = testRecordingRoot()
        addTeardownBlock { try? FileManager.default.removeItem(at: root) }
        let importer = FakeImporter()
        let film = FilmModel(library: RecordingLibrary(rootDirectory: root, importer: importer),
                             sourceFactory: { FilmTestSource() }, sinkFactory: testArchiveSink)
        return (film, importer)
    }

    func testStoppingARecordingSavesItToPhotosWithItsMatchName() async throws {
        let (film, importer) = savingFilm()
        film.recordingTitle = { _ in "Eagles vs Hawks" }
        await film.start()
        await film.stop()
        await eventually { await importer.imports.count == 1 }
        let name = await importer.imports.first?.fileName
        XCTAssertTrue(name?.hasSuffix(" Eagles vs Hawks.mp4") == true, String(describing: name))
        await eventually { film.savingIDs.isEmpty }
        XCTAssertEqual(film.message, "Saved to Photos: Eagles vs Hawks")
        XCTAssertEqual(film.recordings.first?.status, .inPhotos)
        let row = try XCTUnwrap(film.recordings.first)
        XCTAssertEqual(name, RecordingName.fileName(startedAt: row.createdAt, title: "Eagles vs Hawks"))
    }

    func testRefusedPhotosAccessLeavesASaveButton() async throws {
        let (film, importer) = savingFilm()
        await importer.refuse()
        await film.start()
        await film.stop()
        await eventually { film.savingIDs.isEmpty && film.recordings.first?.status == .completed }
        XCTAssertEqual(film.message, "Not saved to Photos. Allow Scorebug to add photos in Settings, then tap Save.")
        // Allowing access and tapping Save puts it in Photos, named "Scorebug" with no match.
        await importer.allow()
        let id = try XCTUnwrap(film.recordings.first?.id)
        await film.save(id: id)
        XCTAssertEqual(film.message, "Saved to Photos: Scorebug")
        XCTAssertEqual(film.recordings.first?.status, .inPhotos)
        let name = await importer.imports.first?.fileName
        XCTAssertTrue(name?.hasSuffix(" Scorebug.mp4") == true, String(describing: name))
    }

    func testSourceFactoryFailureCancelsUnusedSinkAndAllowsRetry() async throws {
        let root = testRecordingRoot()
        defer { try? FileManager.default.removeItem(at: root) }
        let library = RecordingLibrary(rootDirectory: root, importer: FakeImporter())
        var reject = true
        let cancellations = SourceFactoryCancellationCounter()
        let model = FilmModel(library: library, sourceFactory: {
            if reject { throw CocoaError(.fileReadCorruptFile) }
            return FilmTestSource()
        }, sinkFactory: { directory, profile in
            SourceFactoryTestSink(wrapped: try testArchiveSink(directory, profile), cancellations: cancellations)
        })
        await model.start()
        XCTAssertEqual(model.state, .failed)
        XCTAssertNotNil(model.message)
        XCTAssertNil(model.currentCapture)
        XCTAssertTrue(model.canStart)
        let entries = try await library.list()
        XCTAssertEqual(entries.count, 1)
        XCTAssertEqual(entries.first?.status, .recoverable)
        XCTAssertEqual(cancellations.count, 1)
        reject = false
        await model.start()
        XCTAssertEqual(model.state, .recording)
        await model.stop()
        XCTAssertEqual(model.state, .idle)
        XCTAssertEqual(model.recordings.count, 2)
        XCTAssertEqual(model.recordings.filter { $0.status == .completed }.count, 1)
        XCTAssertEqual(cancellations.count, 1)
    }

    func testCaptureContextExistsOnlyWhileRecordingAndClearsBeforeShutdown() async throws {
        let root = testRecordingRoot()
        defer { try? FileManager.default.removeItem(at: root) }
        let model = FilmModel(library: RecordingLibrary(rootDirectory: root, importer: FakeImporter()), sourceFactory: { FilmTestSource() }, sinkFactory: testArchiveSink)
        var transitions: [String?] = []
        model.onCaptureChanged = { transitions.append($0?.id) }
        XCTAssertNil(model.currentCapture)
        await model.start()
        let first = try XCTUnwrap(model.currentCapture)
        XCTAssertFalse(first.startedAt.isEmpty)
        await model.stop()
        XCTAssertNil(model.currentCapture)
        XCTAssertEqual(transitions.count, 2)
        XCTAssertNil(transitions.last!)
        await model.start()
        XCTAssertNotEqual(model.currentCapture?.id, first.id)
        XCTAssertFalse(model.currentCapture?.tap === first.tap)
        await model.stop()
    }

    func testConstructionAndRefreshDoNotCreateSourceAndRecordingWorksWithoutServer() async throws {
        let root = testRecordingRoot()
        defer { try? FileManager.default.removeItem(at: root) }
        var creations = 0
        let source = FilmTestSource()
        let model = FilmModel(library: RecordingLibrary(rootDirectory: root, importer: FakeImporter()), sourceFactory: {
            creations += 1
            return source
        }, sinkFactory: testArchiveSink)
        await model.refreshRecordings()
        XCTAssertEqual(creations, 0)
        XCTAssertEqual(model.state, .idle)
        await model.start()
        XCTAssertEqual(model.state, .recording)
        XCTAssertEqual(creations, 1)
        await model.start()
        XCTAssertEqual(creations, 1)
        await model.stop()
        await model.stop()
        XCTAssertEqual(model.state, .idle)
        XCTAssertEqual(source.stopCount, 1)
        XCTAssertEqual(model.recordings.first?.status, .completed)
    }

    func testCaptureFailureIsVisibleAndPreservesRecoverableOriginal() async throws {
        let root = testRecordingRoot()
        defer { try? FileManager.default.removeItem(at: root) }
        let source = FilmTestSource()
        let model = FilmModel(library: RecordingLibrary(rootDirectory: root, importer: FakeImporter()), sourceFactory: { source }, sinkFactory: testArchiveSink)
        await model.start()
        source.interrupt()
        await model.pollHealth()
        XCTAssertEqual(model.state, .failed)
        XCTAssertNotNil(model.message)
        XCTAssertEqual(source.stopCount, 1)
        XCTAssertEqual(model.recordings.first?.status, .recoverable)
        XCTAssertTrue(model.canStart)
    }

    func testRecordingRefreshUsesCachedRowsUntilStop() async throws {
        let root = testRecordingRoot()
        defer { try? FileManager.default.removeItem(at: root) }
        let library = RecordingLibrary(rootDirectory: root, importer: FakeImporter())
        var creations = 0
        let model = FilmModel(library: library, sourceFactory: {
            creations += 1
            return FilmTestSource()
        }, sinkFactory: testArchiveSink)
        await model.refreshRecordings()
        XCTAssertTrue(model.recordings.isEmpty)
        XCTAssertEqual(creations, 0)
        await model.start()
        // Another process/relaunch could have left historical media on disk.
        let historical = try await library.begin(profile: ArchiveProfile(), sinkFactory: testArchiveSink)
        try await library.finish(id: historical.id, failure: nil)
        await model.refreshRecordings()
        XCTAssertTrue(model.recordings.isEmpty, "Opening Recordings during capture must serve cached rows")
        XCTAssertFalse(model.isScanning)
        XCTAssertEqual(creations, 1)
        await model.stop()
        XCTAssertEqual(model.recordings.count, 2)
        XCTAssertTrue(model.recordings.contains { $0.id == historical.id })
        XCTAssertEqual(creations, 1)
    }

    func testRecordingStartsWhileSavedRecordingsAreBeingRead() async throws {
        let root = testRecordingRoot()
        defer { try? FileManager.default.removeItem(at: root) }
        let gate = FilmScanStorageGate()
        let library = RecordingLibrary(rootDirectory: root, statusSync: { gate.waitOnce($0) }, importer: FakeImporter())
        let preparingDisk = Task { try await library.begin(profile: ArchiveProfile(), sinkFactory: testArchiveSink) }
        await fulfillment(of: [gate.entered], timeout: 3)
        let model = FilmModel(library: library, sourceFactory: { FilmTestSource() }, sinkFactory: testArchiveSink)
        let scan = Task { await model.refreshRecordings() }
        while !model.isScanning { await Task.yield() }
        XCTAssertTrue(model.canStart)
        let start = Task { await model.start() }
        while model.state == .idle { await Task.yield() }
        gate.release()
        let historical = try await preparingDisk.value
        await scan.value
        await start.value
        XCTAssertEqual(model.state, .recording)
        XCTAssertFalse(gate.timedOut)
        XCTAssertFalse(model.recordings.contains { $0.id == model.currentCapture?.id })
        await model.stop()
        XCTAssertEqual(model.recordings.map(\.status), [.completed])
        try await library.finish(id: historical.id, failure: nil)
    }

    func testBlockedDurationReadLeavesMainActorResponsiveAndDoesNotAccumulatePolls() async throws {
        let root = testRecordingRoot()
        defer { try? FileManager.default.removeItem(at: root) }
        let reader = BlockingFilmDurationReader()
        let model = FilmModel(library: RecordingLibrary(rootDirectory: root, importer: FakeImporter()), sourceFactory: { FilmTestSource() },
                              sinkFactory: testArchiveSink, durationReader: { reader.read($0) })
        await model.start()
        reader.arm()
        let polling = Task { await model.pollHealth() }
        await fulfillment(of: [reader.entered], timeout: 3)
        XCTAssertFalse(reader.timedOut, "MainActor must resume while the storage metrics reader is blocked")
        XCTAssertEqual(model.state, .recording)
        await model.pollHealth()
        XCTAssertEqual(reader.readCount, 1, "Only one metrics read may be outstanding")
        reader.release()
        await polling.value
        XCTAssertFalse(reader.readOnMainThread)
        await model.stop()
    }

    func testOldBlockedDurationCannotOverwriteNewRecordingMetrics() async throws {
        let root = testRecordingRoot()
        defer { try? FileManager.default.removeItem(at: root) }
        let reader = BlockingFilmDurationReader()
        let model = FilmModel(library: RecordingLibrary(rootDirectory: root, importer: FakeImporter()), sourceFactory: { FilmTestSource() },
                              sinkFactory: testArchiveSink, durationReader: { reader.read($0) })
        await model.start()
        reader.arm()
        let oldPoll = Task { await model.pollHealth() }
        await fulfillment(of: [reader.entered], timeout: 3)
        await model.stop()
        await model.start()
        XCTAssertEqual(model.state, .recording)
        XCTAssertEqual(model.elapsedSeconds, 0, "The new recording resets duration while an old read is pending")
        reader.release()
        await oldPoll.value
        XCTAssertEqual(model.elapsedSeconds, 0, "An old archive's duration must not replace the new recording's metrics")
        await model.pollHealth()
        XCTAssertEqual(model.elapsedSeconds, 7)
        XCTAssertFalse(reader.timedOut)
        await model.stop()
    }

    func testStopDuringStartupCannotReturnToRecording() async throws {
        let root = testRecordingRoot()
        defer { try? FileManager.default.removeItem(at: root) }
        let gate = FilmTestGate()
        let source = FilmTestSource(gate: gate)
        let model = FilmModel(library: RecordingLibrary(rootDirectory: root, importer: FakeImporter()), sourceFactory: { source }, sinkFactory: testArchiveSink)
        let starting = Task { await model.start() }
        await gate.waitUntilEntered()
        XCTAssertFalse(model.select(uhd), "Quality locks during source preparation")
        let stopping = Task { await model.stop() }
        while model.state != .stopping { await Task.yield() }
        XCTAssertFalse(model.select(uhd), "Quality locks until shutdown joins")
        await gate.release()
        await starting.value
        await stopping.value
        XCTAssertEqual(model.state, .failed)
        XCTAssertEqual(source.stopCount, 1)
        XCTAssertTrue(model.canStart)
    }
}

final class FilmTestSource: CaptureSource, @unchecked Sendable {
    private let lock = NSLock()
    private var callbacks: CaptureSourceCallbacks?
    private var stops = 0
    let gate: FilmTestGate?
    let failOnStart: Bool
    init(gate: FilmTestGate? = nil, failOnStart: Bool = false) { self.gate = gate; self.failOnStart = failOnStart }
    var stopCount: Int { lock.withLock { stops } }
    func prepare(callbacks: CaptureSourceCallbacks) async throws -> CMTime {
        lock.withLock { self.callbacks = callbacks }
        if let gate { await gate.enter() }
        return .zero
    }
    func start() async throws { if failOnStart { throw CocoaError(.fileReadUnknown) } }
    func stop() async { lock.withLock { stops += 1; callbacks = nil } }
    func interrupt() { lock.withLock { callbacks }?.event(.interrupted) }
    func send(_ sample: CapturedMediaSample) { lock.withLock { callbacks }?.sample(sample) }
}

actor FilmTestGate {
    private var entered = false
    private var released = false
    private var continuation: CheckedContinuation<Void, Never>?
    func enter() async {
        entered = true
        guard !released else { return }
        await withCheckedContinuation { continuation = $0 }
    }
    func waitUntilEntered() async { while !entered { await Task.yield() } }
    func waitUntilEntered(timeout: Duration) async -> Bool {
        let deadline = ContinuousClock.now + timeout
        while !entered, ContinuousClock.now < deadline { await Task.yield() }
        return entered
    }
    func release() { released = true; continuation?.resume(); continuation = nil }
}

/// Simulates a storage lock without blocking test cleanup indefinitely on a regression.
final class BlockingFilmDurationReader: @unchecked Sendable {
    let entered = XCTestExpectation(description: "Duration read entered storage wait")
    private let lock = NSLock()
    private let permit = DispatchSemaphore(value: 0)
    private var armed = false
    private var reads = 0
    private var expired = false
    private var onMain = false
    var timedOut: Bool { lock.withLock { expired } }
    var readCount: Int { lock.withLock { reads } }
    var readOnMainThread: Bool { lock.withLock { onMain } }
    func arm() { lock.withLock { armed = true; reads = 0 } }
    func release() { permit.signal() }
    func read(_ sink: any RecordingArchiveSink) -> Double? {
        let shouldBlock = lock.withLock {
            onMain = onMain || Thread.isMainThread
            reads += 1
            if armed { armed = false; return true }
            return false
        }
        guard shouldBlock else { return 7 }
        entered.fulfill()
        let result = permit.wait(timeout: .now() + 2)
        lock.withLock { expired = result == .timedOut }
        return 999
    }
}

final class FilmScanStorageGate: @unchecked Sendable {
    let entered = XCTestExpectation(description: "Storage actor is held before scan")
    private let lock = NSLock()
    private let permit = DispatchSemaphore(value: 0)
    private var waited = false
    private var expired = false
    var timedOut: Bool { lock.withLock { expired } }
    func release() { permit.signal() }
    func waitOnce(_ directory: URL) {
        let shouldWait = lock.withLock {
            if waited { return false }
            waited = true
            return true
        }
        guard shouldWait else { return }
        entered.fulfill()
        let result = permit.wait(timeout: .now() + 3)
        lock.withLock { expired = result == .timedOut }
    }
}

private final class SourceFactoryCancellationCounter: @unchecked Sendable {
    private let lock = NSLock()
    private var value = 0
    var count: Int { lock.withLock { value } }
    func cancelled() { lock.withLock { value += 1 } }
}
private struct SourceFactoryTestSink: RecordingArchiveSink {
    let wrapped: any RecordingArchiveSink
    let cancellations: SourceFactoryCancellationCounter
    func start(at timestamp: CMTime) throws { try wrapped.start(at: timestamp) }
    func append(_ sample: CapturedMediaSample) throws -> Bool { try wrapped.append(sample) }
    func finish() async throws -> RecoveredArchive { try await wrapped.finish() }
    func cancel() { cancellations.cancelled(); wrapped.cancel() }
}
