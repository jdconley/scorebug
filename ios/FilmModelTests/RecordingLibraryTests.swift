import AVFoundation

import Foundation
import ScorebugMedia
import XCTest

final class RecordingLibraryTests: XCTestCase {
    func testRelaunchDistinguishesCompletedFromInterruptedWithoutChangingFragments() async throws {
        let root = testRecordingRoot()
        defer { try? FileManager.default.removeItem(at: root) }
        let library = RecordingLibrary(rootDirectory: root, importer: FakeImporter())
        let complete = try await library.begin(profile: ArchiveProfile(), sinkFactory: testArchiveSink)
        let interrupted = try await library.begin(profile: ArchiveProfile(), sinkFactory: testArchiveSink)
        try await library.finish(id: complete.id, failure: nil)
        let reopened = RecordingLibrary(rootDirectory: root, importer: FakeImporter())
        let rows = try await reopened.list()
        XCTAssertEqual(rows.count, 2)
        XCTAssertEqual(rows.first { $0.id == complete.id }?.status, .completed)
        XCTAssertEqual(rows.first { $0.id == interrupted.id }?.status, .recoverable)
        XCTAssertNotNil(rows.first { $0.id == interrupted.id }?.reason)
        let bytes = try Data(contentsOf: complete.directory.appendingPathComponent("000001.segment/payload.bin"))
        let refusing = FakeImporter()
        await refusing.refuse()
        let refused = RecordingLibrary(rootDirectory: root, importer: refusing)
        do { _ = try await refused.saveToPhotos(id: complete.id, title: nil); XCTFail("Photos refused") } catch {}
        XCTAssertEqual(try Data(contentsOf: complete.directory.appendingPathComponent("000001.segment/payload.bin")), bytes)
        let afterRefusal = try await refused.list()
        XCTAssertEqual(afterRefusal.count, 2)
    }

    func testRecoveredDurationUsesMediaSpanRatherThanAbsoluteSourceClock() async throws {
        let root = testRecordingRoot()
        defer { try? FileManager.default.removeItem(at: root) }
        let library = RecordingLibrary(rootDirectory: root, importer: FakeImporter())
        let draft = try await library.begin(profile: ArchiveProfile(), sinkFactory: { directory, profile in
            let store = try ArchiveSegmentStore(directory: directory, profile: profile)
            try store.append(data: Data("init".utf8), kind: .initialization)
            try store.append(data: Data("media".utf8), kind: .media, startTime: 3600, duration: 2)
            try store.append(data: Data("media2".utf8), kind: .media, startTime: 3602, duration: 1)
            return LibraryTestSink(directory: directory)
        })
        try await library.finish(id: draft.id, failure: nil)
        let rows = try await library.list()
        XCTAssertEqual(rows.first?.duration, 3)
    }

    func testMissingCorruptAndZeroMediaStayVisibleAndCannotClaimComplete() async throws {
        let root = testRecordingRoot()
        defer { try? FileManager.default.removeItem(at: root) }
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
        let missing = root.appendingPathComponent(UUID().uuidString)
        try FileManager.default.createDirectory(at: missing, withIntermediateDirectories: false)
        let corrupt = root.appendingPathComponent(UUID().uuidString)
        try FileManager.default.createDirectory(at: corrupt, withIntermediateDirectories: false)
        try Data("broken".utf8).write(to: corrupt.appendingPathComponent("part.json"))
        let empty = root.appendingPathComponent(UUID().uuidString)
        _ = try ArchiveSegmentStore(directory: empty, profile: ArchiveProfile())
        let rows = try await RecordingLibrary(rootDirectory: root, importer: FakeImporter()).list()
        XCTAssertEqual(rows.count, 3)
        XCTAssertTrue(rows.allSatisfy { $0.status == .unavailable && $0.reason != nil && !$0.canSave })
    }

