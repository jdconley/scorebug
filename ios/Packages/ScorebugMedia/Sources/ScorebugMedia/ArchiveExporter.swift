@preconcurrency import AVFoundation
import CoreVideo
import Darwin
import Foundation

public struct ArchiveExportResult: Sendable, Equatable {
    public let url: URL
    public let videoFrames: Int64
    public let audioPackets: Int64
    public let duration: Double
}

public enum ArchiveExportError: Error, Equatable, Sendable {
    case destinationExists
    case unsupportedFile(String)
    case unknownCapacity
    case insufficientCapacity
    case invalidMedia(String)
    case exportFailed(String)
    case posix(operation: String, code: Int32)
}

/// Remuxes a part without reencoding: every fragment's hash is checked as it's copied, and every
/// output sample is read back (not decoded, which would take minutes for a match) before the MP4 is
/// published. The original segment bundles are retained on every outcome.
public actor ArchiveExporter {
    private let availableBytes: @Sendable (URL) -> Int64?

    public init() {
        availableBytes = { directory in
            let attributes = try? FileManager.default.attributesOfFileSystem(forPath: directory.path)
            return (attributes?[.systemFreeSize] as? NSNumber)?.int64Value
        }
    }

    init(availableBytes: @escaping @Sendable (URL) -> Int64?) {
        self.availableBytes = availableBytes
    }

    public func export(_ archive: RecoveredArchive, to destination: URL) async throws -> ArchiveExportResult {
        try Task.checkCancellation()
        guard destination.isFileURL else { throw ArchiveExportError.unsupportedFile(destination.absoluteString) }
        let parent = destination.deletingLastPathComponent()
        try ExportDisk.requireDirectory(parent)
        try ExportDisk.requireAbsent(destination)
        try requireCapacity(archive, at: parent)

        // An exclusively created private directory establishes ownership before any cleanup.
        // Both intermediates remain on the destination filesystem for atomic publication.
        let workspace = parent.appendingPathComponent(".archive-export-\(UUID().uuidString)")
        guard mkdir(workspace.path, S_IRWXU) == 0 else { throw ExportDisk.posix("create export workspace") }
        defer { try? FileManager.default.removeItem(at: workspace) }
        let assembled = workspace.appendingPathComponent("assembled.mp4")
        let staged = workspace.appendingPathComponent("export.mp4")
        try archive.assemble(to: assembled)
        try Task.checkCancellation()

        let asset = AVURLAsset(url: assembled)
        guard let session = AVAssetExportSession(asset: asset, presetName: AVAssetExportPresetPassthrough),
              session.supportedFileTypes.contains(.mp4) else {
            throw ArchiveExportError.invalidMedia("This archive cannot be remuxed to MP4")
        }
        session.outputURL = staged
        session.outputFileType = .mp4
        session.shouldOptimizeForNetworkUse = true
        let operation = ExportOperation(session)
        await withTaskCancellationHandler {
            await withCheckedContinuation { continuation in
                operation.start { continuation.resume() }
            }
        } onCancel: {
            operation.cancel()
        }
        // Completion is awaited even on cancellation: AVFoundation must release its file
        // before the private workspace is removed.
        try Task.checkCancellation()
        guard session.status == .completed else {
            throw ArchiveExportError.exportFailed(session.error?.localizedDescription ?? "Export did not complete (\(session.status.rawValue))")
        }
        let result = try await validate(staged, destination: destination)
        try Task.checkCancellation()
        try ExportDisk.syncRegular(staged)
        try Task.checkCancellation()
        // RENAME_EXCL performs the absence check atomically, including a target created
        // after preflight. Never remove the target when this fails.
        guard renamex_np(staged.path, destination.path, UInt32(RENAME_EXCL)) == 0 else {
            if errno == EEXIST { throw ArchiveExportError.destinationExists }
            throw ExportDisk.posix("publish MP4")
        }
        try ExportDisk.syncDirectory(parent)
        return result
    }

    private func requireCapacity(_ archive: RecoveredArchive, at parent: URL) throws {
        var bytes: Int64 = 0
        for segment in archive.segments {
            let (sum, overflow) = bytes.addingReportingOverflow(Int64(segment.byteCount))
            guard segment.byteCount > 0, !overflow else { throw ArchiveExportError.insufficientCapacity }
            bytes = sum
        }
        // Assembly plus export, 10% MP4/index overhead, and a 64 MiB reserve.
        let (copies, overflow) = bytes.multipliedReportingOverflow(by: 2)
        let (withOverhead, overflow2) = copies.addingReportingOverflow(bytes / 10)
        let (required, overflow3) = withOverhead.addingReportingOverflow(64 * 1024 * 1024)
        guard !overflow, !overflow2, !overflow3 else { throw ArchiveExportError.insufficientCapacity }
        guard let free = availableBytes(parent) else { throw ArchiveExportError.unknownCapacity }
        guard free >= required else { throw ArchiveExportError.insufficientCapacity }
    }

    private func validate(_ staged: URL, destination: URL) async throws -> ArchiveExportResult {
        let asset = AVURLAsset(url: staged)
        let videos = try await asset.loadTracks(withMediaType: .video)
        let audios = try await asset.loadTracks(withMediaType: .audio)
        let duration = try await asset.load(.duration).seconds
        try Task.checkCancellation()
        guard videos.count == 1, audios.count == 1, duration.isFinite, duration > 0 else {
            throw ArchiveExportError.invalidMedia("Expected one video track, one audio track, and a positive duration")
        }
        let reader = try AVAssetReader(asset: asset)
        let video = AVAssetReaderTrackOutput(track: videos[0], outputSettings: nil)
        let audio = AVAssetReaderTrackOutput(track: audios[0], outputSettings: nil)
        video.alwaysCopiesSampleData = false
        audio.alwaysCopiesSampleData = false
        guard reader.canAdd(video), reader.canAdd(audio) else {
            throw ArchiveExportError.invalidMedia("The exported tracks can't be read")
        }
        reader.add(video)
        reader.add(audio)
        guard reader.startReading() else {
            throw ArchiveExportError.invalidMedia(reader.error?.localizedDescription ?? "Cannot read the exported MP4")
        }
        defer { if reader.status == .reading { reader.cancelReading() } }
        var videoFrames: Int64 = 0
        var audioPackets: Int64 = 0
        var videoEnded = false
        var audioEnded = false
        // Each iteration releases both buffers; memory is independent of duration.
        while !videoEnded || !audioEnded {
            try Task.checkCancellation()
            try autoreleasepool {
                if !videoEnded {
                    if let sample = video.copyNextSampleBuffer() {
                        // A sample with no data is an edit boundary marker, not a frame.
                        if CMSampleBufferGetTotalSampleSize(sample) > 0 { videoFrames += Int64(CMSampleBufferGetNumSamples(sample)) }
                    } else { videoEnded = true }
                }
                if !audioEnded {
                    if let sample = audio.copyNextSampleBuffer() {
                        if CMSampleBufferGetTotalSampleSize(sample) > 0 { audioPackets += Int64(CMSampleBufferGetNumSamples(sample)) }
                    } else { audioEnded = true }
                }
            }
        }
        try Task.checkCancellation()
        guard reader.status == .completed, videoFrames > 0, audioPackets > 0 else {
            throw ArchiveExportError.invalidMedia(reader.error?.localizedDescription ?? "The exported MP4 could not be read to the end")
        }
        return ArchiveExportResult(url: destination, videoFrames: videoFrames, audioPackets: audioPackets, duration: duration)
    }
}

