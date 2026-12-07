@preconcurrency import AVFoundation
import Foundation

/// One recording sink that can close its file and continue into a new one while capture keeps
/// running, so the camera, the publisher and the publishing tap never stop between matches.
///
/// `roll(to:)` asks for a switch; the switch happens inside `append`, at the next video sample:
/// the new sink starts at that sample's timestamp and takes it and every later video sample.
/// Audio delivered before that frame stays with the old sink. Audio delivered after it goes by
/// timestamp, because capture delivers audio late: audio captured before the switch still goes
/// to the old sink, and the first audio from at or after the switch closes the old sink. If no
/// such audio arrives, a video sample `audioGrace` past the switch closes it. Audio from before
/// the switch that arrives once the old sink has closed is dropped: it belongs to neither file.
///
/// The old sink finishes on a detached task, so `append` stays prompt; `roll` resolves with its
/// archive. If the new sink fails to start, the roll throws `RollingArchiveError.nextFailedToStart`
/// and recording carries on in the old sink. If the old sink fails after the switch (while it
/// collects its trailing audio, or as it finishes), the roll throws
/// `RollingArchiveError.previousFileFailed` and the new sink, now recording, is unaffected.
/// Cancelling the waiter of `roll` does not cancel the roll.
///
/// Threading: `start`, `append` and `finish` come from the recording session's single worker;
/// `roll` and `cancel` may come from any thread at any time. One lock guards the routing state;
/// sink calls and continuation resumes happen outside it.
/// Why a roll failed, and so which file is recording now.
public enum RollingArchiveError: Error {
    /// The next sink never started: recording carries on in the old one.
    case nextFailedToStart(any Error)
    /// The switch happened, then the old file failed to close: the next sink is recording, and the
    /// old file holds what it got up to the failure.
    case previousFileFailed(any Error)
}

public final class RollingArchiveSink: RecordingArchiveSink, @unchecked Sendable {
    /// How long past the switch the old sink waits for its trailing audio.
    static let audioGrace = CMTime(value: 1, timescale: 1)

    private struct Pending: Sendable {
        let next: any RecordingArchiveSink
        let continuation: CheckedContinuation<RecoveredArchive, Error>
    }

    /// The old sink after the switch, still taking audio captured before `switchedAt`.
    private struct Closing: Sendable {
        let generation: Int
        let sink: any RecordingArchiveSink
        let continuation: CheckedContinuation<RecoveredArchive, Error>
        let switchedAt: CMTime
    }

    private enum Route {
        case sink(any RecordingArchiveSink)
        case closing(any RecordingArchiveSink, generation: Int)
        case drop
    }

    private let lock = NSLock()
    private var current: any RecordingArchiveSink
    private var pending: Pending?
    private var closing: Closing?
    /// Audio before the current sink's start, once its predecessor has closed, has nowhere to go.
    private var audioFloor: CMTime?
    private var generation = 0
    private var ended = false

    public init(first: any RecordingArchiveSink) { current = first }

    /// True from a `roll` call until the old sink stops taking samples.
    var isRolling: Bool { lock.withLock { pending != nil || closing != nil } }

    /// Closes the current file at the next video sample and continues into `next`, which must be
    /// unstarted. Returns the finished archive of the file it closed. Throws
    /// `RecordingSessionError.invalidState` while another roll is still in progress or after
    /// `finish`/`cancel`, and `.cancelled` if `finish` or `cancel` comes before the switch: in
    /// those cases, and `RollingArchiveError.nextFailedToStart`, the old sink is still recording.
    /// Only `RollingArchiveError.previousFileFailed` means the switch happened.
    public func roll(to next: any RecordingArchiveSink) async throws -> RecoveredArchive {
        try await withCheckedThrowingContinuation { (continuation: CheckedContinuation<RecoveredArchive, Error>) in
            let accepted = lock.withLock {
                guard !ended, pending == nil, closing == nil else { return false }
                pending = Pending(next: next, continuation: continuation)
                return true
            }
            if !accepted { continuation.resume(throwing: RecordingSessionError.invalidState) }
        }
    }

    public func start(at timestamp: CMTime) throws {
        try lock.withLock { current }.start(at: timestamp)
    }

    public func append(_ sample: CapturedMediaSample) throws -> Bool {
        let timestamp = sample.sampleBuffer.presentationTimeStamp
        var closed: Closing?
        var failedRoll: (CheckedContinuation<RecoveredArchive, Error>, Error)?
        let route: Route = try lock.withLock {
            guard !ended else { throw RecordingSessionError.invalidState }
            if sample.kind == .video {
                if let roll = pending {
                    pending = nil
                    do {
                        try roll.next.start(at: timestamp)
                        generation += 1
                        closing = Closing(generation: generation, sink: current,
                                          continuation: roll.continuation, switchedAt: timestamp)
                        current = roll.next
                        audioFloor = timestamp
                    } catch {
                        roll.next.cancel()
                        failedRoll = (roll.continuation, RollingArchiveError.nextFailedToStart(error))
                    }
                } else if let previous = closing, timestamp >= previous.switchedAt + Self.audioGrace {
                    closing = nil
                    closed = previous
                }
                return .sink(current)
            }
            if let previous = closing {
                if timestamp < previous.switchedAt { return .closing(previous.sink, generation: previous.generation) }
                closing = nil
                closed = previous
                return .sink(current)
            }
            if let audioFloor, timestamp < audioFloor { return .drop }
            return .sink(current)
        }
        if let (continuation, error) = failedRoll { continuation.resume(throwing: error) }
        if let closed { finishInBackground(closed) }
        switch route {
        case .drop:
            return true
        case .sink(let sink):
            return try sink.append(sample)
        case .closing(let old, let generation):
            do {
                return try old.append(sample)
            } catch {
                // The old file failing must not stop the new one: fail the roll, drop the sample.
                let failed: Closing? = lock.withLock {
                    guard let previous = closing, previous.generation == generation else { return nil }
                    closing = nil
                    return previous
                }
                if let failed {
                    failed.sink.cancel()
                    failed.continuation.resume(throwing: RollingArchiveError.previousFileFailed(error))
                }
                return true
            }
        }
    }

    /// Finishes the current file. A roll still waiting for its switch throws `.cancelled`; an old
    /// file still collecting trailing audio finishes as it is.
    public func finish() async throws -> RecoveredArchive {
        let (sink, roll, old) = try lock.withLock {
            guard !ended else { throw RecordingSessionError.invalidState }
            return endLocked()
        }
        if let roll {
            roll.next.cancel()
            roll.continuation.resume(throwing: RecordingSessionError.cancelled)
        }
        if let old { finishInBackground(old) }
        return try await sink.finish()
    }

    /// Cancels a pending next sink and the current one. An old file still collecting trailing
    /// audio is complete up to the switch, so it finishes rather than being thrown away.
    public func cancel() {
        let (sink, roll, old) = lock.withLock { endLocked() }
        if let roll {
            roll.next.cancel()
            roll.continuation.resume(throwing: RecordingSessionError.cancelled)
        }
        if let old { finishInBackground(old) }
        sink.cancel()
    }

    private func endLocked() -> (any RecordingArchiveSink, Pending?, Closing?) {
        ended = true
        defer { pending = nil; closing = nil }
        return (current, pending, closing)
    }

    private func finishInBackground(_ old: Closing) {
        Task.detached {
            do { old.continuation.resume(returning: try await old.sink.finish()) }
            catch { old.continuation.resume(throwing: RollingArchiveError.previousFileFailed(error)) }
        }
    }
}
