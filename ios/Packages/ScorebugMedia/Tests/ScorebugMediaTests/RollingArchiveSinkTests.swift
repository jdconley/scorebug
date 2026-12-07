@preconcurrency import AVFoundation
import XCTest
@testable import ScorebugMedia

final class RollingArchiveSinkTests: XCTestCase {
    func testRollSwitchesAtTheNextVideoSample() async throws {
        let old = FakeSink("old"), new = FakeSink("new")
        let sink = RollingArchiveSink(first: old)
        try sink.start(at: .zero)
        try append(sink, "a0", "v0", "a1")
        let rolled = try await startRoll(sink, to: new)
        try append(sink, "a2", "v3", "a3")
        _ = try await rolled.value
        XCTAssertEqual(old.appended, ["a0", "v0", "a1", "a2"])
        XCTAssertEqual(new.started, CMTime(value: 3, timescale: 30))
        XCTAssertEqual(new.appended, ["v3", "a3"])
        XCTAssertEqual(old.started, .zero)
    }

    func testRollReturnsTheFinishedArchiveOfTheOldFile() async throws {
        let old = FakeSink("old"), new = FakeSink("new")
        let sink = RollingArchiveSink(first: old)
        try sink.start(at: .zero)
        try append(sink, "a0", "v0")
        let rolled = try await startRoll(sink, to: new)
        try append(sink, "v1", "a1")
        let archive = try await rolled.value
        XCTAssertEqual(archive.directory.lastPathComponent, "old")
        XCTAssertEqual(old.finishCount, 1)
        XCTAssertEqual(new.finishCount, 0)
    }

    func testFinishAfterRollFinishesOnlyTheNewFile() async throws {
        let old = FakeSink("old"), new = FakeSink("new")
        let sink = RollingArchiveSink(first: old)
        try sink.start(at: .zero)
        try append(sink, "a0", "v0")
        let rolled = try await startRoll(sink, to: new)
        try append(sink, "v1", "a1")
        _ = try await rolled.value
        try append(sink, "v2", "a2")
        let archive = try await sink.finish()
        XCTAssertEqual(archive.directory.lastPathComponent, "new")
        XCTAssertEqual(old.finishCount, 1)
        XCTAssertEqual(new.finishCount, 1)
        XCTAssertEqual(new.appended, ["v1", "a1", "v2", "a2"])
    }

    func testSecondRollWhilePendingIsRefused() async throws {
        let old = FakeSink("old"), new = FakeSink("new"), third = FakeSink("third")
        let sink = RollingArchiveSink(first: old)
        try sink.start(at: .zero)
        try append(sink, "a0", "v0")
        let rolled = try await startRoll(sink, to: new)
        do {
            _ = try await sink.roll(to: third)
            XCTFail("a second roll must be refused")
        } catch {
            XCTAssertEqual(error as? RecordingSessionError, .invalidState)
        }
        try append(sink, "v1", "a1")
        _ = try await rolled.value
        XCTAssertNil(third.started)
        XCTAssertEqual(third.cancelCount, 0)
    }

    /// Audio and video arrive on their own schedules: audio captured before the switch can be
    /// delivered after the first frame of the new file. It belongs to the old file, and the old
    /// file closes only once audio from after the switch shows up.
    func testAudioCapturedBeforeTheSwitchStaysWithTheOldFile() async throws {
        let old = FakeSink("old"), new = FakeSink("new")
        let sink = RollingArchiveSink(first: old)
        try sink.start(at: .zero)
        try append(sink, "a0", "v0", "a1", "v1")
        let rolled = try await startRoll(sink, to: new)
        try append(sink, "v3", "a2", "v4")
        XCTAssertEqual(old.finishCount, 0, "the old file waits for its trailing audio")
        try append(sink, "a3", "a4")
        _ = try await rolled.value
        XCTAssertEqual(old.appended, ["a0", "v0", "a1", "v1", "a2"])
        XCTAssertEqual(new.appended, ["v3", "v4", "a3", "a4"])
    }

