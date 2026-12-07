import CryptoKit
import Darwin
import Foundation

public enum ArchiveSegmentKind: String, Codable, Sendable { case initialization, media }

public struct ArchiveSegment: Codable, Equatable, Sendable {
    public let sequence: Int
    public let kind: ArchiveSegmentKind
    public let startTime: Double?
    public let duration: Double?
    public let byteCount: Int
    public let sha256: String
}

public enum ArchiveStoreFailurePoint: Sendable { case beforeCommit, afterRename, beforeManifest }

public enum ArchiveStoreError: Error, Equatable, Sendable {
    case invalidProfile
    case invalidSegment
    case initializationRequired
    case duplicateInitialization
    case stopped
    case unknownCapacity
    case insufficientCapacity
    case corruptArchive(String)
    case unsupportedFile(String)
    case posix(operation: String, code: Int32)
}

private struct ArchiveHeader: Codable {
    let version: Int
    let profile: ArchiveProfile
}

/// A new, exclusive recording part. A committed segment directory is authoritative;
/// manifest.json is only a cache, so a crash while replacing it cannot hide media.
///
/// Every committed piece is also appended to `recording.mp4` (the mirror), a playable fragmented
/// MP4 that can be moved into Photos the moment recording stops. The mirror is best effort: any
/// trouble writing it (including low space) deletes it for the rest of the part, and the
/// segments remain the source to assemble from.
public final class ArchiveSegmentStore: @unchecked Sendable {
    public let directory: URL
    public let profile: ArchiveProfile
    public static let maximumSegmentBytes = 64 * 1024 * 1024
    public static let mirrorFileName = "recording.mp4"
    private let reserveBytes: Int64
    private let availableBytes: @Sendable () -> Int64?
    private let failureInjection: (@Sendable (ArchiveStoreFailurePoint) throws -> Void)?
    private let mirrorFailureInjection: (@Sendable () throws -> Void)?
    private var mirrorBroken = false
    private let lock = NSLock()
    private var committed: [ArchiveSegment] = []
    private var stopped = false
    private var failures = 0

    public var segments: [ArchiveSegment] { lock.withLock { committed } }
    public var failureCount: Int { lock.withLock { failures } }

    public init(directory: URL, profile: ArchiveProfile, reserveBytes: Int64 = 64 * 1024 * 1024,
                availableBytes: (@Sendable () -> Int64?)? = nil,
                failureInjection: (@Sendable (ArchiveStoreFailurePoint) throws -> Void)? = nil,
                mirrorFailureInjection: (@Sendable () throws -> Void)? = nil) throws {
        try profile.validate()
        guard reserveBytes >= 0 else { throw ArchiveStoreError.invalidProfile }
        self.directory = directory
        self.profile = profile
        self.reserveBytes = reserveBytes
        self.availableBytes = availableBytes ?? {
            let attributes = try? FileManager.default.attributesOfFileSystem(forPath: directory.path)
            return (attributes?[.systemFreeSize] as? NSNumber)?.int64Value
        }
        self.failureInjection = failureInjection
        self.mirrorFailureInjection = mirrorFailureInjection
        try Disk.requireDirectory(directory.deletingLastPathComponent())
        try Disk.makeDirectory(directory)
        // Keep a failed new part for diagnosis. Never reuse or erase its directory.
        try Disk.writeNew(try JSONEncoder().encode(ArchiveHeader(version: 1, profile: profile)),
                          to: directory.appendingPathComponent("part.json"))
        try Disk.syncDirectory(directory)
        try Disk.syncDirectory(directory.deletingLastPathComponent())
    }

