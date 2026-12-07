import Combine
import Foundation
import ScorebugCore
import SwiftUI
@preconcurrency import WatchConnectivity

/// Mirrors the selected match to the paired Apple Watch and runs its taps through
/// this phone's scoreboard. No Watch setup, pairing codes or server credentials:
/// whenever this phone is scoring or filming a match, the Watch can score it. With an
/// upcoming match selected there is no board, and the Watch shows its idle view.
///
/// State goes out as application context (delivered whenever the Watch app next
/// runs) and, while the Watch is reachable, as an immediate message. Intents come
/// back as messages with a reply carrying the fresh state.
///
/// Camera frames: the Watch sends `.watchCamera` at least every 5 s while it shows a frame, and
/// `WatchFrameRelay` answers with `["frame": JPEG, "frameAt": Double]` messages at about 1 fps for
/// 10 s after the latest request (see docs/api.md, "Watch frames").
@MainActor final class PhoneWatchLink: NSObject, ObservableObject {
    @Published private(set) var isWatchConnected = false
    private weak var board: ScoreboardModel?
    private weak var day: MatchDayModel?
    private lazy var relay = WatchFrameRelay(
        makePreview: { [weak self] in self?.makePreview() },
        send: { [weak self] in self?.sendFrame($0) })
    private var following: AnyCancellable?
    private var lastSent: WatchRemote.State??
    private var activated = false

    func activate() {
        guard WCSession.isSupported(), !activated else { return }
        activated = true
        WCSession.default.delegate = self
        WCSession.default.activate()
    }

    /// Follows the day's selected board as it changes; nil when the screen goes.
    func follow(_ day: MatchDayModel?) {
        relay.stop()
        self.day = day
        following = day?.$board.sink { [weak self] board in self?.attach(board) }
        if day == nil { attach(nil) }
    }

    /// The scoreboard on screen, or nil when no match is open. Its changes, the stream's live
    /// state and health included, go to the Watch.
    func attach(_ board: ScoreboardModel?) {
        guard board !== self.board || board == nil else { return }
        self.board?.onChange = {}
        self.board = board
        board?.onChange = { [weak self, weak board] in self?.push(board?.watchState) }
        push(board?.watchState)
    }

    func push(_ state: WatchRemote.State?) {
        guard WCSession.isSupported() else { return }
        let session = WCSession.default
        guard session.activationState == .activated, session.isPaired else { return }
        if let lastSent, lastSent == state { return }
        guard let message = try? WatchRemote.message(WatchRemote.Envelope(state: state, sentAt: Date().timeIntervalSince1970)) else { return }
        // isWatchAppInstalled can lag (and stays false for a Watch app installed on its own, as on
        // simulators); a reachable Watch app is proof enough for a live message.
        if session.isWatchAppInstalled { try? session.updateApplicationContext(message) }
        if session.isReachable {
            session.sendMessage(message, replyHandler: nil, errorHandler: nil)
        }
        if session.isWatchAppInstalled || session.isReachable { lastSent = .some(state) }
    }

    /// The open team's camera preview at 1 fps. Nil with no team open, or for a match joined with a
    /// code, which has no access to the team's camera.
    private func makePreview() -> CameraPreviewModel? {
        guard case .team(let access, _, _)? = day?.source, let endpoint = try? ScoringEndpoint(access.endpoint) else { return nil }
        let team = MatchHTTPClient(endpoint: endpoint).team(access.teamId)
        return CameraPreviewModel(access: access, fps: 1, client: { _ in team })
    }

    /// Frames are only worth sending to a Watch that is in reach right now; a stale one is useless.
    private func sendFrame(_ message: [String: Any]) {
        let session = WCSession.default
        guard session.activationState == .activated, session.isReachable else { return }
        session.sendMessage(message, replyHandler: nil, errorHandler: nil)
    }

    private func refreshConnection() {
        let session = WCSession.default
        isWatchConnected = session.activationState == .activated && session.isPaired && session.isReachable
    }

    fileprivate func handle(_ message: [String: Any]) -> [String: Any] {
        if let intent = WatchRemote.decode(WatchRemote.Intent.self, from: message) {
            if intent == .watchCamera { relay.requested() } else { board?.handle(intent) }
        }
        let envelope = WatchRemote.Envelope(state: board?.watchState, sentAt: Date().timeIntervalSince1970)
        return (try? WatchRemote.message(envelope)) ?? [:]
    }
}

extension PhoneWatchLink: WCSessionDelegate {
    nonisolated func session(_ session: WCSession, activationDidCompleteWith activationState: WCSessionActivationState, error: Error?) {
        Task { @MainActor in
            self.refreshConnection()
            self.lastSent = nil
            self.push(self.board?.watchState)
        }
    }

    nonisolated func sessionDidBecomeInactive(_ session: WCSession) {}
    nonisolated func sessionDidDeactivate(_ session: WCSession) {
        // Switching to another Watch: start a session for it.
        session.activate()
    }

    nonisolated func sessionReachabilityDidChange(_ session: WCSession) {
        Task { @MainActor in
            self.refreshConnection()
            if session.isReachable { self.lastSent = nil; self.push(self.board?.watchState) }
        }
    }

    nonisolated func sessionWatchStateDidChange(_ session: WCSession) {
        Task { @MainActor in self.refreshConnection() }
    }

    nonisolated func session(_ session: WCSession, didReceiveMessage message: [String: Any],
                             replyHandler: @escaping ([String: Any]) -> Void) {
        let payload = UncheckedMessage(value: message)
        let reply = UncheckedReply(send: replyHandler)
        Task { @MainActor in reply.send(self.handle(payload.value)) }
    }

    nonisolated func session(_ session: WCSession, didReceiveMessage message: [String: Any]) {
        let payload = UncheckedMessage(value: message)
        Task { @MainActor in _ = self.handle(payload.value) }
    }
}

/// WatchConnectivity hands over plain property-list dictionaries; they are only read on the main actor.
struct UncheckedMessage: @unchecked Sendable { let value: [String: Any] }
struct UncheckedReply: @unchecked Sendable { let send: ([String: Any]) -> Void }
