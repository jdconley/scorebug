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

    /// Sends video frames until `done`: a roll switches files at the next frame and closes the old
    /// one a second later (or at the next audio).
    private func film(_ source: FilmTestSource, until done: @escaping () async -> Bool) async throws {
        var frame: Int64 = 1
        let deadline = ContinuousClock.now + .seconds(5)
        while !(await done()), ContinuousClock.now < deadline {
            source.send(try testVideoSample(at: CMTime(value: frame, timescale: 30)))
            frame += 10
            try await Task.sleep(for: .milliseconds(5))
        }
        let finished = await done()
        XCTAssertTrue(finished, "the roll never finished")
    }

    func testRolloverSavesTheFirstFileAndKeepsFilming() async throws {
        let root = testRecordingRoot()
        addTeardownBlock { try? FileManager.default.removeItem(at: root) }
        let importer = FakeImporter()
        let source = FilmTestSource()
        var titled: [String: String] = [:]
        let film = FilmModel(library: RecordingLibrary(rootDirectory: root, importer: importer),
                             sourceFactory: { source }, sinkFactory: testArchiveSink)
        film.onRecordingTitled = { titled[$0] = $1 }
        var captures: [String?] = []
        film.onCaptureChanged = { captures.append($0?.id) }
        await film.start()
        let capture = try XCTUnwrap(film.currentCapture)
        let rolled = TestFlag()
        let rolling = Task { await film.rollover(closing: "Eagles vs Hawks", endedAt: { nil }, tailTitle: "Eagles warmup"); rolled.set() }
        try await self.film(source) { rolled.value }
        await rolling.value
        XCTAssertEqual(film.state, .recording)
        XCTAssertTrue(film.currentCapture?.tap === capture.tap, "the camera and its tap keep running")
        XCTAssertEqual(captures.count, 1, "onCaptureChanged fires only when the camera session starts or stops")
        await eventually { await importer.imports.count == 1 }
        let name = await importer.imports.first?.fileName
        XCTAssertTrue(name?.hasSuffix(" Eagles vs Hawks.mp4") == true, String(describing: name))
        XCTAssertEqual(Array(titled.values), ["Eagles vs Hawks"])
        await eventually { film.savingIDs.isEmpty }
        XCTAssertEqual(film.message, "Saved to Photos: Eagles vs Hawks")

        await film.stop(title: "Eagles warmup")
        await eventually { await importer.imports.count == 2 }
        let names = await importer.imports.map(\.fileName)
        XCTAssertTrue(names[1].hasSuffix(" Eagles warmup.mp4"), names[1])
        await eventually { film.savingIDs.isEmpty }
        XCTAssertEqual(film.recordings.map(\.status), [.inPhotos, .inPhotos])
        XCTAssertEqual(captures.count, 2)
    }

    /// The camera heard about the match's end 24 s late (it ended offline): the match file is cut
    /// where the match ended and the rest is saved as a warmup, named for when the match ended.
    func testALateEndSplitsTheMatchFileAndSavesTheRestAsAWarmup() async throws {
        let root = testRecordingRoot()
        addTeardownBlock { try? FileManager.default.removeItem(at: root) }
        let importer = FakeImporter()
        let source = FilmTestSource()
        var titled: [String: String] = [:]
        // Each file is 60 s of 2 s segments.
        let film = FilmModel(library: RecordingLibrary(rootDirectory: root, importer: importer),
                             sourceFactory: { source }, sinkFactory: segmentedTestSink(count: 30))
        film.onRecordingTitled = { titled[$0] = $1 }
        let switchedAt = Date()
        film.now = { switchedAt }
        await film.start()
        let matchID = try XCTUnwrap(film.currentCapture?.id)
        let endedAt = switchedAt.addingTimeInterval(-24)
        let rolled = TestFlag()
        let rolling = Task {
            await film.rollover(closing: "Eagles vs Hawks", endedAt: { endedAt }, tailTitle: "Eagles warmup")
            rolled.set()
        }
        try await self.film(source) { rolled.value }
        await rolling.value
        XCTAssertEqual(film.state, .recording)
        await eventually { await importer.imports.count == 2 }
        await eventually { film.savingIDs.isEmpty }
        let names = await importer.imports.map(\.fileName)
        XCTAssertEqual(names.first, RecordingName.fileName(startedAt: endedAt, title: "Eagles warmup"))
        XCTAssertTrue(names.last?.hasSuffix(" Eagles vs Hawks.mp4") == true, String(describing: names))
        XCTAssertEqual(film.message, "Saved to Photos: Eagles vs Hawks", "the match is the news")
        XCTAssertEqual(titled[matchID], "Eagles vs Hawks")
        XCTAssertEqual(Set(titled.values), ["Eagles vs Hawks", "Eagles warmup"])

        await film.stop(title: "Eagles warmup")
        await eventually { await importer.imports.count == 3 }
        await eventually { film.recordings.map(\.status) == [.inPhotos, .inPhotos, .inPhotos] }
        // 60 s ended 24 s before its end: cut at 36 s.
        let match = try XCTUnwrap(film.recordings.first { $0.id == matchID })
        XCTAssertEqual(match.duration, 36)
        let tail = try XCTUnwrap(film.recordings.first { $0.createdAt == endedAt })
        XCTAssertEqual(tail.duration, 24)
    }

    /// Finding out when the match ended can take a server read: the switch and a stop don't wait
    /// for it, only the save does.
    func testASlowEndLookupHoldsUpOnlyTheSave() async throws {
        let root = testRecordingRoot()
        addTeardownBlock { try? FileManager.default.removeItem(at: root) }
        let importer = FakeImporter()
        let source = FilmTestSource()
        let film = FilmModel(library: RecordingLibrary(rootDirectory: root, importer: importer),
                             sourceFactory: { source }, sinkFactory: segmentedTestSink(count: 30))
        let switchedAt = Date()
        film.now = { switchedAt }
        await film.start()
        let gate = FilmTestGate()
        let endedAt = switchedAt.addingTimeInterval(-24)
        let rolled = TestFlag()
        let rolling = Task {
            await film.rollover(closing: "Eagles vs Hawks", endedAt: { await gate.enter(); return endedAt },
                                tailTitle: "Eagles warmup")
            rolled.set()
        }
        try await self.film(source) { rolled.value }
        await rolling.value
        await film.stop(title: "Eagles warmup")
        XCTAssertEqual(film.state, .idle)
        await eventually { await importer.imports.count == 1 }
        let early = await importer.imports.map(\.fileName)
        XCTAssertFalse(early.contains { $0.hasSuffix(" Eagles vs Hawks.mp4") }, "the match waits for its end time")
        await gate.release()
        await eventually { await importer.imports.count == 3 }
        await eventually { film.recordings.map(\.status) == [.inPhotos, .inPhotos, .inPhotos] }
        XCTAssertEqual(film.recordings.map(\.duration).sorted(), [24, 36, 60])
    }

    /// An end heard within a few seconds is an ordinary rollover: the heartbeat runs every 2 s.
    func testAnEndHeardPromptlyClosesTheFileWhole() async throws {
        let root = testRecordingRoot()
        addTeardownBlock { try? FileManager.default.removeItem(at: root) }
        let importer = FakeImporter()
        let source = FilmTestSource()
        let film = FilmModel(library: RecordingLibrary(rootDirectory: root, importer: importer),
                             sourceFactory: { source }, sinkFactory: segmentedTestSink(count: 30))
        let switchedAt = Date()
        film.now = { switchedAt }
        await film.start()
        let rolled = TestFlag()
        let rolling = Task {
            let endedAt = switchedAt.addingTimeInterval(-4)
            await film.rollover(closing: "Eagles vs Hawks", endedAt: { endedAt }, tailTitle: "Eagles warmup")
            rolled.set()
        }
        try await self.film(source) { rolled.value }
        await rolling.value
        await eventually { film.savingIDs.isEmpty }
        let names = await importer.imports.map(\.fileName)
        XCTAssertEqual(names.count, 1)
        XCTAssertTrue(names.first?.hasSuffix(" Eagles vs Hawks.mp4") == true, String(describing: names))
        await film.stop()
        await eventually { film.recordings.map(\.status) == [.inPhotos, .inPhotos] }
        XCTAssertEqual(film.recordings.map(\.duration), [60, 60])
    }

    func testStopNamesTheLastFile() async throws {
        let (film, importer) = savingFilm()
        var titled: [String: String] = [:]
        film.onRecordingTitled = { titled[$0] = $1 }
        await film.start()
        let id = try XCTUnwrap(film.currentCapture?.id)
        await film.stop(title: "Eagles warmup")
        await eventually { await importer.imports.count == 1 }
        let name = await importer.imports.first?.fileName
        XCTAssertTrue(name?.hasSuffix(" Eagles warmup.mp4") == true, String(describing: name))
        XCTAssertEqual(titled, [id: "Eagles warmup"])
    }

    func testWarmupNameWhenNothingWasOnAir() {
        XCTAssertEqual(RecordingTitle.closing(lastOnAirTitle: nil, teamName: "Eagles"), "Eagles warmup")
        XCTAssertEqual(RecordingTitle.closing(lastOnAirTitle: "Eagles vs Hawks", teamName: "Eagles"), "Eagles vs Hawks")
        XCTAssertEqual(RecordingTitle.closing(lastOnAirTitle: nil, teamName: " "), "Warmup")
    }

    /// The next file couldn't start: recording carries on in the same file, the next file's folder
    /// is gone, and the file keeps the match's name.
    func testAFailedRolloverKeepsRecordingIntoTheSameFile() async throws {
        let root = testRecordingRoot()
        addTeardownBlock { try? FileManager.default.removeItem(at: root) }
        let importer = FakeImporter()
        let source = FilmTestSource()
        let sinks = TestFlag()
        let film = FilmModel(library: RecordingLibrary(rootDirectory: root, importer: importer), sourceFactory: { source },
                             sinkFactory: { directory, profile in
            let first = sinks.count == 0
            sinks.set()
            let sink = try testArchiveSink(directory, profile)
            return first ? sink : StartFailingSink(wrapped: sink)
        })
        await film.start()
        let rolled = TestFlag()
        let rolling = Task { await film.rollover(closing: "Eagles vs Hawks", endedAt: { nil }, tailTitle: "Eagles warmup"); rolled.set() }
        try await self.film(source) { rolled.value }
        await rolling.value
        XCTAssertEqual(film.state, .recording)
        XCTAssertEqual(sinks.count, 2)
        let folders = try FileManager.default.contentsOfDirectory(atPath: root.path).filter { UUID(uuidString: $0) != nil }
        XCTAssertEqual(folders.count, 1, "the next file's folder is removed")
        let imported = await importer.imports.count
        XCTAssertEqual(imported, 0)

        await film.stop(title: "Eagles warmup")
        await eventually { await importer.imports.count == 1 }
        let name = await importer.imports.first?.fileName
        XCTAssertTrue(name?.hasSuffix(" Eagles vs Hawks.mp4") == true, String(describing: name))
    }

    /// The switch happened, then the old file failed to close: filming goes on into the new file,
    /// and the old one is left in Recordings to recover, under the match's name.
    func testAnOldFileThatFailsToCloseIsLeftToRecoverAndFilmingGoesOn() async throws {
        let root = testRecordingRoot()
        addTeardownBlock { try? FileManager.default.removeItem(at: root) }
        let importer = FakeImporter()
        let source = FilmTestSource()
        let sinks = TestFlag()
        var titled: [String: String] = [:]
        let film = FilmModel(library: RecordingLibrary(rootDirectory: root, importer: importer), sourceFactory: { source },
                             sinkFactory: { directory, profile in
            let first = sinks.count == 0
            sinks.set()
            let sink = try testArchiveSink(directory, profile)
            return first ? FinishFailingSink(wrapped: sink) : sink
        })
        film.onRecordingTitled = { titled[$0] = $1 }
        await film.start()
        let firstID = try XCTUnwrap(film.currentCapture?.id)
        let rolled = TestFlag()
        let rolling = Task { await film.rollover(closing: "Eagles vs Hawks", endedAt: { nil }, tailTitle: "Eagles warmup"); rolled.set() }
        try await self.film(source) { rolled.value }
        await rolling.value
        XCTAssertEqual(film.state, .recording)
        XCTAssertEqual(film.message, "Eagles vs Hawks didn't close properly. Recover it in Recordings.")
        let folders = try FileManager.default.contentsOfDirectory(atPath: root.path).filter { UUID(uuidString: $0) != nil }
        XCTAssertEqual(folders.count, 2, "both files are kept")
        XCTAssertEqual(titled[firstID], "Eagles vs Hawks")

        await film.stop(title: "Eagles warmup")
        await eventually { await importer.imports.count == 1 }
        let name = await importer.imports.first?.fileName
        XCTAssertTrue(name?.hasSuffix(" Eagles warmup.mp4") == true, String(describing: name))
        // Wait on the list itself: `savingIDs` empties before the list is read again.
        await eventually {
            film.recordings.contains { $0.id == firstID && RecordingRowState(entry: $0, saving: false) == .interrupted }
                && film.recordings.filter { $0.status == .inPhotos }.count == 1
        }
        let old = try XCTUnwrap(film.recordings.first { $0.id == firstID })
        XCTAssertEqual(RecordingRowState(entry: old, saving: false), .interrupted)
        XCTAssertEqual(film.recordings.filter { $0.status == .inPhotos }.count, 1)
    }

    func testStopDiscardingPostMatchRolloverKeepsMatchAndDropsShortTail() async throws {
        let root = testRecordingRoot()
        addTeardownBlock { try? FileManager.default.removeItem(at: root) }
        let importer = FakeImporter()
        let source = FilmTestSource()
        let film = FilmModel(library: RecordingLibrary(rootDirectory: root, importer: importer),
                             sourceFactory: { source }, sinkFactory: testArchiveSink)
        await film.start()
        XCTAssertFalse(film.isPostMatchRollover)
        let rolled = TestFlag()
        let rolling = Task {
            await film.rollover(closing: "Eagles vs Hawks", endedAt: { nil }, tailTitle: "Eagles warmup")
            rolled.set()
        }
        try await self.film(source) { rolled.value }
        await rolling.value
        XCTAssertTrue(film.isPostMatchRollover, "rollover with no next match marks the new file as a post-match tail")
        await eventually { film.savingIDs.isEmpty }
        XCTAssertEqual(film.message, "Saved to Photos: Eagles vs Hawks")

        await film.stop(title: "Eagles warmup", discardIfPostMatchRollover: true)
        XCTAssertEqual(film.state, .idle)
        XCTAssertFalse(film.isPostMatchRollover)
        let imports = await importer.imports
        XCTAssertEqual(imports.count, 1, "only the match video goes to Photos; the post-match tail is discarded")
        XCTAssertTrue(imports.first?.fileName.hasSuffix(" Eagles vs Hawks.mp4") == true)
        XCTAssertEqual(film.recordings.count, 1)
        XCTAssertEqual(film.message, "Saved to Photos: Eagles vs Hawks", "discarding the tail preserves the saved match notice")
    }

    func testStopDiscardingPostMatchRolloverNeverDropsMatchBeforeRollover() async throws {
        let (film, importer) = savingFilm()
        await film.start()
        XCTAssertFalse(film.isPostMatchRollover)
        await film.stop(title: "Eagles vs Hawks", discardIfPostMatchRollover: true)
        await eventually { await importer.imports.count == 1 }
        let name = await importer.imports.first?.fileName
        XCTAssertTrue(name?.hasSuffix(" Eagles vs Hawks.mp4") == true, "stopping before rollover still saves the match")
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

    func testRefreshWithPruneMissingPhotosRemovesDeletedVideosAndNotifiesRemovedIDs() async throws {
        let root = testRecordingRoot()
        let importer = FakeImporter()
        let library = RecordingLibrary(rootDirectory: root, importer: importer)
        let kept = try await library.begin(profile: ArchiveProfile(), sinkFactory: testArchiveSink)
        try await library.finish(id: kept.id, failure: nil)
        _ = try await library.saveToPhotos(id: kept.id, title: "Kept")
        let gone = try await library.begin(profile: ArchiveProfile(), sinkFactory: testArchiveSink)
        try await library.finish(id: gone.id, failure: nil)
        let goneAsset = try await library.saveToPhotos(id: gone.id, title: "Gone")
        await importer.removeExternally(goneAsset)

        let model = FilmModel(library: library, sourceFactory: { FixtureCameraSource() })
        var removed: [String] = []
        model.onRecordingsRemoved = { removed.append(contentsOf: $0) }

        await model.refreshRecordings(pruneMissingPhotos: true)

        XCTAssertEqual(model.recordings.map(\.id), [kept.id])
        XCTAssertEqual(removed, [gone.id])
    }

    func testDeleteRemovesRecordingRefreshesListAndNotifiesRemovedID() async throws {
        let root = testRecordingRoot()
        let importer = FakeImporter()
        let library = RecordingLibrary(rootDirectory: root, importer: importer)
        let draft = try await library.begin(profile: ArchiveProfile(), sinkFactory: testArchiveSink)
        try await library.finish(id: draft.id, failure: nil)

        let model = FilmModel(library: library, sourceFactory: { FixtureCameraSource() })
        var removed: [String] = []
        model.onRecordingsRemoved = { removed.append(contentsOf: $0) }
        await model.refreshRecordings()
        XCTAssertEqual(model.recordings.map(\.id), [draft.id])

        await model.delete(id: draft.id)

        XCTAssertTrue(model.recordings.isEmpty)
        XCTAssertEqual(removed, [draft.id])
        XCTAssertNil(model.notice)
    }

    func testDeleteCancelledInPhotosLeavesRecordingWithoutErrorBanner() async throws {
        let root = testRecordingRoot()
        let importer = FakeImporter()
        let library = RecordingLibrary(rootDirectory: root, importer: importer)
        let draft = try await library.begin(profile: ArchiveProfile(), sinkFactory: testArchiveSink)
        try await library.finish(id: draft.id, failure: nil)
        _ = try await library.saveToPhotos(id: draft.id, title: "Eagles vs Hawks")
        await importer.setDeleteError(PhotoDeleteError.cancelled)

        let model = FilmModel(library: library, sourceFactory: { FixtureCameraSource() })
        await model.refreshRecordings()

        await model.delete(id: draft.id)

        XCTAssertEqual(model.recordings.map(\.id), [draft.id])
        XCTAssertNil(model.notice)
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
/// Counts `set()` calls from any thread.
final class TestFlag: @unchecked Sendable {
    private let lock = NSLock()
    private var calls = 0
    var count: Int { lock.withLock { calls } }
    var value: Bool { count > 0 }
    func set() { lock.withLock { calls += 1 } }
}
private struct FinishFailingSink: RecordingArchiveSink {
    let wrapped: any RecordingArchiveSink
    func start(at timestamp: CMTime) throws { try wrapped.start(at: timestamp) }
    func append(_ sample: CapturedMediaSample) throws -> Bool { try wrapped.append(sample) }
    func finish() async throws -> RecoveredArchive { throw ArchiveWriterError.encodingFailed }
    func cancel() { wrapped.cancel() }
}
private struct StartFailingSink: RecordingArchiveSink {
    let wrapped: any RecordingArchiveSink
    func start(at timestamp: CMTime) throws { throw CocoaError(.fileWriteOutOfSpace) }
    func append(_ sample: CapturedMediaSample) throws -> Bool { try wrapped.append(sample) }
    func finish() async throws -> RecoveredArchive { try await wrapped.finish() }
    func cancel() { wrapped.cancel() }
}
private struct SourceFactoryTestSink: RecordingArchiveSink {
    let wrapped: any RecordingArchiveSink
    let cancellations: SourceFactoryCancellationCounter
    func start(at timestamp: CMTime) throws { try wrapped.start(at: timestamp) }
    func append(_ sample: CapturedMediaSample) throws -> Bool { try wrapped.append(sample) }
    func finish() async throws -> RecoveredArchive { try await wrapped.finish() }
    func cancel() { cancellations.cancelled(); wrapped.cancel() }
}