    @discardableResult
    public func append(data: Data, kind: ArchiveSegmentKind, startTime: Double? = nil,
                       duration: Double? = nil) throws -> ArchiveSegment {
        try lock.withLock {
            guard !stopped else { throw ArchiveStoreError.stopped }
            guard !data.isEmpty, data.count <= Self.maximumSegmentBytes,
                  startTime.map({ $0.isFinite && $0 >= 0 }) ?? true,
                  duration.map({ $0.isFinite && $0 > 0 }) ?? true else {
                throw ArchiveStoreError.invalidSegment
            }
            if committed.isEmpty && kind != .initialization { throw ArchiveStoreError.initializationRequired }
            if !committed.isEmpty && kind == .initialization { throw ArchiveStoreError.duplicateInitialization }
            let segment = ArchiveSegment(sequence: committed.count, kind: kind, startTime: startTime,
                                         duration: duration, byteCount: data.count, sha256: Disk.hash(data))
            let staging = directory.appendingPathComponent(".staging-\(UUID().uuidString)")
            do {
                let encoder = JSONEncoder()
                let metadata = try encoder.encode(segment)
                let manifest = try encoder.encode(committed + [segment])
                let pendingBytes = Self.pendingWriteBytes(payloadByteCount: data.count,
                                                         metadata: metadata, manifest: manifest)
                guard let free = availableBytes() else { throw ArchiveStoreError.unknownCapacity }
                // Subtraction avoids overflow for injected or unusually large reserve values.
                guard free >= reserveBytes, free - reserveBytes >= pendingBytes else {
                    throw ArchiveStoreError.insufficientCapacity
                }
                try Disk.makeDirectory(staging)
                try Disk.writeNew(data, to: staging.appendingPathComponent("payload.bin"))
                try Disk.writeNew(metadata, to: staging.appendingPathComponent("metadata.json"))
                try Disk.syncDirectory(staging)
                try failureInjection?(.beforeCommit)
                try Disk.renameExclusive(staging, to: directory.appendingPathComponent(Disk.bundleName(segment.sequence)))
                try Disk.syncDirectory(directory)
                committed.append(segment)
                try failureInjection?(.afterRename)
                try failureInjection?(.beforeManifest)
                try replaceManifest(with: manifest)
                appendMirror(data, keepingFree: reserveBytes + pendingBytes)
                return segment
            } catch {
                stopped = true
                failures += 1
                // Only the staging path belonging to this append is eligible for cleanup.
                try? FileManager.default.removeItem(at: staging)
                throw error
            }
        }
    }

    /// Never throws: the mirror is a convenience and the archive above is already committed.
    /// It is dropped when writing it would leave less than `keepingFree` bytes, roughly what the
    /// archive needs for its next piece, so the copy never runs the recording out of space.
    private func appendMirror(_ data: Data, keepingFree: Int64) {
        guard !mirrorBroken else { return }
        let mirror = directory.appendingPathComponent(Self.mirrorFileName)
        do {
            try mirrorFailureInjection?()
            guard let free = availableBytes(), free >= keepingFree, free - keepingFree >= Int64(data.count) else {
                throw ArchiveStoreError.insufficientCapacity
            }
            let descriptor = open(mirror.path, O_WRONLY | O_CREAT | O_APPEND | O_NOFOLLOW, S_IRUSR | S_IWUSR)
            guard descriptor >= 0 else { throw Disk.posix("open mirror") }
            let handle = FileHandle(fileDescriptor: descriptor, closeOnDealloc: true)
            defer { try? handle.close() }
            try handle.write(contentsOf: data)
            try handle.synchronize()
        } catch {
            mirrorBroken = true
            unlink(mirror.path)
        }
    }

    /// Includes the new manifest's temporary copy; the old cache already consumes free space.
    /// The fixed allowance covers directory entries and filesystem allocation overhead.
    static func pendingWriteBytes(payloadByteCount: Int, metadata: Data, manifest: Data) -> Int64 {
        Int64(payloadByteCount) + Int64(metadata.count) + Int64(manifest.count) + 1024 * 1024
    }

    private func replaceManifest(with encoded: Data) throws {
        let temporary = directory.appendingPathComponent(".manifest-\(UUID().uuidString)")
        defer { try? FileManager.default.removeItem(at: temporary) }
        try Disk.writeNew(encoded, to: temporary)
        let target = directory.appendingPathComponent("manifest.json")
        guard rename(temporary.path, target.path) == 0 else { throw Disk.posix("replace manifest") }
        try Disk.syncDirectory(directory)
    }