    func testCompletedRecordingsListFromTheirStatusWithoutReadingMedia() async throws {
        let root = testRecordingRoot()
        defer { try? FileManager.default.removeItem(at: root) }
        let library = RecordingLibrary(rootDirectory: root, importer: FakeImporter())
        let draft = try await library.begin(profile: ArchiveProfile(), sinkFactory: testArchiveSink)
        try await library.finish(id: draft.id, failure: nil)
        let saved = try await library.list()
        // Nothing but the status file may be needed to show the row.
        for name in try FileManager.default.contentsOfDirectory(atPath: draft.directory.path) where name != "recording-status.json" {
            try FileManager.default.removeItem(at: draft.directory.appendingPathComponent(name))
        }
        let listed = try await RecordingLibrary(rootDirectory: root, importer: FakeImporter()).list()
        XCTAssertEqual(listed, saved)
        XCTAssertEqual(listed.first?.status, .completed)
        XCTAssertEqual(listed.first?.duration, 1)
        XCTAssertEqual(listed.first?.height, 1080)
    }

    func testActiveArchiveCannotBeScannedOrSavedAndUnsafePathsAreRejected() async throws {
        let root = testRecordingRoot()
        defer { try? FileManager.default.removeItem(at: root) }
        let library = RecordingLibrary(rootDirectory: root, importer: FakeImporter())
        let active = try await library.begin(profile: ArchiveProfile(), sinkFactory: testArchiveSink)
        let activeRows = try await library.list()
        XCTAssertTrue(activeRows.isEmpty)
        do { _ = try await library.saveToPhotos(id: active.id, title: nil); XCTFail("Active archive must not save") } catch {}
        do { _ = try await library.saveToPhotos(id: "../outside", title: nil); XCTFail("Traversal must fail") } catch {}
        let linked = root.appendingPathComponent(UUID().uuidString)
        try FileManager.default.createSymbolicLink(at: linked, withDestinationURL: active.directory)
        let rows = try await library.list()
        XCTAssertEqual(rows.count, 1)
        XCTAssertEqual(rows.first?.status, .unavailable)
        do { _ = try await library.saveToPhotos(id: linked.lastPathComponent, title: nil); XCTFail("Symlink must fail") } catch {}
    }

    func testStatusSyncFailureAfterRenameCannotAppearCompletedAfterRelaunch() async throws {
        let root = testRecordingRoot()
        defer { try? FileManager.default.removeItem(at: root) }
        let sync = FailingStatusSync()
        let library = RecordingLibrary(rootDirectory: root, statusSync: { try sync.run($0) }, importer: FakeImporter())
        let draft = try await library.begin(profile: ArchiveProfile(), sinkFactory: testArchiveSink)
        do { try await library.finish(id: draft.id, failure: nil); XCTFail("Status durability failure must propagate") } catch {}
        let rows = try await RecordingLibrary(rootDirectory: root, importer: FakeImporter()).list()
        XCTAssertEqual(rows.first?.status, .recoverable)
        XCTAssertTrue(rows.first?.canSave == true)
    }

    func testStatusWriteFailureCannotBecomeCompleted() async throws {
        let root = testRecordingRoot()
        defer { try? FileManager.default.removeItem(at: root) }
        let library = RecordingLibrary(rootDirectory: root, importer: FakeImporter())
        let draft = try await library.begin(profile: ArchiveProfile(), sinkFactory: testArchiveSink)
        let status = draft.directory.appendingPathComponent("recording-status.json")
        try FileManager.default.removeItem(at: status)
        try FileManager.default.createDirectory(at: status, withIntermediateDirectories: false)
        do { try await library.finish(id: draft.id, failure: nil); XCTFail("Marker failure must propagate") } catch {}
        let rows = try await RecordingLibrary(rootDirectory: root, importer: FakeImporter()).list()
        XCTAssertEqual(rows.first?.status, .recoverable)
        XCTAssertNotNil(rows.first?.reason)
    }

    // MARK: Saving to Photos

    /// A finished recording of "init", "one", "two" (4 s), mirrored by a real segment store.
    private func recorded(_ library: RecordingLibrary) async throws -> RecordingDraft {
        let draft = try await library.begin(profile: ArchiveProfile(), sinkFactory: { directory, profile in
            let store = try ArchiveSegmentStore(directory: directory, profile: profile, availableBytes: { Int64.max })
            try store.append(data: Data("init".utf8), kind: .initialization)
            try store.append(data: Data("one".utf8), kind: .media, startTime: 0, duration: 2)
            try store.append(data: Data("two".utf8), kind: .media, startTime: 2, duration: 2)
            return LibraryTestSink(directory: directory)
        })
        try await library.finish(id: draft.id, failure: nil)
        return draft
    }

