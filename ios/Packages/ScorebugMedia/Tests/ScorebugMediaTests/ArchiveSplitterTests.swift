@preconcurrency import AVFoundation
import XCTest
@testable import ScorebugMedia

/// The camera phone hears about an offline match end late: the closed match file is cut at the
/// segment nearest the real end, and what follows becomes a recording of its own.
final class ArchiveSplitterTests: XCTestCase {
    private let profile = ArchiveProfile(width: 320, height: 240, videoBitRate: 200_000, segmentDuration: 2)

    // MARK: Where to cut

    /// Media segments 2 s long from 10 s (the capture clock) to 22 s: sequences 1...6.
    private func planned(_ durations: [Double] = [2, 2, 2, 2, 2, 2]) -> RecoveredArchive {
        var start = 10.0
        var segments = [ArchiveSegment(sequence: 0, kind: .initialization, startTime: nil, duration: nil, byteCount: 1, sha256: "")]
        for (index, duration) in durations.enumerated() {
            segments.append(ArchiveSegment(sequence: index + 1, kind: .media, startTime: start, duration: duration,
                                           byteCount: 1, sha256: ""))
            start += duration
        }
        return RecoveredArchive(directory: URL(fileURLWithPath: "/plan"), profile: profile, segments: segments)
    }

    func testCutsAtTheSegmentBoundaryNearestTheEnd() {
        // Ended 5 s before 22 s, at 17 s: boundaries at 16 and 18 are equally near; the earlier wins,
        // so nothing after the end stays in the match file.
        XCTAssertEqual(ArchiveSplitter.splitSequence(planned(), endedSecondsBeforeEnd: 5), 4)
        // 15.5 s: 16 s (sequence 4) is nearest.
        XCTAssertEqual(ArchiveSplitter.splitSequence(planned(), endedSecondsBeforeEnd: 6.5), 4)
        // 14.6 s: 14 s (sequence 3).
        XCTAssertEqual(ArchiveSplitter.splitSequence(planned(), endedSecondsBeforeEnd: 7.4), 3)
    }

    func testNoCutWhenTheEndIsWithinTheLastSegment() {
        XCTAssertNil(ArchiveSplitter.splitSequence(planned(), endedSecondsBeforeEnd: 0))
        XCTAssertNil(ArchiveSplitter.splitSequence(planned(), endedSecondsBeforeEnd: 1.5))
        XCTAssertNil(ArchiveSplitter.splitSequence(planned(), endedSecondsBeforeEnd: 2))
        XCTAssertNil(ArchiveSplitter.splitSequence(planned(), endedSecondsBeforeEnd: -30), "an end in the future")
        // The last segment is short (0.5 s, ending at 20.5 s): 2.5 s back is 18 s, a boundary.
        XCTAssertEqual(ArchiveSplitter.splitSequence(planned([2, 2, 2, 2, 2, 0.5]), endedSecondsBeforeEnd: 2.5), 5)
    }

    func testNoCutBeforeTheFirstMediaSegment() {
        XCTAssertNil(ArchiveSplitter.splitSequence(planned(), endedSecondsBeforeEnd: 12.5), "ended before the file began")
        XCTAssertNil(ArchiveSplitter.splitSequence(planned(), endedSecondsBeforeEnd: 600))
        // Inside the first segment: the match file keeps that one segment.
        XCTAssertEqual(ArchiveSplitter.splitSequence(planned(), endedSecondsBeforeEnd: 11.5), 2)
    }

    func testNoCutWithoutSegmentTimes() {
        let archive = planned()
        var segments = archive.segments
        segments[3] = ArchiveSegment(sequence: 3, kind: .media, startTime: nil, duration: nil, byteCount: 1, sha256: "")
        let untimed = RecoveredArchive(directory: archive.directory, profile: profile, segments: segments)
        XCTAssertNil(ArchiveSplitter.splitSequence(untimed, endedSecondsBeforeEnd: 5))
    }

    // MARK: Cutting a real recording

