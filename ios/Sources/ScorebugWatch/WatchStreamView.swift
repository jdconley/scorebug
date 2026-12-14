import ScorebugCore
import SwiftUI
import UIKit

/// Stream health and live camera frame page (right page of the horizontal TabView).
/// Calls `link.watchCamera()` via `.task(id: shouldPollCamera)` so frames are only fetched
/// while this page is actually visible on screen.
struct WatchStreamView: View {
    @ObservedObject var link: WatchLink
    let isVisible: Bool

    private var canWatchCamera: Bool { link.stream?.canWatchCamera ?? true }
    private var shouldPollCamera: Bool { isVisible && canWatchCamera }

    var body: some View {
        NavigationStack {
            ScrollView {
                VStack(alignment: .leading, spacing: 8) {
                    cameraPreview
                    healthHeader
                    if !link.showsPhoneAway {
                        stat("Quality", qualityText)
                        stat("Backlog", backlogText)
                        stat("Score sync", phoneSyncText, valueColor: phoneSyncColor)
                    }

                    if let discarded = link.state?.discarded {
                        discardedCard(discarded)
                    }
                }
                .padding(.horizontal, 4)
            }
            .navigationTitle("Stream")
            .task(id: shouldPollCamera) {
                guard shouldPollCamera else { return }
                await link.watchCamera()
            }
        }
    }

    // MARK: Camera preview

    private var cameraPreview: some View {
        ZStack(alignment: .bottomLeading) {
            if let frame = link.frame, let image = UIImage(data: frame.jpeg) {
                Image(uiImage: image)
                    .resizable()
                    .scaledToFill()
                    .frame(maxWidth: .infinity)
                    .aspectRatio(16.0 / 9.0, contentMode: .fit)
                TimelineView(.periodic(from: .now, by: 1)) { context in
                    let age = max(0, Int(context.date.timeIntervalSince(frame.capturedAt)))
                    Text("\(age)s ago")
                        .font(.system(size: 11, weight: .semibold))
                        .monospacedDigit()
                        .foregroundStyle(.white)
                        .padding(.horizontal, 6)
                        .padding(.vertical, 2)
                        .background(.black.opacity(0.6), in: Capsule())
                        .padding(5)
                }
            } else {
                WatchTheme.surface
                    .aspectRatio(16.0 / 9.0, contentMode: .fit)
                    .overlay {
                        Text(emptyPreviewText)
                            .font(.system(size: 13, weight: .medium))
                            .foregroundStyle(WatchTheme.muted)
                            .multilineTextAlignment(.center)
                            .padding(.horizontal, 8)
                    }
            }
        }
        .clipShape(RoundedRectangle(cornerRadius: 12, style: .continuous))
    }

    private var emptyPreviewText: String {
        if link.showsPhoneAway { return "Open Scorebug on your iPhone." }
        if link.isUpdating { return "Updating…" }
        if !canWatchCamera { return "No camera access" }
        return "No picture yet"
    }

    // MARK: Stream health

    private var streamState: StreamState {
        link.stream?.state ?? (link.state?.isLive == true ? .live : .off)
    }

    private var health: StreamHealth.Status? { link.stream?.health ?? link.state?.streamHealth }

    private var healthHeader: some View {
        HStack(spacing: 6) {
            Circle().fill(healthDotColor).frame(width: 10, height: 10)
            Text(healthTitle)
                .font(.system(size: 19, weight: .bold))
                .lineLimit(1)
                .minimumScaleFactor(0.75)
            Spacer(minLength: 4)
            if !link.showsPhoneAway, !link.isUpdating, streamState == .live, health == .good || health == .fair || health == .poor {
                Text("LIVE")
                    .font(.system(size: 12, weight: .bold))
                    .foregroundStyle(WatchTheme.poor)
            }
        }
    }

    private var healthDotColor: Color {
        if link.showsPhoneAway { return WatchTheme.poor }
        if link.isUpdating { return WatchTheme.muted }
        return switch streamState {
        case .live: WatchTheme.healthColor(health)
        case .starting: WatchTheme.fair
        case .ending, .off, .unknown: WatchTheme.muted
        }
    }

    private var healthTitle: String {
        if link.showsPhoneAway { return "iPhone away" }
        if link.isUpdating { return "Updating…" }
        return switch streamState {
        case .live: WatchTheme.healthWord(health)
        case .starting: "Starting"
        case .ending: "Ending"
        case .off, .unknown: "Off"
        }
    }

    // MARK: Stats

    private var qualityText: String {
        guard let rung = link.stream?.rung else { return "—" }
        let mbps = Double(rung.videoBitRate) / 1_000_000
        let rate = mbps.rounded() == mbps ? "\(Int(mbps)) Mbps" : String(format: "%.1f Mbps", mbps)
        return "\(rung.label) · \(rate)"
    }

    private var backlogText: String {
        guard let ms = link.stream?.backlogMs else { return "—" }
        if ms >= 1000 {
            return String(format: "%.1f s", Double(ms) / 1000)
        }
        return "\(ms) ms"
    }

    private var phoneSyncText: String {
        if link.isUpdating { return "Updating…" }
        guard let state = link.state, link.showsLinkIssues else { return "Connected" }
        if state.connection != .online {
            return state.queuedCount > 0 ? "Offline · \(state.queuedCount) waiting" : "Offline"
        }
        if state.queuedCount > 0 { return "Syncing · \(state.queuedCount)" }
        return "Connected"
    }

    private var phoneSyncColor: Color {
        if link.showsLinkIssues, let state = link.state, state.connection != .online || state.queuedCount > 0 {
            return WatchTheme.fair
        }
        return .white
    }

    private func stat(_ label: String, _ value: String, valueColor: Color = .white) -> some View {
        VStack(alignment: .leading, spacing: 0) {
            Text(label)
                .font(.system(size: 12))
                .foregroundStyle(WatchTheme.muted)
            Text(value)
                .font(.system(size: 15, weight: .semibold))
                .foregroundStyle(valueColor)
                .lineLimit(2)
        }
    }

    private func discardedCard(_ discarded: WatchRemote.DiscardedSummary) -> some View {
        VStack(alignment: .leading, spacing: 6) {
            Label(discarded.title, systemImage: "exclamationmark.triangle.fill")
                .font(.system(size: 13, weight: .bold))
                .foregroundStyle(WatchTheme.fair)
            Text(discarded.detail)
                .font(.system(size: 12))
                .foregroundStyle(WatchTheme.statusText)
            Button("OK") {
                link.send(.acknowledgeDiscarded, haptic: .click)
            }
            .buttonStyle(.borderedProminent)
            .tint(.white)
            .foregroundStyle(.black)
        }
        .padding(8)
        .frame(maxWidth: .infinity, alignment: .leading)
        .background(WatchTheme.surface, in: RoundedRectangle(cornerRadius: 12, style: .continuous))
    }
}
