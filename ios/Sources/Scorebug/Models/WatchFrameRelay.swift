import Foundation
import ScorebugCore

/// Passes the team camera's preview frames on to the Apple Watch, only while it asks.
///
/// The Watch sends `WatchRemote.Intent.watchCamera` at least every 5 s while it shows a frame. Each
/// request (re)opens a `window` of 10 s in which a 1 fps preview runs and every new frame goes out as
/// `WatchRemote.frameMessage`. When the window passes with no request the preview is cancelled, so
/// nothing is fetched or sent for a Watch that is not looking.
///
/// Kept apart from WCSession so it can be tested: `send` is the only link to the Watch.
@MainActor final class WatchFrameRelay {
    /// How long one request keeps frames coming.
    static let window: TimeInterval = 10

    private let makePreview: () -> CameraPreviewModel?
    private let send: ([String: Any]) -> Void
    private let now: () -> Date
    private var preview: CameraPreviewModel?
    private var task: Task<Void, Never>?
    private var expiry: Task<Void, Never>?
    private var openUntil = Date.distantPast

    /// `makePreview` returns nil when there is nothing to show: no team is open, or the open match
    /// was joined with a code (a code does not see the camera). Then nothing is sent.
    init(makePreview: @escaping () -> CameraPreviewModel?, send: @escaping ([String: Any]) -> Void,
         now: @escaping () -> Date = Date.init) {
        self.makePreview = makePreview
        self.send = send
        self.now = now
    }

    var isRunning: Bool { task != nil }

    /// The Watch wants frames: starts the preview if it is not running and extends the window.
    func requested() {
        openUntil = now().addingTimeInterval(Self.window)
        expiry?.cancel()
        expiry = Task { [weak self] in
            try? await Task.sleep(for: .seconds(Self.window))
            guard !Task.isCancelled else { return }
            self?.stop()
        }
        guard task == nil, let preview = makePreview() else { return }
        self.preview = preview
        preview.onFrame = { [weak self] jpeg, capturedAt in
            guard let self else { return }
            guard now() <= openUntil else { return stop() }
            if let message = WatchRemote.frameMessage(jpeg: jpeg, capturedAt: capturedAt) { send(message) }
        }
        task = Task { await preview.run() }
    }

    /// Cancels the preview now.
    func stop() {
        task?.cancel()
        task = nil
        expiry?.cancel()
        expiry = nil
        preview?.onFrame = nil
        preview = nil
    }
}
