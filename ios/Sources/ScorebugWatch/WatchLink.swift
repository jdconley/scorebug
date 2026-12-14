import Foundation
import ScorebugCore
import SwiftUI
import WatchKit
@preconcurrency import WatchConnectivity
#if DEBUG && targetEnvironment(simulator)
import CoreGraphics
import ImageIO
import UniformTypeIdentifiers
#endif

/// The Watch side of the phone link. Holds no server setup: it mirrors whatever day
/// (active match, stream and schedule) the paired iPhone has open and sends intents back.
@MainActor final class WatchLink: NSObject, ObservableObject {
    enum Connection: Equatable { case starting, reachable, phoneAway }

    @Published private(set) var state: WatchRemote.State? { didSet { updateLinkIssue() } }
    @Published private(set) var stream: WatchRemote.StreamInfo?
    @Published private(set) var matches: [WatchRemote.MatchItem] = []
    @Published private(set) var hasDay = false
    /// True once this Watch has either a persisted last-known state or a live envelope from the iPhone.
    @Published private(set) var hasKnownState = false
    @Published private(set) var connection: Connection = .starting { didSet { updateLinkIssue() } }
    /// Link trouble (iPhone away, offline, syncing) has lasted `issueGrace` with the Watch raised.
    /// Lowering the wrist drops reachability and every tap queues for a moment, so the raw
    /// values flicker on each raise; views show these warnings only once this is true.
    @Published private(set) var showsLinkIssues = false
    @Published private var points = WatchPointBuffer()
    @Published private var actionsInFlight = 0
    @Published var actionProblem: String?
    var hasPendingPoint: Bool { points.deadline != nil }
    var sending: Bool { actionsInFlight > 0 || hasPendingPoint }
    /// The newest camera frame the phone relayed. Ask for them with `watchCamera()`.
    @Published private(set) var frame: (jpeg: Data, capturedAt: Date)?
    #if DEBUG && targetEnvironment(simulator)
    /// Optional simulator screenshot screen override (`score`, `stream`, `menu`, `picker`, `away`).
    @Published private(set) var demoScreen: String?
    #endif

    private let cache: WatchEnvelopeCache
    private var newest: Double = 0
    private var lastUpdate = Date.distantPast
    /// Showing a fixed state for simulator screenshots: no phone, nothing to refresh.
    private var demo = false
    /// Tracks whether the Watch itself just triggered a set-end haptic so we don't double-buzz.
    private var lastLocalSetEnd = Date.distantPast
    private static let issueGrace: Duration = .seconds(5)
    /// The app is frontmost with the wrist raised (scene phase `.active`).
    private var isActive = false
    private var issueTimer: Task<Void, Never>?

    init(cache: WatchEnvelopeCache = WatchEnvelopeCache()) {
        self.cache = cache
        super.init()
        if let cached = cache.load() {
            state = cached.state
            stream = cached.stream
            matches = cached.matches
            hasDay = cached.hasDay
            hasKnownState = true
        }
    }

    /// The iPhone has been out of reach long enough to say so.
    var showsPhoneAway: Bool { showsLinkIssues && connection != .reachable }
    /// Waiting for a live confirmation from the iPhone on launch or wake.
    var isUpdating: Bool { !demo && connection != .reachable && !showsPhoneAway }

    /// Call on every scene-phase change. Warnings are hidden while the wrist is down and the
    /// grace period starts over on each raise.
    func setActive(_ active: Bool) {
        guard active != isActive else { return }
        isActive = active
        if active, !demo { connection = .starting }
        updateLinkIssue()
        if active, WCSession.isSupported(), WCSession.default.activationState == .activated { refresh() }
    }

    private func updateLinkIssue() {
        guard !demo else { return }
        let trouble = connection != .reachable
            || state.map { $0.connection != .online || $0.queuedCount > 0 } == true
        guard isActive, trouble else {
            issueTimer?.cancel()
            issueTimer = nil
            if showsLinkIssues { showsLinkIssues = false }
            return
        }
        guard !showsLinkIssues, issueTimer == nil else { return }
        issueTimer = Task { [weak self] in
            try? await Task.sleep(for: Self.issueGrace)
            guard !Task.isCancelled, let self else { return }
            self.issueTimer = nil
            self.showsLinkIssues = true
        }
    }