    func testSplittingFiveSecondsBackMovesWholeSegmentsIntoAPlayableTail() async throws {
        let root = try temporaryRoot()
        let original = try await recording(seconds: 12, in: root.appendingPathComponent("match"))
        let before = try ArchiveSegmentStore.index(directory: original.directory)
        let originalMirror = try Data(contentsOf: XCTUnwrap(before.mirror))
        let originalCount = try await MediaSampleCount.read(XCTUnwrap(before.mirror))
        XCTAssertEqual(originalCount.videoFrames, 360)
        XCTAssertGreaterThanOrEqual(before.segments.count, 6, "about six 2 s segments")

        let sequence = try XCTUnwrap(ArchiveSplitter.splitSequence(before, endedSecondsBeforeEnd: 5))
        let (head, tail) = try split(directory: original.directory, at: sequence,
                                                     tail: root.appendingPathComponent("tail"))

        // Whole segments: the match file keeps those before the cut, the tail takes the rest.
        XCTAssertEqual(head.segments, Array(before.segments.prefix(sequence)))
        XCTAssertEqual(tail.segments.count, before.segments.count - sequence + 1)
        XCTAssertEqual(tail.segments.map(\.sequence), Array(0..<tail.segments.count), "renumbered from 0")
        XCTAssertEqual(tail.segments.first?.sha256, before.segments.first?.sha256, "the tail starts with the same init")
        XCTAssertEqual(tail.segments.dropFirst().map(\.sha256), before.segments.dropFirst(sequence).map(\.sha256))
        let end = before.duration + (before.segments[1].startTime ?? 0)
        let cut = try XCTUnwrap(before.segments[sequence].startTime)
        XCTAssertEqual(cut, end - 5, accuracy: 1.01, "cut at the boundary nearest the end")

        // Both are whole archives again, as found after a crash, with each mirror offered.
        for archive in [head, tail] {
            let recovered = try ArchiveSegmentStore.recover(directory: archive.directory)
            let indexed = try ArchiveSegmentStore.index(directory: archive.directory)
            XCTAssertEqual(recovered.segments, archive.segments)
            XCTAssertEqual(indexed.segments, archive.segments)
            XCTAssertEqual(recovered.profile, profile)
            let mirror = try XCTUnwrap(indexed.mirror, "the mirror holds exactly the committed bytes")
            let assembled = root.appendingPathComponent("assembled-\(UUID().uuidString).mp4")
            try indexed.assemble(to: assembled)
            XCTAssertEqual(try Data(contentsOf: mirror), try Data(contentsOf: assembled))
        }
        let headMirror = try Data(contentsOf: XCTUnwrap(ArchiveSegmentStore.index(directory: head.directory).mirror))
        XCTAssertEqual(headMirror, originalMirror.prefix(headMirror.count), "the match file's mirror is truncated, not rewritten")

        // Nothing is dropped, and both play.
        let headCount = try await MediaSampleCount.read(XCTUnwrap(ArchiveSegmentStore.index(directory: head.directory).mirror))
        let tailMirror = try XCTUnwrap(ArchiveSegmentStore.index(directory: tail.directory).mirror)
        let tailCount = try await MediaSampleCount.read(tailMirror)
        XCTAssertEqual(headCount.videoFrames + tailCount.videoFrames, originalCount.videoFrames)
        XCTAssertEqual(headCount.audioPackets + tailCount.audioPackets, originalCount.audioPackets)
        XCTAssertEqual(headCount.duration, head.duration, accuracy: 0.1)
        XCTAssertEqual(tailCount.duration, tail.duration, accuracy: 0.1, "the tail plays from its own start, not the match's")
        XCTAssertGreaterThan(tailCount.videoFrames, 90)
        let decoded = try await decodedFrames(tailMirror)
        XCTAssertEqual(decoded, tailCount.videoFrames, "every tail frame decodes")
        let still = try await AVAssetImageGenerator(asset: AVURLAsset(url: tailMirror)).image(at: .zero)
        XCTAssertEqual(still.image.width, 320)
    }