    private func savingLibrary() -> (RecordingLibrary, FakeImporter) {
        let root = testRecordingRoot()
        addTeardownBlock { try? FileManager.default.removeItem(at: root) }
        let importer = FakeImporter()
        return (RecordingLibrary(rootDirectory: root, importer: importer), importer)
    }

    func testSaveMovesTheMirrorAndKeepsOnlyTheRow() async throws {
        let (library, importer) = savingLibrary()
        let draft = try await recorded(library)
        let start = ISO8601DateFormatter().date(from: "2026-12-06T16:55:02Z")!
        try backdate(draft.directory, to: start)
        let asset = try await library.saveToPhotos(id: draft.id, title: "Eagles vs Hawks")
        XCTAssertEqual(asset, "asset-1")
        let imports = await importer.imports
        XCTAssertEqual(imports.map(\.bytes), [Data("initonetwo".utf8)])
        // Named for when it started, not when it was saved.
        XCTAssertEqual(imports.map(\.fileName), [RecordingName.fileName(startedAt: start, title: "Eagles vs Hawks")])
        let rows = try await library.list()
        let row = try XCTUnwrap(rows.first)
        XCTAssertEqual(row.status, .inPhotos)
        XCTAssertEqual(row.photosAssetID, "asset-1")
        XCTAssertEqual(row.fileName, RecordingName.fileName(startedAt: start, title: "Eagles vs Hawks"))
        XCTAssertEqual(row.duration, 4)
        XCTAssertFalse(FileManager.default.fileExists(atPath: draft.directory.appendingPathComponent("000001.segment").path))
        XCTAssertFalse(FileManager.default.fileExists(atPath: draft.directory.appendingPathComponent("manifest.json").path))
        XCTAssertFalse(FileManager.default.fileExists(atPath: draft.directory.appendingPathComponent("recording.mp4").path))
        // Saving again is a no-op that returns the same asset.
        let again = try await library.saveToPhotos(id: draft.id, title: "Other")
        XCTAssertEqual(again, "asset-1")
        let count = await importer.imports.count
        XCTAssertEqual(count, 1)
    }

    func testShortMirrorFallsBackToTheSegments() async throws {
        let (library, importer) = savingLibrary()
        let draft = try await recorded(library)
        try FileHandle(forWritingTo: draft.directory.appendingPathComponent("recording.mp4")).truncate(atOffset: 3)
        _ = try await library.saveToPhotos(id: draft.id, title: nil)
        let bytes = await importer.imports.map(\.bytes)
        XCTAssertEqual(bytes, [Data("initonetwo".utf8)])
        let saving = draft.directory.deletingLastPathComponent().appendingPathComponent(".saving")
        XCTAssertEqual((try? FileManager.default.contentsOfDirectory(atPath: saving.path)) ?? [], [])
    }

    func testInterruptedRecordingSavesAndBecomesInPhotos() async throws {
        let (library, importer) = savingLibrary()
        let draft = try await library.begin(profile: ArchiveProfile(), sinkFactory: { directory, profile in
            let store = try ArchiveSegmentStore(directory: directory, profile: profile, availableBytes: { Int64.max })
            try store.append(data: Data("init".utf8), kind: .initialization)
            try store.append(data: Data("one".utf8), kind: .media, startTime: 0, duration: 2)
            return LibraryTestSink(directory: directory)
        })
        try await library.finish(id: draft.id, failure: "The app was closed.")
        let before = try await library.list().first?.status
        XCTAssertEqual(before, .recoverable)
        _ = try await library.saveToPhotos(id: draft.id, title: nil)
        let bytes = await importer.imports.map(\.bytes)
        XCTAssertEqual(bytes, [Data("initone".utf8)])
        let row = try await library.list().first
        XCTAssertEqual(row?.status, .inPhotos)
        XCTAssertNil(row?.reason)
    }

