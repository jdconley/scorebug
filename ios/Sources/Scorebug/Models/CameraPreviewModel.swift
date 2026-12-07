import Combine
import Foundation
import ScorebugCore
#if canImport(UIKit)
import UIKit
typealias PreviewImage = UIImage
#else
import AppKit
typealias PreviewImage = NSImage
#endif

/// The camera phone's latest preview frame, for a scoring phone: polls the team's frame route a few times
/// a second while someone is looking, and hands each new frame to the Watch relay.
/// Frames are small, so they are decoded on the main actor.
@MainActor final class CameraPreviewModel: ObservableObject {
    enum State: Equatable { case waiting, showing, noCamera }

    @Published private(set) var image: PreviewImage?
    /// The frame as the server sent it, for the Watch relay.
    private(set) var jpeg: Data?
    @Published private(set) var capturedAt: Date?
    @Published private(set) var state: State = .waiting
    /// Called once per new frame (by its tag) with the JPEG and when it was captured.
    var onFrame: ((Data, Date) -> Void)?

    /// How long without a frame (or without an answer) before the camera counts as gone.
    private static let gone: TimeInterval = 3
    private static let unreachable: TimeInterval = 5
    private static let stale: TimeInterval = 5

    private let access: TeamAccess
    private let fps: Int
    private let client: (TeamAccess) -> MatchHTTPClient.TeamClient
    private let now: () -> Date
    private let sleep: (Duration) async throws -> Void
    private var tag: String?
    private var noFrameSince: Date?
    private var failingSince: Date?

    init(access: TeamAccess, fps: Int, client: @escaping (TeamAccess) -> MatchHTTPClient.TeamClient,
         now: @escaping () -> Date = Date.init, sleep: @escaping (Duration) async throws -> Void = { try await Task.sleep(for: $0) }) {
        self.access = access
        self.fps = max(1, fps)
        self.client = client
        self.now = now
        self.sleep = sleep
    }

    /// Polls every `1/fps` seconds until cancelled. Errors back off (doubling, up to 8 s) until an
    /// answer comes; while the camera is gone and still sending nothing, it polls every 2 s.
    func run() async {
        let interval = Duration.seconds(1) / fps
        let team = client(access)
        var failures = 0
        while !Task.isCancelled {
            let answer = await poll(team)
            guard !Task.isCancelled else { return }
            failures = answer == nil ? failures + 1 : 0
            let wait: Duration
            if failures > 0 {
                wait = min(interval * Int(pow(2, Double(min(failures, 6)))), Self.longestBackoff)
            } else if answer == .some(.none), state == .noCamera {
                wait = max(interval, Self.idleInterval)
            } else {
                wait = interval
            }
            do { try await sleep(wait) } catch { return }
        }
    }

    private static let longestBackoff = Duration.seconds(8)
    private static let idleInterval = Duration.seconds(2)

    /// What the server answered, or nil when the request failed.
    private func poll(_ team: MatchHTTPClient.TeamClient) async -> FrameFetch? {
        let result: FrameFetch
        do {
            result = try await team.frame(fps: fps, ifNoneMatch: tag, token: access.token)
        } catch {
            guard !Task.isCancelled else { return nil }
            let since = failingSince ?? now()
            failingSince = since
            if now().timeIntervalSince(since) >= Self.unreachable { gone() }
            return nil
        }
        failingSince = nil
        switch result {
        case .frame(let frame):
            noFrameSince = nil
            let captured = now().addingTimeInterval(-frame.age.seconds)
            tag = frame.tag
            capturedAt = captured
            if frame.age.seconds > Self.stale { gone(keepingTag: true); return result }
            // A JPEG that will not decode is dropped: the next frame replaces it.
            guard let decoded = PreviewImage(data: frame.jpeg) else { return result }
            image = decoded
            jpeg = frame.jpeg
            state = .showing
            onFrame?(frame.jpeg, captured)
        case .unchanged:
            noFrameSince = nil
            if let capturedAt, now().timeIntervalSince(capturedAt) > Self.stale { gone(keepingTag: true) }
        case .none:
            let since = noFrameSince ?? now()
            noFrameSince = since
            if now().timeIntervalSince(since) >= Self.gone { gone() }
        }
        return result
    }

    /// A stale frame keeps its tag, so the server can answer 304 for it.
    private func gone(keepingTag: Bool = false) {
        image = nil
        jpeg = nil
        capturedAt = nil
        if !keepingTag { tag = nil }
        state = .noCamera
    }
}

private extension Duration {
    var seconds: TimeInterval { TimeInterval(components.seconds) + TimeInterval(components.attoseconds) / 1e18 }
}