    /// While the app is on screen: ask the phone again whenever nothing fresh has arrived,
    /// so a missed push or a phone app that opened later never leaves the Watch stale.
    func keepFresh() async {
        while !Task.isCancelled, !demo {
            if hasPendingPoint { flushPoint() }
            if isActive {
                let silence = Date().timeIntervalSince(lastUpdate)
                if !reachable {
                    connection = .phoneAway
                } else if connection != .reachable || silence > 4 {
                    // If a routine probe goes unanswered, start the same grace period
                    // as a wake. Only a live envelope can restore reachability.
                    if connection == .reachable, silence > 6 { connection = .starting }
                    send(.hello, haptic: nil)
                }
            }
            try? await Task.sleep(for: .seconds(2))
        }
    }

    /// While the Stream page is visible: asks the phone for frames now and every 5 s. The phone
    /// sends about 1 frame a second for 10 s after each request; call from `.task(id: isVisible)`.
    func watchCamera() async {
        if !demo { frame = nil }
        while !Task.isCancelled, !demo {
            if isActive, reachable {
                send(.watchCamera, haptic: nil)
            }
            try? await Task.sleep(for: .seconds(5))
        }
    }

    func activate() {
        #if DEBUG && targetEnvironment(simulator)
        if activateDemoFromEnvironment() { return }
        #endif
        guard WCSession.isSupported() else { connection = .phoneAway; return }
        WCSession.default.delegate = self
        if WCSession.default.activationState == .activated { refresh() } else { WCSession.default.activate() }
    }

    /// Ask the phone for the current day (on launch and when it comes back in range).
    func refresh() {
        guard !demo, WCSession.isSupported() else { return }
        let session = WCSession.default
        guard session.activationState == .activated else { return }
        if hasPendingPoint { flushPoint() }
        guard isActive else { return }
        // Only live messages/replies update displayed state: receivedApplicationContext is
        // delivered asynchronously and can lag behind live replies, reverting the score on load.
        if reachable { send(.hello, haptic: nil) } else { connection = .phoneAway }
    }

    private var reachable: Bool {
        WCSession.isSupported() && WCSession.default.activationState == .activated && WCSession.default.isReachable
    }

    func score(_ team: TeamSlot, on score: WatchRemote.State) {
        guard !hasPendingPoint else { return }
        if demo || (reachable && connection == .reachable) {
            send(.point(team))
            return
        }
        let point = WatchRemote.HeldPoint(team: team, score: score)
        if reachable {
            send(.heldPoint(point))
            return
        }
        guard !showsPhoneAway else { failAction("Point not sent. Check your iPhone."); return }
        points.hold(point, at: .now)
        WKInterfaceDevice.current().play(.click)
        // Independent of the scene task so lowering the wrist doesn't cancel the tap.
        if let deadline = points.deadline {
            Task {
                try? await Task.sleep(until: deadline, clock: .continuous)
                if points.deadline == deadline { flushPoint() }
            }
        }
    }

    private func flushPoint() {
        switch points.take(reachable: reachable, at: .now) {
        case .waiting: break
        case .expired: failAction("Point not sent. Check your iPhone.")
        case .send(let point): send(.heldPoint(point), haptic: nil)
        }
    }

    private func failAction(_ message: String) {
        WKInterfaceDevice.current().play(.failure)
        actionProblem = message
    }