    func testRefusedPhotosAccessKeepsTheRecording() async throws {
        let (library, importer) = savingLibrary()
        let draft = try await recorded(library)
        await importer.refuse()
        do { _ = try await library.saveToPhotos(id: draft.id, title: nil); XCTFail("Photos refused") }
        catch PhotoImportError.accessDenied {}
        let status = try await library.list().first?.status
        XCTAssertEqual(status, .completed)
        XCTAssertNotNil(try ArchiveSegmentStore.index(directory: draft.directory).mirror)
    }

    func testConcurrentSavesOfOneRecordingSaveOnce() async throws {
        let (library, importer) = savingLibrary()
        let draft = try await recorded(library)
        await importer.slow(.milliseconds(100))
        async let a = library.saveToPhotos(id: draft.id, title: nil)
        async let b = library.saveToPhotos(id: draft.id, title: nil)
        let ids = try await [a, b]
        XCTAssertEqual(ids[0], ids[1])
        let count = await importer.imports.count
        XCTAssertEqual(count, 1)
    }

    func testStatusWriteFailureAfterImportNeverSavesTwice() async throws {
        let root = testRecordingRoot()
        addTeardownBlock { try? FileManager.default.removeItem(at: root) }
        let importer = FakeImporter()
        let sync = FailingStatusSync(failingCall: 3)  // begin, finish, then the save's status write
        let library = RecordingLibrary(rootDirectory: root, statusSync: { try sync.run($0) }, importer: importer)
        let draft = try await recorded(library)
        do { _ = try await library.saveToPhotos(id: draft.id, title: nil); XCTFail("status write failed") } catch {}
        // The status file is never removed by a failed save: the recording never reads as interrupted.
        let rows = try await library.list()
        XCTAssertNotEqual(rows.first?.status, .recoverable)
        let asset = try await library.saveToPhotos(id: draft.id, title: nil)
        XCTAssertEqual(asset, "asset-1")
        let count = await importer.imports.count
        XCTAssertEqual(count, 1, "the second try only records the asset it already made")
        let after = try await library.list()
        XCTAssertEqual(after.first?.status, .inPhotos)
        XCTAssertFalse(FileManager.default.fileExists(atPath: draft.directory.appendingPathComponent("000001.segment").path))
    }

    func testFallbackClearsLeftoversAndAsksForAccessBeforeCopying() async throws {
        let (library, importer) = savingLibrary()
        let draft = try await recorded(library)
        try FileHandle(forWritingTo: draft.directory.appendingPathComponent("recording.mp4")).truncate(atOffset: 3)
        let saving = draft.directory.deletingLastPathComponent().appendingPathComponent(".saving")
        await importer.refuse()
        do { _ = try await library.saveToPhotos(id: draft.id, title: nil); XCTFail("Photos refused") } catch {}
        XCTAssertFalse(FileManager.default.fileExists(atPath: saving.path), "nothing is copied without access")
        // A copy left by a save the app was killed during.
        try FileManager.default.createDirectory(at: saving, withIntermediateDirectories: true)
        try Data("stale".utf8).write(to: saving.appendingPathComponent("\(UUID().uuidString).mp4"))
        try Data("stale".utf8).write(to: saving.appendingPathComponent(".assembly-\(UUID().uuidString)"))
        await importer.allow()
        _ = try await library.saveToPhotos(id: draft.id, title: nil)
        XCTAssertEqual(try FileManager.default.contentsOfDirectory(atPath: saving.path), [])
        XCTAssertFalse(FileManager.default.fileExists(atPath: draft.directory.appendingPathComponent("recording.mp4").path))
    }

    func testFallbackNeedsRoomForTheCopy() async throws {
        let root = testRecordingRoot()
        addTeardownBlock { try? FileManager.default.removeItem(at: root) }
        let importer = FakeImporter()
        let library = RecordingLibrary(rootDirectory: root, importer: importer, freeSpace: { 1024 })
        let draft = try await recorded(library)
        try FileManager.default.removeItem(at: draft.directory.appendingPathComponent("recording.mp4"))
        do { _ = try await library.saveToPhotos(id: draft.id, title: nil); XCTFail("no room") }
        catch let error as RecordingLibraryError { XCTAssertEqual(error, .insufficientSpace) }
        let count = await importer.imports.count
        XCTAssertEqual(count, 0)
    }