    func testSplitRefusesACutThatWouldLeaveEitherFileWithoutMedia() async throws {
        let root = try temporaryRoot()
        let original = try await recording(seconds: 6, in: root.appendingPathComponent("match"))
        for sequence in [0, 1, original.segments.count] {
            XCTAssertThrowsError(try split(directory: original.directory, at: sequence,
                                                           tail: root.appendingPathComponent("tail-\(sequence)")))
            XCTAssertFalse(FileManager.default.fileExists(atPath: root.appendingPathComponent("tail-\(sequence)").path))
        }
        XCTAssertEqual(try ArchiveSegmentStore.recover(directory: original.directory).segments, original.segments)
    }

    /// The tail's mirror is a copy: without room for it beside the recording under way, nothing is
    /// cut and the match file stays whole.
    func testNoRoomForTheTailLeavesTheRecordingWhole() async throws {
        let root = try temporaryRoot()
        let original = try await recording(seconds: 6, in: root.appendingPathComponent("match"))
        let tail = root.appendingPathComponent("tail")
        XCTAssertThrowsError(try split(directory: original.directory, at: 2, tail: tail,
                                                       reserveBytes: 1024, availableBytes: { 2048 })) {
            XCTAssertEqual($0 as? ArchiveStoreError, .insufficientCapacity)
        }
        XCTAssertFalse(FileManager.default.fileExists(atPath: tail.path))
        let index = try ArchiveSegmentStore.index(directory: original.directory)
        XCTAssertEqual(index.segments, original.segments)
        XCTAssertNotNil(index.mirror)
    }

    /// A match file without a whole mirror (low space while recording) still splits: neither file
    /// offers one, and both assemble from their pieces.
    func testSplitWithoutAMirror() async throws {
        let root = try temporaryRoot()
        let original = try await recording(seconds: 8, in: root.appendingPathComponent("match"))
        try FileManager.default.removeItem(at: original.directory.appendingPathComponent(ArchiveSegmentStore.mirrorFileName))
        let sequence = try XCTUnwrap(ArchiveSplitter.splitSequence(original, endedSecondsBeforeEnd: 3.5))
        let (head, tail) = try split(directory: original.directory, at: sequence,
                                                     tail: root.appendingPathComponent("tail"))
        XCTAssertNil(try ArchiveSegmentStore.index(directory: head.directory).mirror)
        XCTAssertNotNil(try ArchiveSegmentStore.index(directory: tail.directory).mirror, "the tail's mirror is written fresh")
        XCTAssertEqual(try ArchiveSegmentStore.recover(directory: head.directory).segments.count, sequence)
    }

    /// A crash after the dropped bundles were renamed, before they were deleted (one of them half
    /// deleted): the match file is exactly its kept segments, plays from its pieces, and the next
    /// trim clears the leftovers.
    func testACrashMidTrimLeavesExactlyTheKeptSegments() async throws {
        let root = try temporaryRoot()
        let original = try await recording(seconds: 12, in: root.appendingPathComponent("match"))
        let sequence = 4
        _ = try ArchiveSplitter.writeTail(of: original.directory, from: sequence, to: root.appendingPathComponent("tail"))
        struct Crash: Error {}
        XCTAssertThrowsError(try ArchiveSplitter.trim(original.directory, before: sequence, afterRenaming: { throw Crash() }))
        let dropped = try FileManager.default.contentsOfDirectory(atPath: original.directory.path).filter { $0.hasPrefix(".drop-") }
        XCTAssertEqual(dropped.count, original.segments.count - sequence)
        // Deleting a bundle isn't atomic: half of one is gone.
        try FileManager.default.removeItem(at: original.directory.appendingPathComponent(dropped[0]).appendingPathComponent("payload.bin"))

        let kept = Array(original.segments.prefix(sequence))
        let indexed = try ArchiveSegmentStore.index(directory: original.directory)
        XCTAssertEqual(indexed.segments, kept)
        XCTAssertNil(indexed.mirror, "the mirror still holds the dropped bytes, so it isn't offered")
        XCTAssertEqual(try ArchiveSegmentStore.recover(directory: original.directory).segments, kept)
        let assembled = root.appendingPathComponent("head.mp4")
        try indexed.assemble(to: assembled)
        let count = try await MediaSampleCount.read(assembled)
        XCTAssertEqual(count.videoFrames, 180, "segments 1...3 of 2 s")

        let trimmed = try ArchiveSplitter.trim(original.directory, before: sequence)
        XCTAssertEqual(trimmed.segments, kept)
        let mirror = try XCTUnwrap(trimmed.mirror, "the mirror is cut to the kept bytes again")
        XCTAssertEqual(try Data(contentsOf: mirror), try Data(contentsOf: assembled))
        XCTAssertEqual(try FileManager.default.contentsOfDirectory(atPath: original.directory.path).filter { $0.hasPrefix(".drop-") }, [])
    }

