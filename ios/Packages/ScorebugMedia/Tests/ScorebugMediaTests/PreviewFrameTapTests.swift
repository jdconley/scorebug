import AVFoundation
import CoreMedia
import ImageIO
import XCTest
@testable import ScorebugMedia

final class PreviewFrameTapTests: XCTestCase {
    private final class Clock: @unchecked Sendable {
        private let lock = NSLock()
        private var offset = Duration.zero
        private let start = ContinuousClock.now
        var now: ContinuousClock.Instant { lock.withLock { start + offset } }
        func advance(_ by: Duration) { lock.withLock { offset += by } }
    }

    private final class Frames: @unchecked Sendable {
        private let lock = NSLock()
        private var all: [Data] = []
        func add(_ data: Data) { lock.withLock { all.append(data) } }
        var value: [Data] { lock.withLock { all } }
    }

    private func makeTap(_ clock: Clock, frames: Frames) -> PreviewFrameTap {
        let tap = PreviewFrameTap(clock: { clock.now })
        tap.onFrame = { frames.add($0) }
        return tap
    }

    /// Waits for the tap's queue to give back its busy slot, so the next offer is not a drop.
    private func waitForFrames(_ frames: Frames, _ count: Int) async {
        for _ in 0..<500 where frames.value.count < count { try? await Task.sleep(for: .milliseconds(10)) }
        try? await Task.sleep(for: .milliseconds(20))
    }

    func testOffByDefaultMakesNoFrames() async throws {
        let clock = Clock(), frames = Frames()
        let tap = makeTap(clock, frames: frames)
        XCTAssertNil(tap.fps)
        let sample = try videoSample()
        for _ in 0..<10 { clock.advance(.seconds(1)); tap.offer(sample) }
        try? await Task.sleep(for: .milliseconds(200))
        XCTAssertTrue(frames.value.isEmpty)
    }

    func testEmitsAtMostOneFramePerInterval() async throws {
        let clock = Clock(), frames = Frames()
        let tap = makeTap(clock, frames: frames)
        tap.fps = 2
        let sample = try videoSample()
        tap.offer(sample)
        await waitForFrames(frames, 1)
        clock.advance(.milliseconds(100))
        tap.offer(sample)
        try? await Task.sleep(for: .milliseconds(100))
        XCTAssertEqual(frames.value.count, 1, "100 ms is inside the 500 ms interval")
        clock.advance(.milliseconds(500))
        tap.offer(sample)
        await waitForFrames(frames, 2)
        XCTAssertEqual(frames.value.count, 2)
    }

    func testTurningItOffStopsFrames() async throws {
        let clock = Clock(), frames = Frames()
        let tap = makeTap(clock, frames: frames)
        tap.fps = 1
        let sample = try videoSample()
        tap.offer(sample)
        await waitForFrames(frames, 1)
        tap.fps = nil
        clock.advance(.seconds(5))
        tap.offer(sample)
        try? await Task.sleep(for: .milliseconds(100))
        XCTAssertEqual(frames.value.count, 1)
    }

    func testFrameIsASmallJPEGAtWidth480() async throws {
        let clock = Clock(), frames = Frames()
        let tap = makeTap(clock, frames: frames)
        tap.fps = 1
        tap.offer(try videoSample())
        await waitForFrames(frames, 1)
        let jpeg = try XCTUnwrap(frames.value.first)
        XCTAssertEqual(Array(jpeg.prefix(2)), [0xFF, 0xD8])
        XCTAssertLessThanOrEqual(jpeg.count, 60_000)
        let source = try XCTUnwrap(CGImageSourceCreateWithData(jpeg as CFData, nil))
        let image = try XCTUnwrap(CGImageSourceCreateImageAtIndex(source, 0, nil))
        XCTAssertEqual(image.width, 480)
        XCTAssertEqual(image.height, 270)
    }

    func testAudioIsIgnored() async throws {
        let clock = Clock(), frames = Frames()
        let tap = makeTap(clock, frames: frames)
        tap.fps = 2
        tap.offer(try audioSample())
        try? await Task.sleep(for: .milliseconds(100))
        XCTAssertTrue(frames.value.isEmpty)
    }