    /// Every committed segment, with each payload read and checked against its hash. Reads the
    /// whole recording: use `index` to list, play or finish one.
    public static func recover(directory: URL) throws -> RecoveredArchive {
        let profile = try readProfile(directory)
        var segments: [ArchiveSegment] = []
        for bundle in try bundles(directory) {
            let segment = try readSegment(bundle, sequence: segments.count)
            try Disk.verifyAndCopy(bundle.appendingPathComponent("payload.bin"), segment: segment, output: nil)
            segments.append(segment)
        }
        return RecoveredArchive(directory: directory, profile: profile, segments: segments)
    }

    /// What was committed, without opening any media: the manifest, plus the metadata of segments
    /// committed after it was last written (a crash between the two). Takes milliseconds for a whole
    /// match. Payload hashes are checked when the media is copied out (`assemble`).
    public static func index(directory: URL) throws -> RecoveredArchive {
        let profile = try readProfile(directory)
        let bundles = try bundles(directory)
        var segments: [ArchiveSegment] = []
        if let data = try? Disk.readMetadata(directory.appendingPathComponent("manifest.json"), limit: maximumManifestBytes),
           let cached = try? JSONDecoder().decode([ArchiveSegment].self, from: data), cached.count <= bundles.count,
           (try? cached.enumerated().forEach { try validate($1, sequence: $0) }) != nil {
            segments = cached
        }
        for bundle in bundles.dropFirst(segments.count) { segments.append(try readSegment(bundle, sequence: segments.count)) }
        guard bundles.enumerated().allSatisfy({ $1.lastPathComponent == Disk.bundleName($0) }) else {
            throw ArchiveStoreError.corruptArchive("Noncontiguous segments")
        }
        return RecoveredArchive(directory: directory, profile: profile, segments: segments,
                                mirror: mirror(directory, byteCount: segments.reduce(0) { $0 + Int64($1.byteCount) }))
    }

    /// The mirror, only when it is a regular file holding exactly the committed bytes. A shorter
    /// one (a crash mid-write, a piece committed without its mirror write) is not offered.
    private static func mirror(_ directory: URL, byteCount: Int64) -> URL? {
        let url = directory.appendingPathComponent(mirrorFileName)
        var info = stat()
        guard byteCount > 0, lstat(url.path, &info) == 0, info.st_mode & S_IFMT == S_IFREG,
              Int64(info.st_size) == byteCount else { return nil }
        return url
    }

    /// Six hours of two-second segments is about 3 MB.
    private static let maximumManifestBytes = 16 * 1024 * 1024

    private static func readProfile(_ directory: URL) throws -> ArchiveProfile {
        try Disk.requireDirectory(directory)
        let header = try JSONDecoder().decode(ArchiveHeader.self, from: Disk.readMetadata(directory.appendingPathComponent("part.json")))
        guard header.version == 1 else { throw ArchiveStoreError.corruptArchive("Unsupported part version") }
        try header.profile.validate()
        return header.profile
    }

    private static func bundles(_ directory: URL) throws -> [URL] {
        try FileManager.default.contentsOfDirectory(at: directory, includingPropertiesForKeys: nil)
            .filter { $0.lastPathComponent.hasSuffix(".segment") }.sorted { $0.lastPathComponent < $1.lastPathComponent }
    }

    private static func readSegment(_ bundle: URL, sequence: Int) throws -> ArchiveSegment {
        try Disk.requireDirectory(bundle)
        let segment = try JSONDecoder().decode(ArchiveSegment.self, from: Disk.readMetadata(bundle.appendingPathComponent("metadata.json")))
        guard bundle.lastPathComponent == Disk.bundleName(segment.sequence) else {
            throw ArchiveStoreError.corruptArchive("Invalid or noncontiguous segment \(bundle.lastPathComponent)")
        }
        try validate(segment, sequence: sequence)
        return segment
    }

