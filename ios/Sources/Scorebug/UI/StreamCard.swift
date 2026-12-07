import ScorebugCore
import SwiftUI

/// The team's one stream on the Schedule, kept short so the matches stay in view: how it's
/// doing on one line, the camera and the watch link on the next. Everything else (the camera
/// between matches, Extend, End stream) is in the details sheet the card opens.
struct StreamCard: View {
    @ObservedObject var day: MatchDayModel
    let team: TeamMembership
    /// Outer nil: not read yet. Inner nil: no channel set.
    let channel: TeamYouTube??
    @State private var details = false

    private var stream: TeamStreamView? { day.stream }
    private var state: StreamState { stream?.state ?? .off }
    private var running: Bool { state == .starting || state == .live }

    var body: some View {
        VStack(alignment: .leading, spacing: 12) {
            Button { details = true } label: { statusRow }
                .buttonStyle(.borderless)
                .disabled(stream == nil)
                .accessibilityHint("Stream details")
                .accessibilityIdentifier("schedule.streamState")
            if stream != nil {
                switch state {
                case .starting, .live: liveRow
                case .off, .unknown: offRows
                case .ending: EmptyView()
                }
            }
        }
        .padding(14)
        .background(Theme.surface, in: RoundedRectangle(cornerRadius: 18, style: .continuous))
        .overlay {
            if running {
                RoundedRectangle(cornerRadius: 18, style: .continuous).stroke(Theme.live.opacity(0.55), lineWidth: 1.5)
            }
        }
        .sheet(isPresented: $details) {
            StreamDetailsSheet(day: day, team: team, channel: channel)
        }
    }

    // MARK: Rows

    /// "● LIVE  ● Good · 1080p      Ends 3:37 PM ›"
    private var statusRow: some View {
        HStack(spacing: 8) {
            if stream == nil {
                ProgressView().controlSize(.small).tint(Theme.secondary)
                Text("Checking the stream").font(.subheadline.weight(.medium)).foregroundStyle(Theme.secondary)
            } else {
                StreamPill(state: state)
                StreamStatusText(stream: stream, state: state)
                    .fixedSize().layoutPriority(1)
            }
            Spacer(minLength: 2)
            if running, let endsAt = stream?.endsAt {
                EndsText(endsAt: endsAt, endingSoon: stream?.endingSoon == true)
                    .minimumScaleFactor(0.8)
            }
            if stream != nil {
                Image(systemName: "chevron.right").font(.footnote.weight(.semibold)).foregroundStyle(Theme.secondary)
                    .accessibilityHidden(true)
            }
        }
        .frame(minHeight: 32)
        .contentShape(Rectangle())
    }

    /// The camera phone, and the watch link to send around the gym.
    private var liveRow: some View {
        HStack(spacing: 10) {
            Button { details = true } label: {
                HStack(spacing: 8) {
                    Image(systemName: "video.fill").font(.system(size: 13, weight: .semibold))
                        .foregroundStyle(Theme.secondary).accessibilityHidden(true)
                    Text(stream?.camera?.deviceName ?? "No camera")
                        .font(.subheadline.weight(.semibold))
                        .foregroundStyle(stream?.camera == nil ? Theme.warn : Theme.text)
                        .lineLimit(1).truncationMode(.middle)
                    Spacer(minLength: 0)
                }
                .frame(minHeight: 44).contentShape(Rectangle())
            }
            .buttonStyle(.borderless)
            .accessibilityLabel("Camera: \(stream?.camera?.deviceName ?? "none")")
            .accessibilityIdentifier("schedule.cameraName")
            if let url = stream?.youtube?.url {
                ShareWatchLink(url: url, team: team.name)
            }
        }
        .padding(.top, -6)
    }

    /// The channel it goes to, then Start stream.
    @ViewBuilder private var offRows: some View {
        HStack(spacing: 8) {
            Image(systemName: "play.rectangle.fill").font(.system(size: 13, weight: .semibold))
                .foregroundStyle(Theme.secondary).accessibilityHidden(true)
            Text(ChannelText.name(channel, team: team)).font(.subheadline.weight(.medium))
                .foregroundStyle(ChannelText.missing(channel) && team.isOwner ? Theme.warn : Theme.secondary)
                .lineLimit(1)
        }
        .accessibilityElement(children: .combine)
        if let note = ChannelText.note(channel, team: team) {
            Label(note, systemImage: "exclamationmark.triangle.fill")
                .font(.footnote.weight(.medium)).foregroundStyle(Theme.warn)
                .fixedSize(horizontal: false, vertical: true)
                .accessibilityIdentifier("home.channelNote")
        }
        Button { Task { await day.startStream() } } label: {
            if day.busy { ProgressView().tint(.white) } else { Label("Start stream", systemImage: "dot.radiowaves.left.and.right") }
        }
        .buttonStyle(BigButtonStyle(kind: .live, height: 54))
        .disabled(day.busy || state == .unknown)
        .accessibilityIdentifier("schedule.startStream")
    }
}