/// AVFoundation permits cancellation from another thread. The lock closes the race
/// between task cancellation and starting the legacy, iOS 17/macOS 13 export API.
private final class ExportOperation: @unchecked Sendable {
    private let session: AVAssetExportSession
    private let lock = NSLock()
    private var cancelled = false

    init(_ session: AVAssetExportSession) { self.session = session }

    func start(completion: @escaping @Sendable () -> Void) {
        lock.lock()
        if cancelled {
            lock.unlock()
            completion()
            return
        }
        session.exportAsynchronously(completionHandler: completion)
        lock.unlock()
    }

    func cancel() {
        lock.withLock {
            cancelled = true
            session.cancelExport()
        }
    }
}

private enum ExportDisk {
    static func posix(_ operation: String) -> ArchiveExportError { .posix(operation: operation, code: errno) }

    static func requireDirectory(_ url: URL) throws {
        var info = stat()
        guard lstat(url.path, &info) == 0 else { throw posix("inspect export directory") }
        guard info.st_mode & S_IFMT == S_IFDIR else { throw ArchiveExportError.unsupportedFile(url.path) }
    }

    static func requireAbsent(_ url: URL) throws {
        var info = stat()
        if lstat(url.path, &info) == 0 {
            guard info.st_mode & S_IFMT == S_IFREG else { throw ArchiveExportError.unsupportedFile(url.path) }
            throw ArchiveExportError.destinationExists
        }
        guard errno == ENOENT else { throw posix("inspect export target") }
    }

    static func syncRegular(_ url: URL) throws {
        let descriptor = open(url.path, O_RDONLY | O_NOFOLLOW | O_NONBLOCK)
        guard descriptor >= 0 else { throw posix("open exported MP4") }
        defer { close(descriptor) }
        var info = stat()
        guard fstat(descriptor, &info) == 0 else { throw posix("inspect exported MP4") }
        guard info.st_mode & S_IFMT == S_IFREG else { throw ArchiveExportError.unsupportedFile(url.path) }
        guard info.st_size > 0 else { throw ArchiveExportError.invalidMedia("Empty exported MP4") }
        guard fsync(descriptor) == 0 else { throw posix("sync exported MP4") }
    }

    static func syncDirectory(_ url: URL) throws {
        let descriptor = open(url.path, O_RDONLY | O_DIRECTORY | O_NOFOLLOW)
        guard descriptor >= 0 else { throw posix("open export parent") }
        defer { close(descriptor) }
        guard fsync(descriptor) == 0 else { throw posix("sync export parent") }
    }
}
