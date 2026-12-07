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
/// The tail is written in full (`writeTail`) before the recording loses anything (`trim`), so a
/// crash part way leaves both whole: at worst the later segments are in both. Each fMP4 fragment
/// carries its own decode time, so the tail needs no rewriting: it plays from its first fragment.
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
    /// safe in a tail. Each dropped bundle is first renamed out of the `.segment` names (one atomic
    /// rename each, last first), so the recording is never seen with half a bundle: after a crash its
    /// segments are the kept ones, perhaps with some of the tail's still on, always contiguous. The
    /// `.drop-*` leftovers are removed on the next trim or `sweepDropped`. Then the mirror is
    /// truncated to the kept segments (one too short to hold them is removed: saving assembles from
    /// the pieces).
    public static func trim(_ directory: URL, before sequence: Int) throws -> RecoveredArchive {
        try trim(directory, before: sequence, afterRenaming: nil)
    }

    /// `afterRenaming` stands in for a crash once the dropped bundles are renamed (tests).
    static func trim(_ directory: URL, before sequence: Int,
                     afterRenaming: (() throws -> Void)?) throws -> RecoveredArchive {
        try sweepDropped(directory)
        let source = try ArchiveSegmentStore.index(directory: directory)
        guard sequence >= 2, sequence <= source.segments.count else { throw ArchiveSplitterError.invalidCut }
        let kept = Array(source.segments.prefix(sequence))
        for segment in source.segments[sequence...].reversed() {
            let bundle = directory.appendingPathComponent(Disk.bundleName(segment.sequence))
            guard rename(bundle.path, directory.appendingPathComponent(dropName(segment.sequence)).path) == 0 else {
                throw Disk.posix("drop segment")
            }
        }
        try Disk.syncDirectory(directory)
        try afterRenaming?()
        // The mirror only ever grows by whole committed pieces, in order, so it is always a prefix of
        // the recording's bytes: one at least as long as the kept segments starts with exactly them.
        // That holds after a trim interrupted past its truncation too.
        let mirror = directory.appendingPathComponent(ArchiveSegmentStore.mirrorFileName)
        let keptBytes = kept.reduce(Int64(0)) { $0 + Int64($1.byteCount) }
        var info = stat()
        if lstat(mirror.path, &info) == 0, info.st_mode & S_IFMT == S_IFREG, Int64(info.st_size) >= keptBytes {
            try Disk.truncate(mirror, to: keptBytes)
        } else if unlink(mirror.path) != 0, errno != ENOENT {
            throw Disk.posix("remove mirror")
        }
        // The manifest is only a cache: a stale one listing more segments than remain is ignored.
        let temporary = directory.appendingPathComponent(".manifest-\(UUID().uuidString)")
        defer { try? FileManager.default.removeItem(at: temporary) }
        try Disk.writeNew(JSONEncoder().encode(kept), to: temporary)
        guard rename(temporary.path, directory.appendingPathComponent("manifest.json").path) == 0 else {
            throw Disk.posix("replace manifest")
        }
        try Disk.syncDirectory(directory)
        try sweepDropped(directory)
        return try ArchiveSegmentStore.index(directory: directory)
    }

    /// Removes what an interrupted trim left: bundles already renamed out of the recording.
    public static func sweepDropped(_ directory: URL) throws {
        let names = try FileManager.default.contentsOfDirectory(atPath: directory.path)
        for name in names where name.hasPrefix(dropPrefix) {
            try FileManager.default.removeItem(at: directory.appendingPathComponent(name))
        }
    }

    /// What a trim renames a dropped bundle to, until it is deleted.
    public static let dropPrefix = ".drop-"
    static func dropName(_ sequence: Int) -> String { String(format: "\(dropPrefix)%06d", sequence) }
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