/// Everything about the stream: how it's doing, the camera, the watch link, what shows between
/// matches, and (owners) Extend and End stream.
private struct StreamDetailsSheet: View {
    @ObservedObject var day: MatchDayModel
    let team: TeamMembership
    let channel: TeamYouTube??
    @Environment(\.dismiss) private var dismiss
    @State private var confirmEnd = false

    private var stream: TeamStreamView? { day.stream }
    private var state: StreamState { stream?.state ?? .off }
    private var running: Bool { state == .starting || state == .live }

    var body: some View {
        NavigationStack {
            ScrollView {
                VStack(alignment: .leading, spacing: 18) {
                    status
                    group {
                        DetailRow(symbol: "video.fill", title: "Camera",
                                  value: stream?.camera?.deviceName ?? "No camera",
                                  valueColor: stream?.camera == nil ? (running ? Theme.warn : Theme.secondary) : Theme.text)
                            .accessibilityIdentifier("streamDetails.camera")
                        Theme.line.frame(height: 1)
                        DetailRow(symbol: "play.rectangle.fill", title: "YouTube",
                                  value: ChannelText.name(channel, team: team),
                                  valueColor: ChannelText.missing(channel) && team.isOwner ? Theme.warn : Theme.text)
                        if let url = stream?.youtube?.url {
                            Theme.line.frame(height: 1)
                            DetailRow(symbol: "link", title: "Watch link", value: "", valueColor: Theme.text) {
                                ShareWatchLink(url: url, team: team.name, id: "streamDetails.share")
                            }
                        }
                    }
                    if let note = ChannelText.note(channel, team: team) {
                        Label(note, systemImage: "exclamationmark.triangle.fill")
                            .font(.footnote.weight(.medium)).foregroundStyle(Theme.warn)
                            .fixedSize(horizontal: false, vertical: true)
                    }
                    betweenMatches
                    if let problem = day.problem {
                        Label(problem, systemImage: "exclamationmark.triangle.fill")
                            .font(.footnote.weight(.medium)).foregroundStyle(Theme.warn)
                            .fixedSize(horizontal: false, vertical: true)
                    }
                    ownerActions
                }
                .padding(20)
            }
            .screenBackground()
            .navigationTitle("Stream")
            .navigationBarTitleDisplayMode(.inline)
            .toolbar {
                ToolbarItem(placement: .confirmationAction) {
                    Button("Done") { dismiss() }.accessibilityIdentifier("streamDetails.done")
                }
            }
            .confirmationDialog("End the stream?", isPresented: $confirmEnd, titleVisibility: .visible) {
                Button("End stream", role: .destructive) {
                    Task {
                        await day.endStream()
                        if day.stream?.state != .live, day.stream?.state != .starting { dismiss() }
                    }
                }
                .accessibilityIdentifier("schedule.endStream.confirm")
            } message: {
                Text("Viewers see it end. The schedule and scores stay.")
            }
        }
        .presentationDetents([.large])
        .presentationDragIndicator(.visible)
    }

    // MARK: Parts

    private var status: some View {
        VStack(alignment: .leading, spacing: 8) {
            HStack(spacing: 10) {
                StreamPill(state: state)
                StreamStatusText(stream: stream, state: state)
                Spacer(minLength: 0)
            }
            if running, let endsAt = stream?.endsAt {
                HStack(spacing: 6) {
                    if let startedAt = stream?.startedAt {
                        Text("Started \(startedAt.formatted(date: .omitted, time: .shortened)) ·")
                            .font(.footnote.weight(.medium)).foregroundStyle(Theme.secondary)
                    }
                    EndsText(endsAt: endsAt, endingSoon: stream?.endingSoon == true)
                }
            }
        }
        .accessibilityElement(children: .combine)
        .accessibilityIdentifier("streamDetails.status")
    }