    // MARK: Helpers

    /// What the library does: the whole tail first, then the trim.
    private func split(directory: URL, at sequence: Int, tail: URL, reserveBytes: Int64 = ArchiveSplitter.defaultReserveBytes,
                       availableBytes: (@Sendable () -> Int64?)? = nil) throws -> (head: RecoveredArchive, tail: RecoveredArchive) {
        let written = try ArchiveSplitter.writeTail(of: directory, from: sequence, to: tail, reserveBytes: reserveBytes,
                                                    availableBytes: availableBytes)
        return (try ArchiveSplitter.trim(directory, before: sequence), written)
    }

    private func temporaryRoot() throws -> URL {
        let root = FileManager.default.temporaryDirectory.appendingPathComponent("splitter-\(UUID().uuidString)")
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
        addTeardownBlock { try? FileManager.default.removeItem(at: root) }
        return root
    }

    /// A real recording from the capture clock's 100 000 s, as the camera's host clock gives.
    private func recording(seconds: Int, in directory: URL) async throws -> RecoveredArchive {
        let writer = try SegmentedArchiveWriter(directory: directory, profile: profile)
        let origin: Int64 = 100_000
        try writer.start(at: CMTime(value: origin, timescale: 1))
        for frame in 0..<(seconds * 30) {
            let video = try splitterVideo(frame: frame, origin: origin)
            let audio = try splitterAudio(frame: frame, origin: origin)
            for (sample, isVideo) in [(video, true), (audio, false)] {
                let deadline = ContinuousClock.now + .seconds(5)
                while try !writer.append(sample, isVideo: isVideo) {
                    guard ContinuousClock.now < deadline else { throw SplitterFixtureError.timedOut }
                    try await Task.sleep(for: .milliseconds(1))
                }
            }
        }
        return try await writer.finish()
    }

    private func decodedFrames(_ url: URL) async throws -> Int64 {
        let asset = AVURLAsset(url: url)
        let tracks = try await asset.loadTracks(withMediaType: .video)
        let track = try XCTUnwrap(tracks.first)
        let reader = try AVAssetReader(asset: asset)
        let output = AVAssetReaderTrackOutput(track: track, outputSettings: [
            kCVPixelBufferPixelFormatTypeKey as String: kCVPixelFormatType_420YpCbCr8BiPlanarVideoRange])
        reader.add(output)
        XCTAssertTrue(reader.startReading())
        var count: Int64 = 0
        while let sample = output.copyNextSampleBuffer() { if sample.imageBuffer != nil { count += 1 } }
        XCTAssertEqual(reader.status, .completed, String(describing: reader.error))
        return count
    }