    /// A match that ended offline: the camera heard late, so the end of its file is cut off into a
    /// finished recording of its own, named for when the match ended.
    func testSplittingTheEndOffAFinishedRecording() async throws {
        let (library, importer) = savingLibrary()
        let draft = try await library.begin(profile: ArchiveProfile(), sinkFactory: segmentedTestSink(count: 10))
        try await library.finish(id: draft.id, failure: nil)
        let endedAt = ISO8601DateFormatter().date(from: "2026-12-06T17:40:00Z")!
        // 20 s of 2 s segments; ended 6 s before the end, at 14 s.
        let split = try await library.splitTail(id: draft.id, endedSecondsBeforeEnd: 6, startedAt: endedAt)
        let tailID = try XCTUnwrap(split)
        let rows = try await library.list()
        XCTAssertEqual(rows.count, 2)
        let match = try XCTUnwrap(rows.first { $0.id == draft.id })
        let tail = try XCTUnwrap(rows.first { $0.id == tailID })
        XCTAssertEqual(match.status, .completed)
        XCTAssertEqual(match.duration, 14)
        XCTAssertEqual(tail.status, .completed)
        XCTAssertEqual(tail.duration, 6)
        XCTAssertEqual(tail.createdAt, endedAt)
        let root = draft.directory.deletingLastPathComponent()
        XCTAssertEqual(try FileManager.default.contentsOfDirectory(atPath: root.path).filter { $0.hasPrefix(".") }, [],
                       "no staging left behind")

        // Both go to Photos from their mirrors: every byte once, nothing dropped.
        _ = try await library.saveToPhotos(id: tailID, title: "Eagles warmup")
        _ = try await library.saveToPhotos(id: draft.id, title: "Eagles vs Hawks")
        let imports = await importer.imports
        XCTAssertEqual(imports.map(\.fileName), [RecordingName.fileName(startedAt: endedAt, title: "Eagles warmup"),
                                                 RecordingName.fileName(startedAt: match.createdAt, title: "Eagles vs Hawks")])
        let media = (0..<10).map { "media \($0)" }
        XCTAssertEqual(imports.map { String(decoding: $0.bytes, as: UTF8.self) },
                       ["init" + media[7...].joined(), "init" + media[..<7].joined()])
    }

    /// Once the tail is in place it is a recording: a failure syncing the folder after the move
    /// mustn't undo the split and leave the tail behind as a duplicate.
    func testTheTailIsCommittedByItsMove() async throws {
        let root = testRecordingRoot()
        addTeardownBlock { try? FileManager.default.removeItem(at: root) }
        // Status writes: begin, finish, the tail's status, then the library folder's sync.
        let sync = FailingStatusSync(failingCall: 4)
        let library = RecordingLibrary(rootDirectory: root, statusSync: { try sync.run($0) }, importer: FakeImporter())
        let draft = try await library.begin(profile: ArchiveProfile(), sinkFactory: segmentedTestSink(count: 10))
        try await library.finish(id: draft.id, failure: nil)
        let split = try await library.splitTail(id: draft.id, endedSecondsBeforeEnd: 6, startedAt: Date())
        let tailID = try XCTUnwrap(split)
        let rows = try await library.list()
        XCTAssertEqual(Set(rows.map(\.id)), [draft.id, tailID])
        XCTAssertEqual(rows.first { $0.id == draft.id }?.duration, 14, "the match file was trimmed")
        XCTAssertEqual(rows.first { $0.id == tailID }?.duration, 6)
    }

    /// Saving clears bundles a trim dropped but didn't delete, so they don't keep disk.
    func testSavingClearsDroppedBundles() async throws {
        let (library, _) = savingLibrary()
        let draft = try await library.begin(profile: ArchiveProfile(), sinkFactory: segmentedTestSink(count: 10))
        try await library.finish(id: draft.id, failure: nil)
        let dropped = draft.directory.appendingPathComponent(".drop-000011")
        try FileManager.default.createDirectory(at: dropped, withIntermediateDirectories: false)
        _ = try await library.saveToPhotos(id: draft.id, title: "Eagles vs Hawks")
        XCTAssertFalse(FileManager.default.fileExists(atPath: dropped.path))
    }