    func testSamplesWhileEncodingAreDropped() async throws {
        let clock = Clock(), frames = Frames()
        let tap = PreviewFrameTap(clock: { clock.now })
        let gate = DispatchSemaphore(value: 0)
        // Holds the encode queue busy: onFrame runs on it, after the encode.
        tap.onFrame = { frames.add($0); gate.wait() }
        tap.fps = 2
        let sample = try videoSample()
        tap.offer(sample)
        await waitForFrames(frames, 1)
        // The queue is inside onFrame, so it is busy: every offer is dropped, however late.
        for _ in 0..<5 { clock.advance(.seconds(10)); tap.offer(sample) }
        gate.signal()
        try? await Task.sleep(for: .milliseconds(200))
        XCTAssertEqual(frames.value.count, 1)
        // Idle again: the next one gets through.
        clock.advance(.seconds(10))
        tap.offer(sample)
        await waitForFrames(frames, 2)
        gate.signal()
        XCTAssertEqual(frames.value.count, 2)
    }

    private func videoSample() throws -> CapturedMediaSample {
        var pixel: CVPixelBuffer?
        XCTAssertEqual(CVPixelBufferCreate(kCFAllocatorDefault, 1920, 1080, kCVPixelFormatType_32BGRA,
            [kCVPixelBufferIOSurfacePropertiesKey as String: [:]] as CFDictionary, &pixel), kCVReturnSuccess)
        let buffer = try XCTUnwrap(pixel)
        CVPixelBufferLockBaseAddress(buffer, [])
        memset(CVPixelBufferGetBaseAddress(buffer), 0x60, CVPixelBufferGetBytesPerRow(buffer) * CVPixelBufferGetHeight(buffer))
        CVPixelBufferUnlockBaseAddress(buffer, [])
        var format: CMVideoFormatDescription?
        XCTAssertEqual(CMVideoFormatDescriptionCreateForImageBuffer(allocator: kCFAllocatorDefault,
            imageBuffer: buffer, formatDescriptionOut: &format), noErr)
        var timing = CMSampleTimingInfo(duration: CMTime(value: 1, timescale: 30),
            presentationTimeStamp: .zero, decodeTimeStamp: .invalid)
        var sample: CMSampleBuffer?
        XCTAssertEqual(CMSampleBufferCreateReadyWithImageBuffer(allocator: kCFAllocatorDefault, imageBuffer: buffer,
            formatDescription: try XCTUnwrap(format), sampleTiming: &timing, sampleBufferOut: &sample), noErr)
        return try CapturedMediaSample(sampleBuffer: XCTUnwrap(sample), kind: .video)
    }

    private func audioSample() throws -> CapturedMediaSample {
        var description = AudioStreamBasicDescription(mSampleRate: 48_000, mFormatID: kAudioFormatLinearPCM,
            mFormatFlags: kAudioFormatFlagIsSignedInteger | kAudioFormatFlagIsPacked, mBytesPerPacket: 2,
            mFramesPerPacket: 1, mBytesPerFrame: 2, mChannelsPerFrame: 1, mBitsPerChannel: 16, mReserved: 0)
        var format: CMAudioFormatDescription?
        XCTAssertEqual(CMAudioFormatDescriptionCreate(allocator: kCFAllocatorDefault, asbd: &description,
            layoutSize: 0, layout: nil, magicCookieSize: 0, magicCookie: nil, extensions: nil,
            formatDescriptionOut: &format), noErr)
        var block: CMBlockBuffer?
        XCTAssertEqual(CMBlockBufferCreateWithMemoryBlock(allocator: kCFAllocatorDefault, memoryBlock: nil,
            blockLength: 2, blockAllocator: kCFAllocatorDefault, customBlockSource: nil,
            offsetToData: 0, dataLength: 2, flags: 0, blockBufferOut: &block), noErr)
        var timing = CMSampleTimingInfo(duration: CMTime(value: 1, timescale: 48_000),
            presentationTimeStamp: .zero, decodeTimeStamp: .invalid)
        var size = 2
        var sample: CMSampleBuffer?
        XCTAssertEqual(CMSampleBufferCreateReady(allocator: kCFAllocatorDefault, dataBuffer: block,
            formatDescription: try XCTUnwrap(format), sampleCount: 1, sampleTimingEntryCount: 1,
            sampleTimingArray: &timing, sampleSizeEntryCount: 1, sampleSizeArray: &size,
            sampleBufferOut: &sample), noErr)
        return try CapturedMediaSample(sampleBuffer: XCTUnwrap(sample), kind: .audio)
    }
}