    private func splitterVideo(frame: Int, origin: Int64) throws -> CMSampleBuffer {
        var pixel: CVPixelBuffer?
        XCTAssertEqual(CVPixelBufferCreate(kCFAllocatorDefault, profile.width, profile.height,
            kCVPixelFormatType_420YpCbCr8BiPlanarVideoRange,
            [kCVPixelBufferIOSurfacePropertiesKey as String: [:]] as CFDictionary, &pixel), kCVReturnSuccess)
        let buffer = try XCTUnwrap(pixel)
        CVPixelBufferLockBaseAddress(buffer, [])
        for plane in 0..<CVPixelBufferGetPlaneCount(buffer) {
            memset(CVPixelBufferGetBaseAddressOfPlane(buffer, plane), plane == 0 ? Int32(32 + frame % 180) : 128,
                   CVPixelBufferGetBytesPerRowOfPlane(buffer, plane) * CVPixelBufferGetHeightOfPlane(buffer, plane))
        }
        CVPixelBufferUnlockBaseAddress(buffer, [])
        var format: CMVideoFormatDescription?
        XCTAssertEqual(CMVideoFormatDescriptionCreateForImageBuffer(allocator: kCFAllocatorDefault,
                                                                   imageBuffer: buffer, formatDescriptionOut: &format), noErr)
        var timing = CMSampleTimingInfo(duration: CMTime(value: 1, timescale: 30),
            presentationTimeStamp: CMTime(value: origin * 30 + Int64(frame), timescale: 30), decodeTimeStamp: .invalid)
        var sample: CMSampleBuffer?
        XCTAssertEqual(CMSampleBufferCreateReadyWithImageBuffer(allocator: kCFAllocatorDefault,
            imageBuffer: buffer, formatDescription: try XCTUnwrap(format), sampleTiming: &timing,
            sampleBufferOut: &sample), noErr)
        return try XCTUnwrap(sample)
    }

    private func splitterAudio(frame: Int, origin: Int64) throws -> CMSampleBuffer {
        let count = 1600
        var description = AudioStreamBasicDescription(mSampleRate: 48_000, mFormatID: kAudioFormatLinearPCM,
            mFormatFlags: kAudioFormatFlagIsSignedInteger | kAudioFormatFlagIsPacked, mBytesPerPacket: 2,
            mFramesPerPacket: 1, mBytesPerFrame: 2, mChannelsPerFrame: 1, mBitsPerChannel: 16, mReserved: 0)
        var format: CMAudioFormatDescription?
        XCTAssertEqual(CMAudioFormatDescriptionCreate(allocator: kCFAllocatorDefault, asbd: &description,
            layoutSize: 0, layout: nil, magicCookieSize: 0, magicCookie: nil, extensions: nil,
            formatDescriptionOut: &format), noErr)
        var block: CMBlockBuffer?
        XCTAssertEqual(CMBlockBufferCreateWithMemoryBlock(allocator: kCFAllocatorDefault, memoryBlock: nil,
            blockLength: count * 2, blockAllocator: kCFAllocatorDefault, customBlockSource: nil,
            offsetToData: 0, dataLength: count * 2, flags: 0, blockBufferOut: &block), kCMBlockBufferNoErr)
        let data = try XCTUnwrap(block)
        XCTAssertEqual(CMBlockBufferFillDataBytes(with: 0, blockBuffer: data, offsetIntoDestination: 0,
                                               dataLength: count * 2), kCMBlockBufferNoErr)
        var timing = CMSampleTimingInfo(duration: CMTime(value: 1, timescale: 48_000),
            presentationTimeStamp: CMTime(value: origin * 48_000 + Int64(frame * count), timescale: 48_000),
            decodeTimeStamp: .invalid)
        var sampleSize = 2
        var sample: CMSampleBuffer?
        XCTAssertEqual(CMSampleBufferCreateReady(allocator: kCFAllocatorDefault, dataBuffer: data,
            formatDescription: try XCTUnwrap(format), sampleCount: count, sampleTimingEntryCount: 1,
            sampleTimingArray: &timing, sampleSizeEntryCount: 1, sampleSizeArray: &sampleSize,
            sampleBufferOut: &sample), noErr)
        return try XCTUnwrap(sample)
    }
}

private enum SplitterFixtureError: Error { case timedOut }