    func testOldFileClosesWithoutTrailingAudioAfterASecond() async throws {
        let old = FakeSink("old"), new = FakeSink("new")
        let sink = RollingArchiveSink(first: old)
        try sink.start(at: .zero)
        try append(sink, "a0", "v0")
        let rolled = try await startRoll(sink, to: new)
        try append(sink, "v1", "v20")
        XCTAssertEqual(old.finishCount, 0)
        try append(sink, "v31")
        _ = try await rolled.value
        XCTAssertEqual(old.finishCount, 1)
        // Audio from before the new file's start can no longer go anywhere; it is not an error.
        try append(sink, "a0", "a32")
        XCTAssertEqual(new.appended, ["v1", "v20", "v31", "a32"])
    }

    func testBackpressureOnTheSwitchingFrameRetriesIntoTheNewFile() async throws {
        let old = FakeSink("old"), new = FakeSink("new")
        new.refusals = 1
        let sink = RollingArchiveSink(first: old)
        try sink.start(at: .zero)
        try append(sink, "a0", "v0")
        let rolled = try await startRoll(sink, to: new)
        let first = try sample("v1")
        XCTAssertFalse(try sink.append(first))
        XCTAssertTrue(try sink.append(first))
        try append(sink, "a1")
        _ = try await rolled.value
        XCTAssertEqual(new.startCount, 1)
        XCTAssertEqual(new.appended, ["v1", "a1"])
        XCTAssertEqual(old.appended, ["a0", "v0"])
    }

    func testAFailedStartKeepsRecordingIntoTheOldFile() async throws {
        let old = FakeSink("old"), new = FakeSink("new")
        new.startError = ArchiveWriterError.encodingFailed
        let sink = RollingArchiveSink(first: old)
        try sink.start(at: .zero)
        try append(sink, "a0", "v0")
        let rolled = try await startRoll(sink, to: new)
        try append(sink, "v1", "a1")
        do {
            _ = try await rolled.value
            XCTFail("the roll must report the new file's failure")
        } catch RollingArchiveError.nextFailedToStart(let underlying) {
            XCTAssertEqual(underlying as? ArchiveWriterError, .encodingFailed)
        }
        XCTAssertEqual(old.appended, ["a0", "v0", "v1", "a1"])
        XCTAssertEqual(new.cancelCount, 1)
        XCTAssertEqual(old.finishCount, 0)
    }

    /// The switch happened, then the old file failed to close: the roll says so, distinctly from a
    /// start failure, and the new file keeps recording.
    func testAnOldFileThatFailsToFinishLeavesTheNewFileRecording() async throws {
        let old = FakeSink("old"), new = FakeSink("new")
        old.finishError = ArchiveWriterError.encodingFailed
        let sink = RollingArchiveSink(first: old)
        try sink.start(at: .zero)
        try append(sink, "a0", "v0")
        let rolled = try await startRoll(sink, to: new)
        try append(sink, "v1", "a1")
        do {
            _ = try await rolled.value
            XCTFail("the roll must report the old file's failure")
        } catch RollingArchiveError.previousFileFailed(let underlying) {
            XCTAssertEqual(underlying as? ArchiveWriterError, .encodingFailed)
        }
        try append(sink, "v2", "a2")
        XCTAssertEqual(new.appended, ["v1", "a1", "v2", "a2"])
        XCTAssertEqual(new.cancelCount, 0)
        let archive = try await sink.finish()
        XCTAssertEqual(archive.directory.lastPathComponent, "new")
    }

    func testAnOldFileThatFailsDuringItsTrailingAudioLeavesTheNewFileRecording() async throws {
        let old = FakeSink("old"), new = FakeSink("new")
        let sink = RollingArchiveSink(first: old)
        try sink.start(at: .zero)
        try append(sink, "a0", "v0", "a1")
        let rolled = try await startRoll(sink, to: new)
        try append(sink, "v3")
        old.appendError = ArchiveWriterError.encodingFailed
        try append(sink, "a2")
        do {
            _ = try await rolled.value
            XCTFail("the roll must report the old file's failure")
        } catch RollingArchiveError.previousFileFailed(let underlying) {
            XCTAssertEqual(underlying as? ArchiveWriterError, .encodingFailed)
        }
        try append(sink, "a3", "v4")
        XCTAssertEqual(new.appended, ["v3", "a3", "v4"])
        XCTAssertEqual(new.cancelCount, 0)
        XCTAssertEqual(old.cancelCount, 1)
    }