    /// A split cut short leaves a staging tail (its media still whole in the match) or dropped
    /// bundles; the first listing clears both.
    func testListingClearsWhatACutShortSplitLeft() async throws {
        let (library, _) = savingLibrary()
        let draft = try await library.begin(profile: ArchiveProfile(), sinkFactory: segmentedTestSink(count: 10))
        try await library.finish(id: draft.id, failure: nil)
        let root = draft.directory.deletingLastPathComponent()
        let staging = root.appendingPathComponent(".split-\(UUID().uuidString)")
        let dropped = draft.directory.appendingPathComponent(".drop-000011")
        try FileManager.default.createDirectory(at: staging, withIntermediateDirectories: false)
        try FileManager.default.createDirectory(at: dropped, withIntermediateDirectories: false)
        let rows = try await library.list()
        XCTAssertEqual(rows.map(\.duration), [20])
        XCTAssertFalse(FileManager.default.fileExists(atPath: staging.path))
        XCTAssertFalse(FileManager.default.fileExists(atPath: dropped.path))
    }

    func testNoSplitForAnEndHeardWithinASegment() async throws {
        let (library, _) = savingLibrary()
        let draft = try await library.begin(profile: ArchiveProfile(), sinkFactory: segmentedTestSink(count: 10))
        try await library.finish(id: draft.id, failure: nil)
        let none = try await library.splitTail(id: draft.id, endedSecondsBeforeEnd: 1.5, startedAt: Date())
        XCTAssertNil(none)
        let rows = try await library.list()
        XCTAssertEqual(rows.map(\.duration), [20])
    }

    func testOnlyAFinishedRecordingSplits() async throws {
        let (library, _) = savingLibrary()
        let draft = try await library.begin(profile: ArchiveProfile(), sinkFactory: segmentedTestSink(count: 10))
        do {
            _ = try await library.splitTail(id: draft.id, endedSecondsBeforeEnd: 6, startedAt: Date())
            XCTFail("a recording still under way can't be cut")
        } catch { XCTAssertEqual(error as? RecordingLibraryError, .activeRecording) }
        try await library.finish(id: draft.id, failure: "Interrupted")
        let interrupted = try await library.splitTail(id: draft.id, endedSecondsBeforeEnd: 6, startedAt: Date())
        XCTAssertNil(interrupted, "an interrupted recording is recovered whole")
    }

    func testRowStates() {
        XCTAssertEqual(RecordingRowState(entry: .fixture(status: .inPhotos), saving: false), .inPhotos)
        XCTAssertEqual(RecordingRowState(entry: .fixture(status: .inPhotos), saving: true), .inPhotos)
        XCTAssertEqual(RecordingRowState(entry: .fixture(status: .completed), saving: true), .saving)
        XCTAssertEqual(RecordingRowState(entry: .fixture(status: .recoverable), saving: true), .saving)
        XCTAssertEqual(RecordingRowState(entry: .fixture(status: .completed), saving: false), .notSaved)
        XCTAssertEqual(RecordingRowState(entry: .fixture(status: .recoverable), saving: false), .interrupted)
        XCTAssertEqual(RecordingRowState(entry: .fixture(status: .unavailable), saving: false), .unavailable)
        XCTAssertEqual(RecordingRowState(entry: .fixture(status: .unavailable), saving: true), .unavailable)
    }

    func testDeleteRemovesUnsavedRecordingAndThumbnail() async throws {
        let root = testRecordingRoot()
        let importer = FakeImporter()
        let library = RecordingLibrary(rootDirectory: root, importer: importer)
        let draft = try await library.begin(profile: ArchiveProfile(), sinkFactory: testArchiveSink)
        try await library.finish(id: draft.id, failure: nil)
        let thumbs = root.appendingPathComponent("Thumbnails", isDirectory: true)
        try FileManager.default.createDirectory(at: thumbs, withIntermediateDirectories: true)
        let thumb = thumbs.appendingPathComponent("\(draft.id).jpg")
        try Data("jpg".utf8).write(to: thumb)

        try await library.delete(id: draft.id)

        let rows = try await library.list()
        XCTAssertTrue(rows.isEmpty)
        XCTAssertFalse(FileManager.default.fileExists(atPath: draft.directory.path))
        XCTAssertFalse(FileManager.default.fileExists(atPath: thumb.path))
        let deleted = await importer.deletedAssets
        XCTAssertTrue(deleted.isEmpty)
    }