    @ViewBuilder private var betweenMatches: some View {
        if day.isOwner {
            group {
                Toggle(isOn: Binding(get: { stream?.showCameraBetweenMatches ?? false },
                                     set: { on in Task { await day.setShowCamera(on) } })) {
                    VStack(alignment: .leading, spacing: 2) {
                        Text("Show camera between matches").font(.subheadline.weight(.medium)).foregroundStyle(Theme.text)
                        Text("Off: a card with the next match").font(.footnote).foregroundStyle(Theme.secondary)
                    }
                }
                .tint(Theme.ok)
                .disabled(day.busy || stream == nil)
                .padding(.vertical, 12)
                .accessibilityIdentifier("schedule.showCamera")
            }
        } else {
            group {
                DetailRow(symbol: "rectangle.on.rectangle", title: "Between matches",
                          value: stream?.showCameraBetweenMatches == true ? "Camera" : "Next match card",
                          valueColor: Theme.text)
            }
        }
    }

    @ViewBuilder private var ownerActions: some View {
        if day.isOwner, running {
            VStack(spacing: 10) {
                Button { Task { await day.extendStream() } } label: {
                    Label("Add 2 hours", systemImage: "clock.arrow.circlepath")
                }
                .buttonStyle(BigButtonStyle(kind: .surface, height: 50))
                .overlay {
                    if stream?.endingSoon == true {
                        RoundedRectangle(cornerRadius: 16, style: .continuous).stroke(Theme.warn, lineWidth: 1.5)
                    }
                }
                .disabled(day.busy)
                .accessibilityHint("The stream ends two hours later")
                .accessibilityIdentifier("schedule.extendStream")
                Button { confirmEnd = true } label: { Text("End stream") }
                    .buttonStyle(BigButtonStyle(kind: .destructive, height: 50))
                    .disabled(day.busy || !day.canEndStream)
                    .accessibilityIdentifier("schedule.endStream")
            }
            .padding(.top, 4)
        }
    }

    private func group<Content: View>(@ViewBuilder _ content: () -> Content) -> some View {
        VStack(spacing: 0) { content() }
            .padding(.horizontal, 14)
            .background(Theme.surface, in: RoundedRectangle(cornerRadius: 14, style: .continuous))
    }
}

// MARK: Pieces

/// "LIVE" in red, or the stream's other states, quieter.
private struct StreamPill: View {
    let state: StreamState
    var body: some View {
        HStack(spacing: 6) {
            switch state {
            case .live: Circle().fill(.white).frame(width: 7, height: 7)
            case .starting, .ending: ProgressView().controlSize(.mini).tint(Theme.text)
            default: EmptyView()
            }
            Text(label).font(.footnote.weight(.bold)).kerning(1)
        }
        .foregroundStyle(state == .live ? .white : Theme.text)
        .padding(.horizontal, 10).frame(height: 26)
        .background(state == .live ? Theme.live : Theme.raised, in: RoundedRectangle(cornerRadius: 6, style: .continuous))
        .accessibilityLabel(spoken)
    }
    private var label: String {
        switch state {
        case .live: "LIVE"
        case .starting: "STARTING"
        case .ending: "ENDING"
        case .off, .unknown: "OFF"
        }
    }
    private var spoken: String {
        switch state {
        case .live: "Stream live"
        case .starting: "Stream starting"
        case .ending: "Stream ending"
        case .off, .unknown: "Stream off"
        }
    }
}

/// Health while live ("● Good · 1080p"), else a word on the state.
private struct StreamStatusText: View {
    let stream: TeamStreamView?
    let state: StreamState
    var body: some View {
        if state == .live, let health = stream?.health {
            HealthLabel(health: health)
        } else {
            Text(detail).font(.subheadline.weight(.medium)).foregroundStyle(Theme.secondary).lineLimit(1)
        }
    }
    private var detail: String {
        switch state {
        case .off: "One stream all day"
        case .starting: "Getting ready"
        case .ending: "Ending"
        case .live: "No signal yet"
        case .unknown: "Update Scorebug"
        }
    }
}

/// "Ends 3:37 PM", or "Ends in 25 min" in amber near the cap.
private struct EndsText: View {
    let endsAt: Date
    let endingSoon: Bool
    var body: some View {
        if endingSoon {
            TimelineView(.periodic(from: .now, by: 30)) { context in
                Text("Ends in \(max(1, Int((endsAt.timeIntervalSince(context.date) / 60).rounded(.up)))) min")
                    .font(.footnote.weight(.semibold)).foregroundStyle(Theme.warn).monospacedDigit().lineLimit(1)
            }
        } else {
            Text("Ends \(endsAt.formatted(date: .omitted, time: .shortened))")
                .font(.footnote.weight(.medium)).foregroundStyle(Theme.secondary).lineLimit(1)
        }
    }
}