    func testCancelCancelsThePendingNextAndTheCurrent() async throws {
        let old = FakeSink("old"), new = FakeSink("new")
        let sink = RollingArchiveSink(first: old)
        try sink.start(at: .zero)
        try append(sink, "a0", "v0")
        let rolled = try await startRoll(sink, to: new)
        sink.cancel()
        do {
            _ = try await rolled.value
            XCTFail("a cancelled roll must throw")
        } catch {
            XCTAssertEqual(error as? RecordingSessionError, .cancelled)
        }
        XCTAssertEqual(old.cancelCount, 1)
        XCTAssertEqual(new.cancelCount, 1)
        XCTAssertNil(new.started)
    }

    func testRealWritersProduceTwoPlayableFiles() async throws {
        let root = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: root) }
        let profile = ArchiveProfile(width: 320, height: 240, videoBitRate: 200_000, segmentDuration: 1)
        let first = try SegmentedArchiveWriter(directory: root.appendingPathComponent("first"), profile: profile)
        let second = try SegmentedArchiveWriter(directory: root.appendingPathComponent("second"), profile: profile)
        let sink = RollingArchiveSink(first: SegmentedArchiveSink(writer: first))
        let origin: Int64 = 100_000 * 30
        try sink.start(at: CMTime(value: origin, timescale: 30))
        try await appendGenerated(to: sink, frames: 0..<60, origin: origin)
        let rolled = try await startRoll(sink, to: SegmentedArchiveSink(writer: second))
        try await appendGenerated(to: sink, frames: 60..<120, origin: origin)
        let old = try await rolled.value
        let new = try await sink.finish()

        let oldIndex = try ArchiveSegmentStore.index(directory: old.directory)
        let newIndex = try ArchiveSegmentStore.index(directory: new.directory)
        XCTAssertEqual(old.directory.lastPathComponent, "first")
        XCTAssertEqual(new.directory.lastPathComponent, "second")
        let oldMirror = try XCTUnwrap(oldIndex.mirror)
        let newMirror = try XCTUnwrap(newIndex.mirror)
        XCTAssertEqual(old.duration + new.duration, 4, accuracy: 0.1)
        let oldCount = try await MediaSampleCount.read(oldMirror)
        let newCount = try await MediaSampleCount.read(newMirror)
        XCTAssertEqual(oldCount.videoFrames + newCount.videoFrames, 120, "no frame lost or duplicated")
        XCTAssertEqual(oldCount.videoFrames, 60)
        XCTAssertEqual(oldCount.duration + newCount.duration, 4, accuracy: 0.1)
    }

    // MARK: - Helpers

    private func startRoll(_ sink: RollingArchiveSink, to next: any RecordingArchiveSink) async throws
        -> Task<RecoveredArchive, Error> {
        let task = Task { try await sink.roll(to: next) }
        let deadline = ContinuousClock.now + .seconds(5)
        while !sink.isRolling {
            guard ContinuousClock.now < deadline else { throw RollingFixtureError.timedOut }
            await Task.yield()
        }
        return task
    }

    private func append(_ sink: RollingArchiveSink, _ labels: String...) throws {
        for label in labels { XCTAssertTrue(try sink.append(sample(label)), label) }
    }

    private func appendGenerated(to sink: RollingArchiveSink, frames: Range<Int>, origin: Int64) async throws {
        for frame in frames {
            let video = try testVideoSample(Int(origin) + frame, rate: 30)
            let audio = try rollingAudioSample(Int(origin) + frame)
            for sample in [video, audio] {
                let deadline = ContinuousClock.now + .seconds(5)
                while try !sink.append(sample) {
                    guard ContinuousClock.now < deadline else { throw RollingFixtureError.timedOut }
                    try await Task.sleep(for: .milliseconds(1))
                }
            }
        }
    }
}

