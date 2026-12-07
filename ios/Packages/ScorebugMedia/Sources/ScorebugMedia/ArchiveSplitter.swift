import Darwin
import Foundation

public enum ArchiveSplitterError: Error, Equatable, Sendable {
    /// The cut would leave the recording or the tail without media.
    case invalidCut
}

/// Cuts a finished recording in two at a media segment boundary: the camera phone hears about an
/// offline match end late, after its file has rolled over, so the match's file is cut where the
/// match really ended and what followed becomes a recording of its own. Nothing is dropped.
///
/// The tail is a whole archive in the store's own form: the recording's initialization segment,
/// then the later segments renumbered from 1, with their manifest and a mirror that is exactly
/// their bytes. The recording keeps the segments before the cut, and its mirror is truncated to
/// exactly those bytes. Both pass `ArchiveSegmentStore.recover` and `index`, so each is saved like
/// any other recording.
///
/// The tail is written in full before the recording loses anything, so a crash part way leaves
/// both whole: at worst the later segments are in both. Each fMP4 fragment carries its own decode
/// time, so the tail needs no rewriting: it plays from its first fragment.
public enum ArchiveSplitter {
    /// Room kept free for the recording that runs while the tail's mirror is written.
    public static let defaultReserveBytes: Int64 = 256 * 1024 * 1024

    /// Where to cut when the match ended `seconds` before the recording's end: the sequence of the
    /// first media segment the tail takes, at the segment boundary nearest that moment (the earlier
    /// one when two are as near). Nil keeps the recording whole: an end no more than one segment
    /// before the recording's end, or before its first media segment, or a segment without times.
    /// The recording always keeps at least its first media segment.
    public static func splitSequence(_ archive: RecoveredArchive, endedSecondsBeforeEnd seconds: Double) -> Int? {
        guard seconds.isFinite, seconds > archive.profile.segmentDuration else { return nil }
        var spans: [(sequence: Int, start: Double, end: Double)] = []
        for segment in archive.segments where segment.kind == .media {
            guard let start = segment.startTime, let duration = segment.duration else { return nil }
            spans.append((segment.sequence, start, start + duration))
        }
        guard spans.count >= 2, let first = spans.first?.start, let end = spans.map(\.end).max() else { return nil }
        let target = end - seconds
        guard target >= first else { return nil }
        // Candidates in time order, ending with the recording's own end (no cut); the first of
        // equally near ones wins.
        var best: (sequence: Int?, distance: Double)?
        for (sequence, time) in spans.dropFirst().map({ (Optional($0.sequence), $0.start) }) + [(nil, end)] {
            let distance = abs(time - target)
            if best.map({ distance < $0.distance }) ?? true { best = (sequence, distance) }
        }
        return best?.sequence
    }

    /// Moves segments `sequence...` of the recording at `directory` into a new archive at `tail`
    /// (which must not exist), then trims them from the recording. See `writeTail` and `trim`.
    public static func split(directory: URL, at sequence: Int, tail: URL,
                             reserveBytes: Int64 = defaultReserveBytes,
                             availableBytes: (@Sendable () -> Int64?)? = nil) throws -> (head: RecoveredArchive, tail: RecoveredArchive) {
        let written = try writeTail(of: directory, from: sequence, to: tail, reserveBytes: reserveBytes,
                                    availableBytes: availableBytes)
        return (try trim(directory, before: sequence), written)
    }