    func send(_ intent: WatchRemote.Intent, haptic: WKHapticType? = .click) {
        let isBackground = intent == .hello || intent == .watchCamera
        if demo {
            if let haptic { WKInterfaceDevice.current().play(haptic) }
            return
        }
        guard reachable, let message = try? WatchRemote.message(intent) else {
            connection = .phoneAway
            if !isBackground { failAction("Not sent. Check your iPhone.") }
            return
        }
        if let haptic { WKInterfaceDevice.current().play(haptic) }
        if intent == .confirmSetEnd || intent == .endSet { lastLocalSetEnd = Date() }
        if !isBackground { actionsInFlight += 1 }
        WCSession.default.sendMessage(message, replyHandler: { reply in
            let payload = UncheckedMessage(value: reply)
            Task { @MainActor in
                if !isBackground { self.actionsInFlight -= 1 }
                let envelope = self.apply(payload.value)
                if case .heldPoint = intent, envelope?.heldPointAccepted != true {
                    self.failAction(envelope?.heldPointAccepted == false
                        ? "Score changed. Point not added."
                        : "Point not confirmed. Check the score before trying again.")
                }
            }
        }, errorHandler: { _ in
            Task { @MainActor in
                if !self.reachable { self.connection = .phoneAway }
                if !isBackground {
                    self.actionsInFlight -= 1
                    self.failAction("No confirmation. Check the score before trying again.")
                }
            }
        })
    }

    @discardableResult
    fileprivate func apply(_ message: [String: Any]) -> WatchRemote.Envelope? {
        if let decoded = WatchRemote.decodeFrame(message) {
            if decoded.capturedAt >= (frame?.capturedAt ?? .distantPast) { frame = decoded }
            return nil
        }
        guard let envelope = WatchRemote.decode(WatchRemote.Envelope.self, from: message),
              envelope.state.map({ $0.version == WatchRemote.version }) ?? true else { return nil }
        connection = .reachable
        lastUpdate = Date()
        // A newer push can overtake the reply. Still check the original acknowledgement.
        guard envelope.sentAt >= newest else { return envelope }
        newest = envelope.sentAt

        let previous = state
        state = envelope.state
        stream = envelope.stream
        matches = envelope.matches
        hasDay = envelope.hasDay
        hasKnownState = true

        if !demo {
            cache.save(envelope)
            playTransitionHaptics(from: previous, to: envelope.state)
        }
        return envelope
    }

    private func playTransitionHaptics(from previous: WatchRemote.State?, to next: WatchRemote.State?) {
        guard let next, !next.ended else { return }
        let promptArrived = previous?.prompt == nil && next.prompt != nil
        if promptArrived {
            WKInterfaceDevice.current().play(.notification)
            return
        }
        if let previous, previous.matchId == next.matchId {
            let prevSets = previous.left.sets + previous.right.sets
            let nextSets = next.left.sets + next.right.sets
            if nextSets > prevSets, Date().timeIntervalSince(lastLocalSetEnd) > 2 {
                WKInterfaceDevice.current().play(.success)
            }
        }
    }

    #if DEBUG && targetEnvironment(simulator)
    /// Simulator-only hook for App Store and 40–49 mm visual verification screenshots.
    private func activateDemoFromEnvironment() -> Bool {
        let env = ProcessInfo.processInfo.environment
        let envelope: WatchRemote.Envelope?
        if let json = env["SCOREBUG_WATCH_ENVELOPE"],
           let decoded = try? JSONDecoder().decode(WatchRemote.Envelope.self, from: Data(json.utf8)) {
            envelope = decoded
        } else if let json = env["SCOREBUG_WATCH_STATE"],
                  let decoded = try? JSONDecoder().decode(WatchRemote.State.self, from: Data(json.utf8)) {
            let streamInfo = WatchRemote.StreamInfo(
                state: decoded.isLive ? .live : .off,
                health: decoded.streamHealth,
                rung: decoded.isLive ? .p1080 : nil,
                backlogMs: decoded.isLive ? 120 : nil,
                cameraName: decoded.isLive ? "Bench iPhone" : nil,
                canWatchCamera: true)
            envelope = WatchRemote.Envelope(state: decoded, stream: streamInfo, matches: [], hasDay: true, sentAt: 1)
        } else {
            envelope = nil
        }
        guard let envelope else { return false }
        state = envelope.state
        stream = envelope.stream
        matches = envelope.matches
        hasDay = envelope.hasDay
        hasKnownState = true
        demoScreen = env["SCOREBUG_WATCH_DEMO_SCREEN"]
        connection = demoScreen == "away" ? .phoneAway : .reachable
        showsLinkIssues = true
        if let frameSpec = env["SCOREBUG_WATCH_DEMO_FRAME"], !frameSpec.isEmpty {
            let age = Double(frameSpec) ?? 2
            if let jpeg = Self.syntheticCourtJPEG() {
                frame = (jpeg: jpeg, capturedAt: Date().addingTimeInterval(-age))
            }
        }
        demo = true
        return true
    }