private enum RollingFixtureError: Error { case timedOut }

/// "v3" is a video frame at 3/30 s; "a3" is 1600 audio samples starting there.
private func sample(_ label: String) throws -> CapturedMediaSample {
    let index = try XCTUnwrap(Int(label.dropFirst()))
    return label.hasPrefix("v") ? try testVideoSample(index, rate: 30) : try rollingAudioSample(index)
}

private func label(_ sample: CapturedMediaSample) -> String {
    let frame = Int((sample.sampleBuffer.presentationTimeStamp.seconds * 30).rounded())
    return (sample.kind == .video ? "v" : "a") + String(frame)
}

private func rollingAudioSample(_ index: Int) throws -> CapturedMediaSample {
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
        offsetToData: 0, dataLength: count * 2, flags: 0, blockBufferOut: &block), noErr)
    let data = try XCTUnwrap(block)
    XCTAssertEqual(CMBlockBufferFillDataBytes(with: 0, blockBuffer: data, offsetIntoDestination: 0,
                                           dataLength: count * 2), noErr)
    var timing = CMSampleTimingInfo(duration: CMTime(value: 1, timescale: 48_000),
        presentationTimeStamp: CMTime(value: Int64(index) * 1600, timescale: 48_000), decodeTimeStamp: .invalid)
    var sampleSize = 2
    var sample: CMSampleBuffer?
    XCTAssertEqual(CMSampleBufferCreateReady(allocator: kCFAllocatorDefault, dataBuffer: data,
        formatDescription: try XCTUnwrap(format), sampleCount: count, sampleTimingEntryCount: 1,
        sampleTimingArray: &timing, sampleSizeEntryCount: 1, sampleSizeArray: &sampleSize,
        sampleBufferOut: &sample), noErr)
    return try CapturedMediaSample(sampleBuffer: XCTUnwrap(sample), kind: .audio)
}

/// Records what the rolling sink asked of it.
private final class FakeSink: RecordingArchiveSink, @unchecked Sendable {
    let name: String
    private let lock = NSLock()
    private var _started: CMTime?
    private var _startCount = 0
    private var _appended: [String] = []
    private var _finishCount = 0
    private var _cancelCount = 0
    private var _refusals = 0
    private var _startError: Error?
    private var _appendError: Error?
    private var _finishError: Error?

    init(_ name: String) { self.name = name }

    var started: CMTime? { lock.withLock { _started } }
    var startCount: Int { lock.withLock { _startCount } }
    var appended: [String] { lock.withLock { _appended } }
    var finishCount: Int { lock.withLock { _finishCount } }
    var cancelCount: Int { lock.withLock { _cancelCount } }
    var refusals: Int {
        get { lock.withLock { _refusals } }
        set { lock.withLock { _refusals = newValue } }
    }
    var startError: Error? {
        get { lock.withLock { _startError } }
        set { lock.withLock { _startError = newValue } }
    }

    var appendError: Error? {
        get { lock.withLock { _appendError } }
        set { lock.withLock { _appendError = newValue } }
    }
    var finishError: Error? {
        get { lock.withLock { _finishError } }
        set { lock.withLock { _finishError = newValue } }
    }

    func start(at timestamp: CMTime) throws {
        try lock.withLock {
            _startCount += 1
            if let _startError { throw _startError }
            _started = timestamp
        }
    }

    func append(_ sample: CapturedMediaSample) throws -> Bool {
        try lock.withLock {
            if let _appendError { throw _appendError }
            if _refusals > 0 { _refusals -= 1; return false }
            _appended.append(label(sample))
            return true
        }
    }

    func finish() async throws -> RecoveredArchive {
        try lock.withLock {
            _finishCount += 1
            if let _finishError { throw _finishError }
        }
        return RecoveredArchive(directory: URL(fileURLWithPath: "/fake").appendingPathComponent(name),
                                profile: ArchiveProfile(), segments: [])
    }

    func cancel() { lock.withLock { _cancelCount += 1 } }
}