    func testDeleteRemovesUnavailableRecording() async throws {
        let root = testRecordingRoot()
        let library = RecordingLibrary(rootDirectory: root, importer: FakeImporter())
        let id = UUID().uuidString
        let broken = root.appendingPathComponent(id, isDirectory: true)
        try FileManager.default.createDirectory(at: broken, withIntermediateDirectories: true)
        try Data("not-json".utf8).write(to: broken.appendingPathComponent("recording-status.json"))

        let before = try await library.list()
        XCTAssertEqual(before.map(\.status), [.unavailable])

        try await library.delete(id: id)

        let after = try await library.list()
        XCTAssertTrue(after.isEmpty)
        XCTAssertFalse(FileManager.default.fileExists(atPath: broken.path))
    }

    func testDeleteRemovesInPhotosRecordingFromPhotosAndDisk() async throws {
        let root = testRecordingRoot()
        let importer = FakeImporter()
        let library = RecordingLibrary(rootDirectory: root, importer: importer)
        let draft = try await library.begin(profile: ArchiveProfile(), sinkFactory: testArchiveSink)
        try await library.finish(id: draft.id, failure: nil)
        let assetID = try await library.saveToPhotos(id: draft.id, title: "Eagles vs Hawks")

        try await library.delete(id: draft.id)

        let deleted = await importer.deletedAssets
        XCTAssertEqual(deleted, [assetID])
        let after = try await library.list()
        XCTAssertTrue(after.isEmpty)
        XCTAssertFalse(FileManager.default.fileExists(atPath: draft.directory.path))
    }

    func testDeleteKeepsStubWhenPhotosDeleteIsCancelled() async throws {
        let root = testRecordingRoot()
        let importer = FakeImporter()
        let library = RecordingLibrary(rootDirectory: root, importer: importer)
        let draft = try await library.begin(profile: ArchiveProfile(), sinkFactory: testArchiveSink)
        try await library.finish(id: draft.id, failure: nil)
        _ = try await library.saveToPhotos(id: draft.id, title: "Eagles vs Hawks")
        await importer.setDeleteError(PhotoDeleteError.cancelled)

        do {
            try await library.delete(id: draft.id)
            XCTFail("Expected PhotoDeleteError.cancelled")
        } catch PhotoDeleteError.cancelled {
        }

        let rows = try await library.list()
        XCTAssertEqual(rows.map(\.id), [draft.id])
        XCTAssertTrue(FileManager.default.fileExists(atPath: draft.directory.path))
    }

    func testDeleteRefusesActiveRecording() async throws {
        let root = testRecordingRoot()
        let library = RecordingLibrary(rootDirectory: root, importer: FakeImporter())
        let draft = try await library.begin(profile: ArchiveProfile(), sinkFactory: testArchiveSink)

        do {
            try await library.delete(id: draft.id)
            XCTFail("Expected activeRecording error")
        } catch RecordingLibraryError.activeRecording {
        }
        XCTAssertTrue(FileManager.default.fileExists(atPath: draft.directory.path))
    }

