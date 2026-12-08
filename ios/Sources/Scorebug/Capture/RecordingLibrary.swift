import AVFoundation
import Darwin
import Foundation
import ImageIO
import os
import ScorebugMedia
import UniformTypeIdentifiers

struct RecordingEntry: Identifiable, Equatable, Sendable {
    enum Status: String, Sendable { case completed, recoverable, unavailable, inPhotos }
    let id: String
    let createdAt: Date
    let status: Status
    let reason: String?
    let duration: Double
    let byteCount: Int64
    /// Recorded picture height (1080 or 2160); nil when the archive is unreadable.
    var height: Int? = nil
    /// The video's local identifier in Photos, once it's saved there.
    var photosAssetID: String? = nil
    /// The name it was saved to Photos under.
    var fileName: String? = nil
    /// Not yet in Photos, but there's video to save.
    var canSave: Bool { status == .completed || status == .recoverable }
    var resolutionLabel: String? { height.map { $0 >= 2160 ? "4K" : "\($0)p" } }
}

/// The one thing a Recordings row says about its video.
enum RecordingRowState: Equatable {
    /// In Photos: tap plays it from there.
    case inPhotos
    /// Being moved into Photos.
    case saving
    /// Finished, but not in Photos yet (access refused, or the save failed): Save.
    case notSaved
    /// Cut short (the app closed, a failure): Recover saves what was recorded.
    case interrupted
    /// Can't be read.
    case unavailable

    init(entry: RecordingEntry, saving: Bool) {
        switch entry.status {
        case .inPhotos: self = .inPhotos
        case .unavailable: self = .unavailable
        case .completed: self = saving ? .saving : .notSaved
        case .recoverable: self = saving ? .saving : .interrupted
        }
    }
}

/// One recording file in the making. A camera session's files share one `RollingArchiveSink`;
/// each draft's `sink` is the file's own.
struct RecordingDraft: Sendable {
    let id: String
    let directory: URL
    let sink: any RecordingArchiveSink
}

enum RecordingLibraryError: Error, LocalizedError, Equatable {
    case unsafePath, activeRecording, noMedia, insufficientSpace, metadata(String)
    var errorDescription: String? {
        switch self {
        case .unsafePath: return "The recording path is not a safe local directory."
        case .activeRecording: return "Stop this recording before saving it."
        case .noMedia: return "No recoverable video is available. The original files were kept."
        case .insufficientSpace: return "There isn't room on this iPhone to put the video together. Free some space, then tap Save."
        case .metadata(let reason): return "Recording status could not be saved: \(reason). The original files were kept."
        }
    }
}

