import Foundation
import ScorebugCore
import SwiftUI
@preconcurrency import WatchConnectivity

/// Mirrors the open Scorer or Camera day (active match, stream status and schedule) to the
/// paired Apple Watch and runs Watch intents through the phone's `MatchDayModel` and
/// `ScoreboardModel` via `WatchBridge`.
///
/// State goes out as application context (delivered whenever the Watch app next runs) and,
/// while the Watch is reachable, as an immediate message. Intents come back as messages with
/// a reply carrying the fresh envelope.
///
/// Camera frames: the Watch sends `.watchCamera` at least every 5 s while the Stream page is
/// visible, and `WatchFrameRelay` answers with `["frame": JPEG, "frameAt": Double]` messages
/// at about 1 fps for 10 s after the latest request (see docs/api.md, "Watch frames").
@MainActor final class PhoneWatchLink: NSObject, ObservableObject {
    @Published private(set) var isWatchConnected = false
    private lazy var relay = WatchFrameRelay(
        makePreview: { [weak self] in self?.makePreview() },
        send: { [weak self] in self?.sendFrame($0) })
    private lazy var bridge = WatchBridge(
        sendEnvelope: { [weak self] in self?.deliver($0) ?? false },
        onCameraRequested: { [weak self] in self?.relay.requested() },
        onStopCamera: { [weak self] in self?.relay.stop() })
    private var activated = false

    func activate() {
        guard WCSession.isSupported(), !activated else { return }
        activated = true
        WCSession.default.delegate = self
        WCSession.default.activate()
    }

    /// Follows the Scorer or Camera screen's day; nil when the screen goes.
    func follow(_ day: MatchDayModel?) { bridge.follow(day) }

    /// Identity-checked detach so an outgoing screen never clobbers a newly opened screen.
    func unfollow(_ day: MatchDayModel) { bridge.unfollow(day) }

    private func deliver(_ envelope: WatchRemote.Envelope) -> Bool {
        guard WCSession.isSupported() else { return false }
        let session = WCSession.default
        guard session.activationState == .activated, session.isPaired else { return false }
        guard let message = try? WatchRemote.message(envelope) else { return false }
        // isWatchAppInstalled can lag (and stays false for a Watch app installed on its own, as on
        // simulators); a reachable Watch app is proof enough for a live message.
        if session.isWatchAppInstalled { try? session.updateApplicationContext(message) }
        if session.isReachable {
            session.sendMessage(message, replyHandler: nil, errorHandler: nil)
        }
        return session.isWatchAppInstalled || session.isReachable
    }

    /// The open team's camera preview at 1 fps. Nil with no team open, or for a match joined with a
    /// code, which has no access to the team's camera.
    private func makePreview() -> CameraPreviewModel? {
        guard case .team(let access, _, _)? = bridge.day?.source,
              let endpoint = try? ScoringEndpoint(access.endpoint) else { return nil }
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
        let envelope: WatchRemote.Envelope
        if let intent = WatchRemote.decode(WatchRemote.Intent.self, from: message) {
            envelope = bridge.handle(intent)
        } else {
            envelope = bridge.envelope()
        }
        return (try? WatchRemote.message(envelope)) ?? [:]
    }
}

extension PhoneWatchLink: WCSessionDelegate {
    nonisolated func session(_ session: WCSession, activationDidCompleteWith activationState: WCSessionActivationState, error: Error?) {
        Task { @MainActor in
            self.refreshConnection()
            self.bridge.forcePush()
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
            if session.isReachable { self.bridge.forcePush() }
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
