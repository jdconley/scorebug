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
        do { _ = try await refused.saveToPhotos(id: complete.id, fileName: "x.mp4"); XCTFail("Photos refused") } catch {}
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
        do { _ = try await library.saveToPhotos(id: active.id, fileName: "x.mp4"); XCTFail("Active archive must not save") } catch {}
        do { _ = try await library.saveToPhotos(id: "../outside", fileName: "x.mp4"); XCTFail("Traversal must fail") } catch {}
        let linked = root.appendingPathComponent(UUID().uuidString)
        try FileManager.default.createSymbolicLink(at: linked, withDestinationURL: active.directory)
        let rows = try await library.list()
        XCTAssertEqual(rows.count, 1)
        XCTAssertEqual(rows.first?.status, .unavailable)
        do { _ = try await library.saveToPhotos(id: linked.lastPathComponent, fileName: "x.mp4"); XCTFail("Symlink must fail") } catch {}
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
        let asset = try await library.saveToPhotos(id: draft.id, fileName: "2026-12-06 0855 Eagles vs Hawks.mp4")
        XCTAssertEqual(asset, "asset-1")
        let imports = await importer.imports
        XCTAssertEqual(imports.map(\.bytes), [Data("initonetwo".utf8)])
        XCTAssertEqual(imports.map(\.fileName), ["2026-12-06 0855 Eagles vs Hawks.mp4"])
        let rows = try await library.list()
        let row = try XCTUnwrap(rows.first)
        XCTAssertEqual(row.status, .inPhotos)
        XCTAssertEqual(row.photosAssetID, "asset-1")
        XCTAssertEqual(row.fileName, "2026-12-06 0855 Eagles vs Hawks.mp4")
        XCTAssertEqual(row.duration, 4)
        XCTAssertFalse(FileManager.default.fileExists(atPath: draft.directory.appendingPathComponent("000001.segment").path))
        XCTAssertFalse(FileManager.default.fileExists(atPath: draft.directory.appendingPathComponent("manifest.json").path))
        XCTAssertFalse(FileManager.default.fileExists(atPath: draft.directory.appendingPathComponent("recording.mp4").path))
        // Saving again is a no-op that returns the same asset.
        let again = try await library.saveToPhotos(id: draft.id, fileName: "other.mp4")
        XCTAssertEqual(again, "asset-1")
        let count = await importer.imports.count
        XCTAssertEqual(count, 1)
    }

    func testShortMirrorFallsBackToTheSegments() async throws {
        let (library, importer) = savingLibrary()
        let draft = try await recorded(library)
        try FileHandle(forWritingTo: draft.directory.appendingPathComponent("recording.mp4")).truncate(atOffset: 3)
        _ = try await library.saveToPhotos(id: draft.id, fileName: "x.mp4")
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
        _ = try await library.saveToPhotos(id: draft.id, fileName: "x.mp4")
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
        do { _ = try await library.saveToPhotos(id: draft.id, fileName: "x.mp4"); XCTFail("Photos refused") }
        catch PhotoImportError.accessDenied {}
        let status = try await library.list().first?.status
        XCTAssertEqual(status, .completed)
        XCTAssertNotNil(try ArchiveSegmentStore.index(directory: draft.directory).mirror)
    }

    func testConcurrentSavesOfOneRecordingSaveOnce() async throws {
        let (library, importer) = savingLibrary()
        let draft = try await recorded(library)
        await importer.slow(.milliseconds(100))
        async let a = library.saveToPhotos(id: draft.id, fileName: "x.mp4")
        async let b = library.saveToPhotos(id: draft.id, fileName: "x.mp4")
        let ids = try await [a, b]
        XCTAssertEqual(ids[0], ids[1])
        let count = await importer.imports.count
        XCTAssertEqual(count, 1)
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
    func run(_ directory: URL) throws {
        let call = lock.withLock { calls += 1; return calls }
        if call > 1 { throw CocoaError(.fileWriteUnknown) }
    }
}