    private static func validate(_ segment: ArchiveSegment, sequence: Int) throws {
        guard segment.sequence == sequence, segment.kind == (sequence == 0 ? .initialization : .media),
              segment.byteCount > 0, segment.byteCount <= maximumSegmentBytes,
              segment.startTime.map({ $0.isFinite && $0 >= 0 }) ?? true,
              segment.duration.map({ $0.isFinite && $0 > 0 }) ?? true else {
            throw ArchiveStoreError.corruptArchive("Invalid or noncontiguous segment \(segment.sequence)")
        }
    }
}

public struct RecoveredArchive: Sendable {
    public let directory: URL
    public let profile: ArchiveProfile
    public let segments: [ArchiveSegment]
    /// `recording.mp4` when it holds every committed byte, so it can be used as the finished
    /// video without assembling. Only `index` reports it.
    public let mirror: URL?

    public init(directory: URL, profile: ArchiveProfile, segments: [ArchiveSegment], mirror: URL? = nil) {
        self.directory = directory
        self.profile = profile
        self.segments = segments
        self.mirror = mirror
    }

    /// Seconds of media, from the earliest fragment's start to the latest one's end.
    public var duration: Double {
        let spans = segments.compactMap { segment in
            segment.startTime.flatMap { start in segment.duration.map { (start: start, end: start + $0) } }
        }
        return max(0, (spans.map(\.end).max() ?? 0) - (spans.map(\.start).min() ?? 0))
    }
    public var byteCount: Int64 { segments.reduce(0) { $0 + Int64($1.byteCount) } }
    public var hasMedia: Bool { segments.contains { $0.kind == .media } }

    /// The file holding a segment's bytes.
    public func payload(_ segment: ArchiveSegment) -> URL {
        directory.appendingPathComponent(Disk.bundleName(segment.sequence)).appendingPathComponent("payload.bin")
    }

    /// Streams verified fragments into a new fragmented MP4; it does not remux them.
    public func assemble(to output: URL) throws {
        try assemble(segments, to: output)
    }

    /// The initialization segment plus the first `mediaSegments` media fragments:
    /// a short playable preview (thumbnails) without copying a whole recording.
    public func assemblePrefix(mediaSegments: Int, to output: URL) throws {
        try assemble(Array(segments.prefix(1 + max(1, mediaSegments))), to: output)
    }

    private func assemble(_ segments: [ArchiveSegment], to output: URL) throws {
        guard !segments.isEmpty else { throw ArchiveStoreError.initializationRequired }
        try Disk.requireDirectory(directory)
        try Disk.requireDirectory(output.deletingLastPathComponent())
        let temporary = output.deletingLastPathComponent().appendingPathComponent(".assembly-\(UUID().uuidString)")
        defer { try? FileManager.default.removeItem(at: temporary) }
        let descriptor = open(temporary.path, O_WRONLY | O_CREAT | O_EXCL | O_NOFOLLOW, S_IRUSR | S_IWUSR)
        guard descriptor >= 0 else { throw Disk.posix("create assembly") }
        let handle = FileHandle(fileDescriptor: descriptor, closeOnDealloc: true)
        defer { try? handle.close() }
        for segment in segments {
            let payload = payload(segment)
            try Disk.requireDirectory(payload.deletingLastPathComponent())
            try Disk.verifyAndCopy(payload, segment: segment, output: handle)
        }
        try handle.synchronize()
        try handle.close()
        try Disk.renameExclusive(temporary, to: output)
        try Disk.syncDirectory(output.deletingLastPathComponent())
    }
}

/// Shared with `ArchiveSplitter`, which builds archives in this same on-disk form.
enum Disk {
    static func posix(_ operation: String) -> ArchiveStoreError { .posix(operation: operation, code: errno) }
    static func bundleName(_ sequence: Int) -> String { String(format: "%06d.segment", sequence) }
    static func hash(_ data: Data) -> String { SHA256.hash(data: data).map { String(format: "%02x", $0) }.joined() }