/// Filesystem work and saving run on this actor, never MainActor. Listing, playing and finishing a
/// recording never read its media.
/// Capture directories are immutable after finish until the video is in Photos; then only the
/// small status and header files stay.
actor RecordingLibrary {
    typealias SinkFactory = @Sendable (URL, ArchiveProfile) throws -> any RecordingArchiveSink
    static let defaultSinkFactory: SinkFactory = { directory, profile in
        SegmentedArchiveSink(writer: try SegmentedArchiveWriter(directory: directory, profile: profile))
    }
    private struct StatusRecord: Codable {
        let version: Int
        let id: String
        let createdAt: Date
        var completedAt: Date?
        var failure: String?
        /// Written when the recording finishes, so a list row is one small file. A recording that
        /// was interrupted has none; its row comes from the archive's index.
        var summary: Summary?
        /// Set once the video is in Photos; the recording's media files are then removed.
        var photosAssetID: String?
        var fileName: String?
    }
    struct Summary: Codable, Equatable {
        let duration: Double
        let byteCount: Int64
        let height: Int
        init(_ archive: RecoveredArchive) {
            duration = archive.duration; byteCount = archive.byteCount; height = archive.profile.height
        }
    }
    private static let log = Logger(subsystem: "live.scorebug", category: "recordings")
    private static let splitPrefix = ".split-"
    private var sweptSplitLeftovers = false
    private let statusSync: @Sendable (URL) throws -> Void
    private let rootDirectory: URL
    private var active: [String: StatusRecord] = [:]
    private var saving: [String: Task<String, Error>] = [:]
    /// Videos already in Photos whose status didn't get written: the next try only records them.
    private var imported: [String: (assetID: String, fileName: String)] = [:]
    /// Copies being put together in `.saving`; anything else there is left from a killed save.
    private var assembling: Set<String> = []
    private let importer: any PhotoLibraryImporting
    private let freeSpace: (@Sendable () -> Int64?)?

    init(rootDirectory: URL = FileManager.default.urls(for: .applicationSupportDirectory, in: .userDomainMask)[0]
        .appendingPathComponent("Scorebug/Recordings", isDirectory: true),
         statusSync: @escaping @Sendable (URL) throws -> Void = { try RecordingLibrary.syncStatusDirectory($0) },
         importer: any PhotoLibraryImporting = PhotoLibraryImporter(),
         freeSpace: (@Sendable () -> Int64?)? = nil) {
        self.statusSync = statusSync
        self.rootDirectory = rootDirectory.standardizedFileURL
        self.importer = importer
        self.freeSpace = freeSpace
    }

    func begin(profile: ArchiveProfile, sinkFactory: SinkFactory = defaultSinkFactory) throws -> RecordingDraft {
        try prepareRoot()
        let id = UUID().uuidString
        let directory = try recordingURL(id)
        let sink = try sinkFactory(directory, profile)
        let status = StatusRecord(version: 1, id: id, createdAt: Date())
        do { try writeStatus(status, directory: directory) }
        catch { sink.cancel(); throw error }
        active[id] = status
        return RecordingDraft(id: id, directory: directory, sink: sink)
    }

    /// Removes a draft that never recorded (a rollover that didn't switch to it) and its folder.
    /// Cancel its sink first.
    func discard(id: String) {
        guard active.removeValue(forKey: id) != nil, let directory = try? recordingURL(id) else { return }
        try? FileManager.default.removeItem(at: directory)
    }

    func finish(id: String, failure: String?) throws {
        guard var status = active.removeValue(forKey: id) else { throw RecordingLibraryError.activeRecording }
        let directory = try recordingURL(id)
        if let failure {
            status.failure = failure
        } else {
            let archive = try ArchiveSegmentStore.index(directory: directory)
            guard archive.hasMedia else { throw RecordingLibraryError.noMedia }
            status.completedAt = Date()
            status.summary = Summary(archive)
        }
        try writeStatus(status, directory: directory)
    }

    /// Cuts the end off a finished recording whose match ended `seconds` before the recording did
    /// (an offline end the camera heard about late): the end becomes a finished recording of its
    /// own that started at `startedAt`, and this one keeps what came before. Returns the new id, or
    /// nil when there's nothing to cut (see `ArchiveSplitter.splitSequence`), or the recording isn't
    /// a finished one still waiting for Photos. The new recording is in place, with its status,
    /// before this one loses anything; if trimming then fails, both hold the end.
    func splitTail(id: String, endedSecondsBeforeEnd seconds: Double, startedAt: Date) throws -> String? {
        guard active[id] == nil else { throw RecordingLibraryError.activeRecording }
        let directory = try recordingURL(id)
        try requireDirectory(directory)
        var status = try readStatus(directory)
        guard status.id == id, status.completedAt != nil, status.failure == nil, status.photosAssetID == nil else { return nil }
        let archive = try ArchiveSegmentStore.index(directory: directory)
        guard let sequence = ArchiveSplitter.splitSequence(archive, endedSecondsBeforeEnd: seconds) else { return nil }
        try prepareRoot()
        let tailID = UUID().uuidString
        // Not a recording's name until it's whole, so a list never shows it half made.
        let staging = rootDirectory.appendingPathComponent("\(Self.splitPrefix)\(tailID)", isDirectory: true)
        do {
            let tail = try ArchiveSplitter.writeTail(of: directory, from: sequence, to: staging, availableBytes: freeSpace)
            try writeStatus(StatusRecord(version: 1, id: tailID, createdAt: startedAt, completedAt: Date(),
                                         summary: Summary(tail)), directory: staging)
            // The commit point: from here the tail is a recording, so nothing below throws and the
            // caller saves it.
            try FileManager.default.moveItem(at: staging, to: try recordingURL(tailID))
        } catch {
            try? FileManager.default.removeItem(at: staging)
            throw error
        }
        do { try statusSync(rootDirectory) }
        catch { Self.log.error("Split tail not synced: \(String(describing: error), privacy: .public)") }
        let head: RecoveredArchive?
        do { head = try ArchiveSplitter.trim(directory, before: sequence) }
        catch {
            // Never a loss: the tail is whole. The match file holds the end too, or (stopped after
            // dropping it) exactly its own segments with a mirror too long to offer, so its save
            // assembles from the pieces.
            Self.log.error("Match file not trimmed after its split: \(String(describing: error), privacy: .public)")
            head = try? ArchiveSegmentStore.index(directory: directory)
        }
        if let head {
            status.summary = Summary(head)
            do { try writeStatus(status, directory: directory) }
            catch { Self.log.error("Trimmed match's summary not saved: \(String(describing: error), privacy: .public)") }
        }
        return tailID
    }

    func list(excludingID: String? = nil) throws -> [RecordingEntry] {
        try prepareRoot()
        sweepSplitLeftovers()
        return try FileManager.default.contentsOfDirectory(at: rootDirectory, includingPropertiesForKeys: nil)
            .filter { UUID(uuidString: $0.lastPathComponent) != nil && active[$0.lastPathComponent] == nil && $0.lastPathComponent != excludingID }
            .map { inspect($0) }.sorted { $0.createdAt > $1.createdAt }
    }

    /// Deletes a finished, interrupted, or saved recording. For one already in Photos, deletes the
    /// Photos asset first so cancelling or denying that prompt leaves the row intact.
    func delete(id: String) async throws {
        guard active[id] == nil, saving[id] == nil else { throw RecordingLibraryError.activeRecording }
        let directory = try recordingURL(id)
        let assetID = (try? readStatus(directory))?.photosAssetID ?? imported[id]?.assetID
        if let assetID {
            try await importer.deleteAsset(localIdentifier: assetID)
        }
        guard active[id] == nil, saving[id] == nil else { throw RecordingLibraryError.activeRecording }
        removeRecordingFiles(id: id, directory: directory)
    }

    /// Removes local stubs whose videos were deleted in Apple Photos. Does nothing if Scorebug
    /// doesn't already have Photos read access (never prompts). Returns the removed recording IDs.
    func pruneMissingPhotos(excludingID: String? = nil) async -> [String] {
        guard let entries = try? list(excludingID: excludingID) else { return [] }
        let saved = entries.compactMap { entry -> (id: String, assetID: String)? in
            guard entry.status == .inPhotos, let assetID = entry.photosAssetID,
                  active[entry.id] == nil, saving[entry.id] == nil
            else { return nil }
            return (entry.id, assetID)
        }
        guard !saved.isEmpty else { return [] }
        guard let present = await importer.existingAssetIDs(in: saved.map(\.assetID)) else { return [] }
        var pruned: [String] = []
        for item in saved where !present.contains(item.assetID) {
            guard active[item.id] == nil, saving[item.id] == nil, let directory = try? recordingURL(item.id) else { continue }
            removeRecordingFiles(id: item.id, directory: directory)
            pruned.append(item.id)
        }
        return pruned
    }

    private func removeRecordingFiles(id: String, directory: URL) {
        imported[id] = nil
        if FileManager.default.fileExists(atPath: directory.path) {
            try? FileManager.default.removeItem(at: directory)
        }
        let thumbnail = rootDirectory.appendingPathComponent("Thumbnails", isDirectory: true)
            .appendingPathComponent("\(id).jpg")
        if FileManager.default.fileExists(atPath: thumbnail.path) {
            try? FileManager.default.removeItem(at: thumbnail)
        }
    }

    /// Once per launch: a split cut short leaves a `.split-*` tail that never became a recording (its
    /// media is still whole in the match file) or `.drop-*` bundles in a match file.
    private func sweepSplitLeftovers() {
        guard !sweptSplitLeftovers else { return }
        sweptSplitLeftovers = true
        for name in (try? FileManager.default.contentsOfDirectory(atPath: rootDirectory.path)) ?? [] {
            let url = rootDirectory.appendingPathComponent(name)
            if name.hasPrefix(Self.splitPrefix) {
                try? FileManager.default.removeItem(at: url)
            } else if UUID(uuidString: name) != nil, active[name] == nil, (try? requireDirectory(url)) != nil {
                try? ArchiveSplitter.sweepDropped(url)
            }
        }
    }

    /// Moves the recording into Photos, named for when it started and `title` ("Eagles vs Hawks"),
    /// and returns the asset's identifier. Uses the mirror the recorder wrote as it went, so nothing
    /// is remuxed or read back; a recording without a whole mirror (interrupted, low space) is
    /// assembled from its pieces once. Afterwards only the row's status, header and thumbnail stay.
    /// Saving a recording that's already in Photos, or one that's being saved, returns that asset
    /// without saving it twice.
    func saveToPhotos(id: String, title: String?) async throws -> String {
        guard active[id] == nil else { throw RecordingLibraryError.activeRecording }
        if let pending = saving[id] { return try await pending.value }
        let directory = try recordingURL(id)
        try requireDirectory(directory)
        if let saved = (try? readStatus(directory))?.photosAssetID {
            removeMedia(directory)  // A save whose last step didn't finish.
            return saved
        }
        let pending = Task { try await self.moveToPhotos(id: id, directory: directory, title: title) }
        saving[id] = pending
        defer { saving[id] = nil }
        return try await pending.value
    }

    private func moveToPhotos(id: String, directory: URL, title: String?) async throws -> String {
        var status = (try? readStatus(directory)).flatMap { $0.id == id && $0.version == 1 ? $0 : nil }
            ?? StatusRecord(version: 1, id: id, createdAt: creationDate(directory))
        let archive = try ArchiveSegmentStore.index(directory: directory)
        let assetID: String
        let fileName: String
        if let done = imported[id] {
            (assetID, fileName) = done
        } else {
            _ = await thumbnail(id: id)  // The row keeps its picture after the media goes.
            guard archive.hasMedia else { throw RecordingLibraryError.noMedia }
            fileName = RecordingName.fileName(startedAt: status.createdAt, title: title)
            let source: URL
            var assembled: URL?
            if let mirror = archive.mirror {
                source = mirror
            } else {
                // Ask first, so a refusal never costs a whole copy of the match.
                try await importer.authorize()
                source = try await assemble(archive)
                assembled = source
            }
            defer {
                if let assembled {
                    try? FileManager.default.removeItem(at: assembled)
                    assembling.remove(assembled.lastPathComponent)
                }
            }
            assetID = try await importer.importVideo(movingFileAt: source, fileName: fileName)
            imported[id] = (assetID, fileName)
        }
        status.photosAssetID = assetID
        status.fileName = fileName
        status.summary = status.summary ?? (archive.hasMedia ? Summary(archive) : nil)
        status.completedAt = status.completedAt ?? Date()
        try writeStatus(status, directory: directory)
        imported[id] = nil
        removeMedia(directory)
        return assetID
    }

    /// The pieces as one new file in `.saving`, after clearing what a killed save left there and
    /// checking there's room for the copy.
    private func assemble(_ archive: RecoveredArchive) async throws -> URL {
        let folder = rootDirectory.appendingPathComponent(".saving", isDirectory: true)
        try createSafeDirectory(folder)
        // Assembling runs on this actor start to finish, so no copy is half-written here now; files
        // in `assembling` are whole copies waiting on Photos.
        for name in (try? FileManager.default.contentsOfDirectory(atPath: folder.path)) ?? [] where !assembling.contains(name) {
            try? FileManager.default.removeItem(at: folder.appendingPathComponent(name))
        }
        // A partial mirror (the app was killed) is no use now; free its space first.
        try? FileManager.default.removeItem(at: archive.directory.appendingPathComponent(ArchiveSegmentStore.mirrorFileName))
        let free = freeSpace?() ?? availableBytes()
        guard let free, free - 64 * 1024 * 1024 >= archive.byteCount else { throw RecordingLibraryError.insufficientSpace }
        let name = "\(UUID().uuidString).mp4"
        assembling.insert(name)
        let destination = folder.appendingPathComponent(name)
        try archive.assemble(to: destination)
        return destination
    }

    /// Everything but the status and the part header, which say what the recording was. Includes
    /// bundles a trim dropped but didn't get to delete.
    private func removeMedia(_ directory: URL) {
        let names = (try? FileManager.default.contentsOfDirectory(atPath: directory.path)) ?? []
        for name in names where name.hasSuffix(".segment") || name.hasPrefix(ArchiveSplitter.dropPrefix)
            || name == "manifest.json" || name == ArchiveSegmentStore.mirrorFileName {
            try? FileManager.default.removeItem(at: directory.appendingPathComponent(name))
        }
    }

    private func creationDate(_ directory: URL) -> Date {
        (try? FileManager.default.attributesOfItem(atPath: directory.path)[.creationDate] as? Date) ?? Date()
    }

    /// The whole video as one file, to share before it's in Photos: the mirror, when it's complete.
    func shareableFile(id: String) throws -> URL? {
        guard active[id] == nil else { throw RecordingLibraryError.activeRecording }
        let directory = try recordingURL(id)
        try requireDirectory(directory)
        return try ArchiveSegmentStore.index(directory: directory).mirror
    }

    /// The recording as something AVPlayer plays at once, read straight from its fragments.
    func playback(id: String) throws -> ArchivePlayback {
        guard active[id] == nil else { throw RecordingLibraryError.activeRecording }
        let directory = try recordingURL(id)
        try requireDirectory(directory)
        let archive = try ArchiveSegmentStore.index(directory: directory)
        guard archive.hasMedia else { throw RecordingLibraryError.noMedia }
        return try ArchivePlayback(archive)
    }

    /// A JPEG still from early in the recording, cached beside the recordings.
    /// Only the first few fragments are assembled, never the whole match.
    func thumbnail(id: String) async -> URL? {
        guard active[id] == nil, let directory = try? recordingURL(id) else { return nil }
        let thumbnails = rootDirectory.appendingPathComponent("Thumbnails", isDirectory: true)
        let destination = thumbnails.appendingPathComponent("\(id).jpg")
        if FileManager.default.fileExists(atPath: destination.path) { return destination }
        do {
            try createSafeDirectory(thumbnails)
            let archive = try ArchiveSegmentStore.index(directory: directory)
            guard archive.hasMedia else { return nil }
            let preview = thumbnails.appendingPathComponent(".preview-\(UUID().uuidString).mp4")
            defer { try? FileManager.default.removeItem(at: preview) }
            try archive.assemblePrefix(mediaSegments: 2, to: preview)
            let generator = AVAssetImageGenerator(asset: AVURLAsset(url: preview))
            generator.appliesPreferredTrackTransform = true
            generator.maximumSize = CGSize(width: 480, height: 270)
            let (image, _) = try await generator.image(at: CMTime(seconds: 1, preferredTimescale: 600))
            guard let sink = CGImageDestinationCreateWithURL(destination as CFURL, UTType.jpeg.identifier as CFString, 1, nil) else { return nil }
            CGImageDestinationAddImage(sink, image, [kCGImageDestinationLossyCompressionQuality: 0.7] as CFDictionary)
            return CGImageDestinationFinalize(sink) ? destination : nil
        } catch { return nil }
    }

    func availableBytes() -> Int64? {
        guard (try? prepareRoot()) != nil else { return nil }
        let attributes = try? FileManager.default.attributesOfFileSystem(forPath: rootDirectory.path)
        return (attributes?[.systemFreeSize] as? NSNumber)?.int64Value
    }

    private func inspect(_ directory: URL) -> RecordingEntry {
        let id = directory.lastPathComponent
        var createdAt = Date.distantPast
        var status: StatusRecord?
        var statusIssue: String?
        do {
            try requireDirectory(directory)
            createdAt = creationDate(directory)
            status = try readStatus(directory)
            guard status?.id == id, status?.version == 1 else { throw RecordingLibraryError.metadata("Invalid status record") }
            createdAt = status!.createdAt
        } catch {
            status = nil
            statusIssue = "Completion status is missing or unreadable; this recording may have been interrupted."
        }
        if let status, let assetID = status.photosAssetID, let summary = status.summary {
            return RecordingEntry(id: id, createdAt: createdAt, status: .inPhotos, reason: nil,
                                  duration: summary.duration, byteCount: summary.byteCount, height: summary.height,
                                  photosAssetID: assetID, fileName: status.fileName)
        }
        do {
            let completed = status?.completedAt != nil && status?.failure == nil
            let summary: Summary
            if completed, let saved = status?.summary {
                summary = saved
            } else {
                let archive = try ArchiveSegmentStore.index(directory: directory)
                guard archive.hasMedia else { throw RecordingLibraryError.noMedia }
                summary = Summary(archive)
            }
            let reason = completed ? nil : status?.failure ?? statusIssue ?? "Recording was interrupted. Recover the video saved so far."
            return RecordingEntry(id: id, createdAt: createdAt, status: completed ? .completed : .recoverable,
                                  reason: reason, duration: summary.duration, byteCount: summary.byteCount, height: summary.height)
        } catch {
            return RecordingEntry(id: id, createdAt: createdAt, status: .unavailable,
                                  reason: "Archive unavailable: \(error.localizedDescription)", duration: 0, byteCount: 0)
        }
    }

    private func recordingURL(_ id: String) throws -> URL {
        guard let uuid = UUID(uuidString: id), uuid.uuidString == id else { throw RecordingLibraryError.unsafePath }
        return rootDirectory.appendingPathComponent(id, isDirectory: true)
    }

    private func prepareRoot() throws { try createSafeDirectory(rootDirectory) }

    private func createSafeDirectory(_ url: URL) throws {
        // Platform Application Support/temporary ancestors are trusted locations.
        // The configured root and all recording/export children must be actual
        // directories; never follow a substituted recording or export symlink.
        var info = stat()
        if lstat(url.path, &info) == 0 { try requireDirectory(url); return }
        guard errno == ENOENT else { throw RecordingLibraryError.unsafePath }
        if url != rootDirectory { try requireDirectory(rootDirectory) }
        try FileManager.default.createDirectory(at: url, withIntermediateDirectories: url == rootDirectory)
        try requireDirectory(url)
    }

    private func requireDirectory(_ url: URL) throws {
        var info = stat()
        guard lstat(url.path, &info) == 0, info.st_mode & S_IFMT == S_IFDIR else { throw RecordingLibraryError.unsafePath }
    }

    private func readStatus(_ directory: URL) throws -> StatusRecord {
        let path = directory.appendingPathComponent("recording-status.json")
        let fd = open(path.path, O_RDONLY | O_NOFOLLOW | O_NONBLOCK)
        guard fd >= 0 else { throw RecordingLibraryError.metadata("Cannot open status") }
        let handle = FileHandle(fileDescriptor: fd, closeOnDealloc: true)
        defer { try? handle.close() }
        var info = stat()
        guard fstat(fd, &info) == 0, info.st_mode & S_IFMT == S_IFREG, info.st_size > 0, info.st_size <= 64 * 1024 else {
            throw RecordingLibraryError.metadata("Invalid status file")
        }
        let data = try handle.read(upToCount: 64 * 1024 + 1) ?? Data()
        return try JSONDecoder().decode(StatusRecord.self, from: data)
    }

    static func syncStatusDirectory(_ directory: URL) throws {
        let fd = open(directory.path, O_RDONLY | O_DIRECTORY | O_NOFOLLOW)
        guard fd >= 0 else { throw RecordingLibraryError.metadata("Cannot sync status") }
        defer { close(fd) }
        guard fsync(fd) == 0 else { throw RecordingLibraryError.metadata("Cannot sync status") }
    }

    private func writeStatus(_ status: StatusRecord, directory: URL) throws {
        var committedStatus: URL?
        do {
            try requireDirectory(directory)
            let destination = directory.appendingPathComponent("recording-status.json")
            var info = stat()
            if lstat(destination.path, &info) == 0 {
                guard info.st_mode & S_IFMT == S_IFREG else { throw RecordingLibraryError.unsafePath }
            } else if errno != ENOENT { throw RecordingLibraryError.unsafePath }
            let temporary = directory.appendingPathComponent(".status-\(UUID().uuidString)")
            let fd = open(temporary.path, O_WRONLY | O_CREAT | O_EXCL | O_NOFOLLOW, S_IRUSR | S_IWUSR)
            guard fd >= 0 else { throw RecordingLibraryError.metadata("Cannot create status") }
            let handle = FileHandle(fileDescriptor: fd, closeOnDealloc: true)
            defer { try? handle.close(); try? FileManager.default.removeItem(at: temporary) }
            try handle.write(contentsOf: JSONEncoder().encode(status))
            try handle.synchronize()
            try handle.close()
            guard rename(temporary.path, destination.path) == 0 else { throw RecordingLibraryError.metadata("Cannot commit status") }
            committedStatus = destination
            try statusSync(directory)
        } catch {
            // A rename can succeed before directory sync reports failure. Never
            // leave that unconfirmed completion marker visible on the next launch.
            // This removes only our status file, never an archive fragment.
            // A save to Photos never removes the status: the video may already be there.
            if status.completedAt != nil, status.photosAssetID == nil, let committedStatus {
                if unlink(committedStatus.path) == 0 { try? Self.syncStatusDirectory(directory) }
            }
            throw RecordingLibraryError.metadata(error.localizedDescription)
        }
    }
}