/// A dot and a word for how viewers are getting the stream: "Good · 1080p".
struct HealthLabel: View {
    let health: StreamHealth
    var body: some View {
        HStack(spacing: 6) {
            StatusDot(color: color)
            Text(text).font(.subheadline.weight(.semibold)).foregroundStyle(Theme.text).lineLimit(1)
        }
        .accessibilityElement(children: .ignore)
        .accessibilityLabel("Stream health \(text)")
    }
    private var color: Color { health.status.color }
    private var text: String {
        guard let word = health.status.word else { return "No signal" }
        return health.rung.map { "\(word) · \($0.label)" } ?? word
    }
}

extension StreamHealth.Status {
    /// Green, amber or red; gray with no signal.
    var color: Color {
        switch self {
        case .good: Theme.ok
        case .fair: Theme.warn
        case .poor: Theme.live
        case .offline, .unknown: Theme.secondary
        }
    }

    /// "Good", "Fair" or "Poor"; nil with no signal.
    var word: String? {
        switch self {
        case .good: "Good"
        case .fair: "Fair"
        case .poor: "Poor"
        case .offline, .unknown: nil
        }
    }
}

/// "Share" in a capsule: the YouTube watch link, for the parents in the stands.
private struct ShareWatchLink: View {
    let url: URL
    let team: String
    var id = "schedule.share"
    var body: some View {
        ShareLink(item: url, subject: Text("Watch \(team) live"),
                  message: Text("Watch \(team) live on YouTube: \(url.absoluteString)")) {
            Label("Share", systemImage: "square.and.arrow.up")
                .font(.subheadline.weight(.semibold)).foregroundStyle(Theme.text)
                .padding(.horizontal, 12).frame(minHeight: 32)
                .background(Theme.raised, in: Capsule())
                .frame(minHeight: 44)
        }
        .buttonStyle(.borderless)
        .accessibilityLabel("Share the YouTube link")
        .accessibilityIdentifier(id)
    }
}

/// "Camera      Riley's iPhone", with an optional control kept as its own element.
private struct DetailRow<Accessory: View>: View {
    let symbol: String
    let title: String
    let value: String
    let valueColor: Color
    @ViewBuilder var accessory: Accessory

    var body: some View {
        HStack(spacing: 10) {
            HStack(spacing: 10) {
                Image(systemName: symbol).font(.system(size: 14, weight: .semibold)).foregroundStyle(Theme.secondary)
                    .frame(width: 20).accessibilityHidden(true)
                Text(title).font(.subheadline.weight(.medium)).foregroundStyle(Theme.muted)
                Spacer(minLength: 8)
                Text(value).font(.subheadline.weight(.semibold)).foregroundStyle(valueColor)
                    .lineLimit(1).truncationMode(.middle)
            }
            .accessibilityElement(children: .combine)
            accessory
        }
        .frame(minHeight: 48)
    }
}

extension DetailRow where Accessory == EmptyView {
    init(symbol: String, title: String, value: String, valueColor: Color) {
        self.init(symbol: symbol, title: title, value: value, valueColor: valueColor) { EmptyView() }
    }
}

/// The team's YouTube channel in words.
private enum ChannelText {
    static func name(_ channel: TeamYouTube??, team: TeamMembership) -> String {
        guard case .some(let current) = channel else { return "YouTube" }
        guard let current else { return team.isOwner ? "Connect YouTube in Team" : "YouTube not connected" }
        return current.channelTitle
    }

    static func missing(_ channel: TeamYouTube??) -> Bool { if case .some(.none) = channel { true } else { false } }

    /// A channel problem worth seeing before the gym.
    static func note(_ channel: TeamYouTube??, team: TeamMembership) -> String? {
        guard case .some(let current) = channel, let current else { return nil }
        switch current.status {
        case .ready: return nil
        case .liveDisabled: return "\(current.channelTitle) can't live stream yet (YouTube's 24-hour wait)."
        case .needsReconnect: return team.isOwner ? "YouTube needs reconnecting. Open Team." : "Ask your team owner to reconnect YouTube."
        }
    }
}