    static func requireDirectory(_ url: URL) throws {
        var info = stat()
        guard lstat(url.path, &info) == 0 else { throw posix("inspect directory") }
        guard info.st_mode & S_IFMT == S_IFDIR else { throw ArchiveStoreError.unsupportedFile(url.lastPathComponent) }
    }

    static func makeDirectory(_ url: URL) throws {
        guard mkdir(url.path, S_IRWXU) == 0 else { throw posix("create directory") }
    }

    static func syncDirectory(_ url: URL) throws {
        let descriptor = open(url.path, O_RDONLY | O_DIRECTORY | O_NOFOLLOW)
        guard descriptor >= 0 else { throw posix("open directory") }
        defer { close(descriptor) }
        guard fsync(descriptor) == 0 else { throw posix("sync directory") }
    }

    static func renameExclusive(_ source: URL, to target: URL) throws {
        guard renamex_np(source.path, target.path, UInt32(RENAME_EXCL)) == 0 else { throw posix("commit new path") }
    }

    static func writeNew(_ data: Data, to url: URL) throws {
        let descriptor = open(url.path, O_WRONLY | O_CREAT | O_EXCL | O_NOFOLLOW, S_IRUSR | S_IWUSR)
        guard descriptor >= 0 else { throw posix("create file") }
        let handle = FileHandle(fileDescriptor: descriptor, closeOnDealloc: true)
        defer { try? handle.close() }
        try handle.write(contentsOf: data)
        try handle.synchronize()
    }

    static func openRegular(_ url: URL) throws -> (FileHandle, Int64) {
        let descriptor = open(url.path, O_RDONLY | O_NOFOLLOW | O_NONBLOCK)
        guard descriptor >= 0 else { throw posix("open regular file") }
        var info = stat()
        guard fstat(descriptor, &info) == 0 else {
            let error = posix("inspect file")
            close(descriptor)
            throw error
        }
        guard info.st_mode & S_IFMT == S_IFREG else {
            close(descriptor)
            throw ArchiveStoreError.unsupportedFile(url.lastPathComponent)
        }
        return (FileHandle(fileDescriptor: descriptor, closeOnDealloc: true), info.st_size)
    }

    static func readMetadata(_ url: URL, limit: Int = 64 * 1024) throws -> Data {
        let (handle, size) = try openRegular(url)
        defer { try? handle.close() }
        guard size > 0, size <= limit else { throw ArchiveStoreError.corruptArchive("Invalid metadata size") }
        let data = try handle.read(upToCount: limit + 1) ?? Data()
        guard data.count == size else { throw ArchiveStoreError.corruptArchive("Metadata changed while reading") }
        return data
    }

    static func verifyAndCopy(_ url: URL, segment: ArchiveSegment, output: FileHandle?) throws {
        let (input, size) = try openRegular(url)
        defer { try? input.close() }
        guard size == segment.byteCount else { throw ArchiveStoreError.corruptArchive("Payload size mismatch") }
        var hash = SHA256()
        var read = 0
        while true {
            // FileHandle bridges through Foundation's autoreleased buffers. A
            // recovery/export actor can verify gigabytes before its outer pool
            // drains, so release those buffers after each bounded chunk.
            let count = try autoreleasepool {
                guard let chunk = try input.read(upToCount: 1024 * 1024), !chunk.isEmpty else { return 0 }
                read += chunk.count
                guard read <= segment.byteCount else { throw ArchiveStoreError.corruptArchive("Payload grew while reading") }
                hash.update(data: chunk)
                try output?.write(contentsOf: chunk)
                return chunk.count
            }
            if count == 0 { break }
        }
        let digest = hash.finalize().map { String(format: "%02x", $0) }.joined()
        guard read == segment.byteCount, digest == segment.sha256 else { throw ArchiveStoreError.corruptArchive("Payload checksum mismatch") }
    }
}