    func testPruneMissingPhotosRemovesDeletedAssetsAndKeepsRemainingAndUnsaved() async throws {
        let root = testRecordingRoot()
        let importer = FakeImporter()
        let library = RecordingLibrary(rootDirectory: root, importer: importer)

        let kept = try await library.begin(profile: ArchiveProfile(), sinkFactory: testArchiveSink)
        try await library.finish(id: kept.id, failure: nil)
        _ = try await library.saveToPhotos(id: kept.id, title: "Kept")

        let gone = try await library.begin(profile: ArchiveProfile(), sinkFactory: testArchiveSink)
        try await library.finish(id: gone.id, failure: nil)
        let goneAsset = try await library.saveToPhotos(id: gone.id, title: "Gone")

        let unsaved = try await library.begin(profile: ArchiveProfile(), sinkFactory: testArchiveSink)
        try await library.finish(id: unsaved.id, failure: nil)

        await importer.removeExternally(goneAsset)

        let pruned = await library.pruneMissingPhotos()
        XCTAssertEqual(pruned, [gone.id])

        let remaining = Set(try await library.list().map(\.id))
        XCTAssertEqual(remaining, [kept.id, unsaved.id])
        XCTAssertFalse(FileManager.default.fileExists(atPath: gone.directory.path))
    }

    func testPruneMissingPhotosDoesNothingWithoutReadPermission() async throws {
        let root = testRecordingRoot()
        let importer = FakeImporter()
        let library = RecordingLibrary(rootDirectory: root, importer: importer)

        let saved = try await library.begin(profile: ArchiveProfile(), sinkFactory: testArchiveSink)
        try await library.finish(id: saved.id, failure: nil)
        let asset = try await library.saveToPhotos(id: saved.id, title: "Saved")
        await importer.removeExternally(asset)
        await importer.setReadAllowed(false)

        let pruned = await library.pruneMissingPhotos()
        XCTAssertTrue(pruned.isEmpty)
        let after = try await library.list()
        XCTAssertEqual(after.map(\.id), [saved.id])
    }
}

extension RecordingEntry {
    static func fixture(status: Status) -> RecordingEntry {
        RecordingEntry(id: UUID().uuidString, createdAt: Date(), status: status, reason: nil, duration: 60, byteCount: 1)
    }
}

func testRecordingRoot() -> URL { FileManager.default.temporaryDirectory.appendingPathComponent("film-tests-\(UUID().uuidString)") }

let testArchiveSink: RecordingLibrary.SinkFactory = { directory, profile in
    let store = try ArchiveSegmentStore(directory: directory, profile: profile)
    try store.append(data: Data("initialization fixture".utf8), kind: .initialization)
    try store.append(data: Data("media fixture".utf8), kind: .media, startTime: 0, duration: 1)
    return LibraryTestSink(directory: directory)
}

/// `count` media segments of 2 s from 0 s ("media 0", "media 1", …) after "init", without a camera.
func segmentedTestSink(count: Int) -> RecordingLibrary.SinkFactory {
    { directory, profile in
        let store = try ArchiveSegmentStore(directory: directory, profile: profile)
        try store.append(data: Data("init".utf8), kind: .initialization)
        for index in 0..<count {
            try store.append(data: Data("media \(index)".utf8), kind: .media, startTime: Double(index) * 2, duration: 2)
        }
        return LibraryTestSink(directory: directory)
    }
}

struct LibraryTestSink: RecordingArchiveSink {
    let directory: URL
    func start(at timestamp: CMTime) throws {}
    func append(_ sample: CapturedMediaSample) throws -> Bool { true }
    func finish() async throws -> RecoveredArchive { try ArchiveSegmentStore.recover(directory: directory) }
    func cancel() {}
}

final class FailingStatusSync: @unchecked Sendable {
    private let lock = NSLock()
    private var calls = 0
    private let failingCall: Int?
    /// Fails every call after the first, or only call number `failingCall`.
    init(failingCall: Int? = nil) { self.failingCall = failingCall }
    func run(_ directory: URL) throws {
        let call = lock.withLock { calls += 1; return calls }
        if let failingCall { if call == failingCall { throw CocoaError(.fileWriteUnknown) } }
        else if call > 1 { throw CocoaError(.fileWriteUnknown) }
    }
}

/// Moves a recording's start time, as if it began at `date`.
func backdate(_ directory: URL, to date: Date) throws {
    let url = directory.appendingPathComponent("recording-status.json")
    var object = try XCTUnwrap(JSONSerialization.jsonObject(with: Data(contentsOf: url)) as? [String: Any])
    object["createdAt"] = date.timeIntervalSinceReferenceDate
    try JSONSerialization.data(withJSONObject: object).write(to: url)
}