    /// 480×270 simulated volleyball court still for Stream-page visual verification.
    private static func syntheticCourtJPEG() -> Data? {
        let w = 480, h = 270
        guard let ctx = CGContext(data: nil, width: w, height: h, bitsPerComponent: 8, bytesPerRow: 0,
                                  space: CGColorSpaceCreateDeviceRGB(),
                                  bitmapInfo: CGImageAlphaInfo.noneSkipLast.rawValue) else { return nil }
        // Gym backdrop
        ctx.setFillColor(CGColor(red: 0.14, green: 0.17, blue: 0.21, alpha: 1))
        ctx.fill(CGRect(x: 0, y: 0, width: w, height: h))
        // Hardwood floor
        ctx.setFillColor(CGColor(red: 0.62, green: 0.47, blue: 0.31, alpha: 1))
        ctx.fill(CGRect(x: 24, y: 16, width: w - 48, height: 150))
        // Court boundary lines
        ctx.setStrokeColor(CGColor(red: 0.96, green: 0.95, blue: 0.92, alpha: 0.95))
        ctx.setLineWidth(4)
        ctx.stroke(CGRect(x: 42, y: 28, width: w - 84, height: 124))
        // Center line & net poles
        ctx.setFillColor(CGColor(red: 0.12, green: 0.13, blue: 0.16, alpha: 1))
        ctx.fill(CGRect(x: w / 2 - 4, y: 28, width: 8, height: 190))
        // Net tape
        ctx.setFillColor(CGColor(red: 1, green: 1, blue: 1, alpha: 0.92))
        ctx.fill(CGRect(x: 70, y: 180, width: w - 140, height: 5))
        ctx.setStrokeColor(CGColor(red: 1, green: 1, blue: 1, alpha: 0.35))
        ctx.setLineWidth(1.5)
        for x in stride(from: 74, through: w - 74, by: 16) {
            ctx.move(to: CGPoint(x: x, y: 132))
            ctx.addLine(to: CGPoint(x: x, y: 180))
        }
        ctx.strokePath()
        // Volleyball
        ctx.setFillColor(CGColor(red: 0.98, green: 0.85, blue: 0.25, alpha: 1))
        ctx.fillEllipse(in: CGRect(x: 300, y: 196, width: 24, height: 24))
        guard let image = ctx.makeImage() else { return nil }
        let out = NSMutableData()
        guard let dest = CGImageDestinationCreateWithData(out, UTType.jpeg.identifier as CFString, 1, nil) else { return nil }
        CGImageDestinationAddImage(dest, image, [kCGImageDestinationLossyCompressionQuality: 0.8] as CFDictionary)
        guard CGImageDestinationFinalize(dest) else { return nil }
        return out as Data
    }
    #endif
}

extension WatchLink: WCSessionDelegate {
    nonisolated func session(_ session: WCSession, activationDidCompleteWith activationState: WCSessionActivationState, error: Error?) {
        Task { @MainActor in self.refresh() }
    }

    nonisolated func sessionReachabilityDidChange(_ session: WCSession) {
        Task { @MainActor in self.refresh() }
    }

    nonisolated func session(_ session: WCSession, didReceiveApplicationContext context: [String: Any]) {
        // Ignored intentionally: applicationContext can lag behind live sendMessage updates and
        // must never overwrite the Watch's last-known score. Fresh state arrives via live replies.
    }

    nonisolated func session(_ session: WCSession, didReceiveMessage message: [String: Any]) {
        let payload = UncheckedMessage(value: message)
        Task { @MainActor in self.apply(payload.value) }
    }
}

struct UncheckedMessage: @unchecked Sendable { let value: [String: Any] }