    /// Writes the recording's initialization segment and its segments `sequence...` as a new archive
    /// at `tail`, with its mirror. The recording is not changed. Payloads are hard links (a copy
    /// where linking isn't possible); the mirror is a copy, written only when it leaves
    /// `reserveBytes` free for the recording under way, and checked against every segment's hash.
    /// On any failure the tail is removed and the recording stays whole.
    public static func writeTail(of directory: URL, from sequence: Int, to tail: URL,
                                 reserveBytes: Int64 = defaultReserveBytes,
                                 availableBytes: (@Sendable () -> Int64?)? = nil) throws -> RecoveredArchive {
        let source = try ArchiveSegmentStore.index(directory: directory)
        guard sequence >= 2, sequence < source.segments.count,
              source.segments[1...].allSatisfy({ $0.kind == .media }) else { throw ArchiveSplitterError.invalidCut }
        let parent = tail.deletingLastPathComponent()
        try Disk.requireDirectory(parent)
        let pieces = [source.segments[0]] + source.segments[sequence...]
        let bytes = pieces.reduce(Int64(0)) { $0 + Int64($1.byteCount) }
        let free = availableBytes?() ?? (try? FileManager.default.attributesOfFileSystem(forPath: parent.path))
            .flatMap { ($0[.systemFreeSize] as? NSNumber)?.int64Value }
        guard let free else { throw ArchiveStoreError.unknownCapacity }
        guard free >= reserveBytes, free - reserveBytes >= bytes else { throw ArchiveStoreError.insufficientCapacity }
        try Disk.makeDirectory(tail)
        do {
            try Disk.writeNew(Disk.readMetadata(directory.appendingPathComponent("part.json")),
                              to: tail.appendingPathComponent("part.json"))
            let encoder = JSONEncoder()
            var segments: [ArchiveSegment] = []
            for piece in pieces {
                let segment = ArchiveSegment(sequence: segments.count, kind: piece.kind, startTime: piece.startTime,
                                             duration: piece.duration, byteCount: piece.byteCount, sha256: piece.sha256)
                let staging = tail.appendingPathComponent(".staging-\(UUID().uuidString)")
                try Disk.makeDirectory(staging)
                try Disk.linkOrCopy(source.payload(piece), to: staging.appendingPathComponent("payload.bin"))
                try Disk.writeNew(encoder.encode(segment), to: staging.appendingPathComponent("metadata.json"))
                try Disk.syncDirectory(staging)
                try Disk.renameExclusive(staging, to: tail.appendingPathComponent(Disk.bundleName(segment.sequence)))
                segments.append(segment)
            }
            try Disk.writeNew(encoder.encode(segments), to: tail.appendingPathComponent("manifest.json"))
            try Disk.syncDirectory(tail)
            let archive = RecoveredArchive(directory: tail, profile: source.profile, segments: segments)
            try archive.assemble(to: tail.appendingPathComponent(ArchiveSegmentStore.mirrorFileName))
            try Disk.syncDirectory(parent)
            return try ArchiveSegmentStore.index(directory: tail)
        } catch {
            try? FileManager.default.removeItem(at: tail)
            throw error
        }
    }

    /// Drops segments `sequence...` from the recording at `directory`: call it only once they are
    /// safe in a tail. A whole mirror is truncated to the segments that remain; a mirror that wasn't
    /// whole is removed (saving assembles from the pieces). The last segments go first, so the
    /// archive stays contiguous at every step.
    public static func trim(_ directory: URL, before sequence: Int) throws -> RecoveredArchive {
        let source = try ArchiveSegmentStore.index(directory: directory)
        guard sequence >= 2, sequence <= source.segments.count else { throw ArchiveSplitterError.invalidCut }
        let kept = Array(source.segments.prefix(sequence))
        let mirror = directory.appendingPathComponent(ArchiveSegmentStore.mirrorFileName)
        if source.mirror != nil {
            try Disk.truncate(mirror, to: kept.reduce(Int64(0)) { $0 + Int64($1.byteCount) })
        } else if unlink(mirror.path) != 0, errno != ENOENT {
            throw Disk.posix("remove mirror")
        }
        for segment in source.segments[sequence...].reversed() {
            try FileManager.default.removeItem(at: directory.appendingPathComponent(Disk.bundleName(segment.sequence)))
        }
        try Disk.syncDirectory(directory)
        // The manifest is only a cache: a stale one listing more segments than remain is ignored.
        let temporary = directory.appendingPathComponent(".manifest-\(UUID().uuidString)")
        defer { try? FileManager.default.removeItem(at: temporary) }
        try Disk.writeNew(JSONEncoder().encode(kept), to: temporary)
        guard rename(temporary.path, directory.appendingPathComponent("manifest.json").path) == 0 else {
            throw Disk.posix("replace manifest")
        }
        try Disk.syncDirectory(directory)
        return try ArchiveSegmentStore.index(directory: directory)
    }
}

extension Disk {
    /// A second name for an immutable payload; a copy when the filesystem can't link.
    static func linkOrCopy(_ source: URL, to target: URL) throws {
        if link(source.path, target.path) == 0 { return }
        guard errno == EXDEV || errno == EPERM || errno == ENOTSUP || errno == EMLINK else { throw posix("link payload") }
        try FileManager.default.copyItem(at: source, to: target)
        let (handle, _) = try openRegular(target)
        defer { try? handle.close() }
        try handle.synchronize()
    }

    static func truncate(_ url: URL, to length: Int64) throws {
        let descriptor = open(url.path, O_WRONLY | O_NOFOLLOW)
        guard descriptor >= 0 else { throw posix("open mirror") }
        defer { close(descriptor) }
        guard ftruncate(descriptor, off_t(length)) == 0 else { throw posix("truncate mirror") }
        guard fsync(descriptor) == 0 else { throw posix("sync mirror") }
    }
}
