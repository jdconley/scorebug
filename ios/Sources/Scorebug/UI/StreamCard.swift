import ScorebugCore
import SwiftUI

/// The team's one stream on the Schedule, kept short so the match on air and the next one stay
/// in view. Three rows: how the stream is doing; the team's watch link (the live picture while
/// live, to watch it here, and Share); then the camera phone while it runs (or Open camera when
/// there is none yet), or Start stream. Everything else (the camera between matches, Extend, End
/// stream) is in the details sheet the status row opens, which also opens the camera.
struct StreamCard: View {
    @ObservedObject var app: AppModel
    @ObservedObject var store: StoreModel
    @ObservedObject var day: MatchDayModel
    let team: TeamMembership
    /// Outer nil: not read yet. Inner nil: no channel set.
    let channel: TeamYouTube??
    /// Opens the camera from the Schedule, asking first when another phone is filming.
    let openCamera: () -> Void
    /// Enters the camera screen directly, after any take-over prompt has already been answered.
    let beginCamera: () -> Void
    @State private var details = false
    @State private var sharing = false
    @State private var watching = false
    @State private var selectedProfile: StreamVideoProfile = .fullHD1080

    private var stream: TeamStreamView? { day.stream }
    private var state: StreamState { stream?.state ?? .off }
    private var running: Bool { state == .starting || state == .live }
    private var base: URL {
        #if DEBUG && targetEnvironment(simulator)
        // Show the public watch-link format in store captures. API calls stay on the local Worker.
        if ProcessInfo.processInfo.arguments.contains("-ScorebugStoreLinks") { return ScorebugService.url }
        #endif
        return app.server.url
    }

    var body: some View {
        VStack(alignment: .leading, spacing: 10) {
            Button { details = true } label: { statusRow }
                .buttonStyle(.borderless)
                .disabled(stream == nil || !app.isAdult)
                .accessibilityHint("Stream details")
                .accessibilityIdentifier("schedule.streamState")
            WatchRow(team: team, base: base, live: state == .live, poster: stream?.posterURL,
                     open: { if state == .live { watching = true } else { sharing = true } },
                     share: { sharing = true })
            if stream != nil && app.isAdult {
                switch state {
                case .starting, .live: cameraRow
                case .off, .unknown: startRows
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
            StreamDetailsSheet(app: app, store: store, day: day, team: team, channel: channel, beginCamera: beginCamera)
        }
        .sheet(isPresented: $sharing) {
            WatchLinkSheet(app: app, team: team, base: base, canEdit: team.isOwner)
        }
        .sheet(item: Binding(
            get: { app.isAdult ? day.paywallPrompt : nil },
            set: { day.paywallPrompt = $0 }
        )) { prompt in
            PaywallView(app: app, store: store, highlightPro: prompt == .upgradeToPro) {
                Task { await day.refresh() }
            }
        }
        .fullScreenCover(isPresented: $watching) {
            WatchStreamView(url: team.watchPlayerURL(base: base), link: team.watchURL(base: base), title: team.name)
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
            } else if app.isAdult, let badge = planBadge {
                Text(badge)
                    .font(.caption.weight(.semibold))
                    .foregroundStyle(Theme.muted)
                    .padding(.horizontal, 8).frame(height: 24)
                    .background(Theme.raised, in: Capsule())
                    .lineLimit(1)
                    .accessibilityIdentifier("schedule.planBadge")
            }
            if stream != nil && app.isAdult {
                Image(systemName: "chevron.right").font(.footnote.weight(.semibold)).foregroundStyle(Theme.secondary)
                    .accessibilityHidden(true)
            }
        }
        .frame(minHeight: 32)
        .contentShape(Rectangle())
    }

    /// The phone sending the picture (opens the details), or No camera with a one-tap Open camera
    /// right after the stream starts.
    @ViewBuilder private var cameraRow: some View {
        if let camera = stream?.camera {
            Button { details = true } label: {
                HStack(spacing: 10) {
                    Image(systemName: "video.fill").font(.system(size: 13, weight: .semibold))
                        .foregroundStyle(Theme.secondary).frame(width: 18).accessibilityHidden(true)
                    Text("Camera").font(.subheadline.weight(.medium)).foregroundStyle(Theme.secondary)
                    Spacer(minLength: 8)
                    Text(camera.deviceName)
                        .font(.subheadline.weight(.semibold))
                        .foregroundStyle(Theme.text)
                        .lineLimit(1).minimumScaleFactor(0.85).truncationMode(.middle)
                }
                .frame(minHeight: 44).contentShape(Rectangle())
            }
            .buttonStyle(.borderless)
            .overlay(alignment: .top) { Theme.line.frame(height: 1) }
            .padding(.bottom, -6)
            .accessibilityElement(children: .ignore)
            .accessibilityLabel("Camera: \(camera.deviceName)")
            .accessibilityAddTraits(.isButton)
            .accessibilityIdentifier("schedule.cameraName")
        } else {
            Button(action: openCamera) {
                HStack(spacing: 10) {
                    Image(systemName: "video.slash.fill").font(.system(size: 13, weight: .semibold))
                        .foregroundStyle(Theme.warn).frame(width: 18).accessibilityHidden(true)
                    Text("No camera").font(.subheadline.weight(.semibold)).foregroundStyle(Theme.warn)
                    Spacer(minLength: 8)
                    Text("Open camera")
                        .font(.footnote.weight(.bold)).foregroundStyle(Theme.ground)
                        .padding(.horizontal, 12).frame(height: 30)
                        .background(Theme.text, in: Capsule())
                }
                .frame(minHeight: 44).contentShape(Rectangle())
            }
            .buttonStyle(.borderless)
            .overlay(alignment: .top) { Theme.line.frame(height: 1) }
            .padding(.bottom, -6)
            .accessibilityElement(children: .ignore)
            .accessibilityLabel("No camera. Open camera")
            .accessibilityHint("Makes this phone the team's camera")
            .accessibilityAddTraits(.isButton)
            .accessibilityIdentifier("schedule.cameraName")
        }
    }

    private var planBadge: String? {
        guard let plan = day.plan else { return nil }
        switch plan.tier {
        case .pro: return "Pro · 1080p"
        case .hd: return "HD · 720p"
        case .trial: return "Free trial"
        case .free: return plan.trialAvailable ? "Free trial" : "Free"
        case .unknown: return nil
        }
    }

    /// A YouTube problem worth seeing before the gym, plan status, quality picker for Pro owners, then Start stream.
    @ViewBuilder private var startRows: some View {
        if let note = ChannelText.note(channel, team: team) {
            Label(note, systemImage: "exclamationmark.triangle.fill")
                .font(.footnote.weight(.medium)).foregroundStyle(Theme.warn)
                .fixedSize(horizontal: false, vertical: true)
                .accessibilityIdentifier("home.channelNote")
        }
        if let plan = day.plan {
            if plan.tier == .trial || (plan.tier == .free && plan.trialAvailable) {
                Label("1 free 720p trial stream", systemImage: "sparkles")
                    .font(.footnote.weight(.medium))
                    .foregroundStyle(Theme.secondary)
                    .accessibilityIdentifier("schedule.trialNotice")
            } else if !plan.canStream {
                Text(team.isOwner ? "Subscribe to start live streaming for your team." : "Ask your team owner to enable streaming.")
                    .font(.footnote.weight(.medium))
                    .foregroundStyle(Theme.secondary)
                    .fixedSize(horizontal: false, vertical: true)
                    .accessibilityIdentifier("schedule.subscriptionNotice")
            } else if plan.tier == .pro && day.isOwner {
                HStack(spacing: 8) {
                    Text("Stream quality")
                        .font(.footnote.weight(.medium))
                        .foregroundStyle(Theme.secondary)
                    Spacer()
                    qualityPill(.hd720)
                    qualityPill(.fullHD1080)
                }
                .accessibilityIdentifier("schedule.qualityPicker")
            }
        }
        Button { handleStartStream() } label: {
            if day.busy { ProgressView().tint(.white) } else { Label("Start stream", systemImage: "dot.radiowaves.left.and.right") }
        }
        .buttonStyle(BigButtonStyle(kind: .live, height: 54))
        .disabled(day.busy || state == .unknown)
        .padding(.top, 2)
        .accessibilityIdentifier("schedule.startStream")
    }

    private func qualityPill(_ profile: StreamVideoProfile) -> some View {
        let selected = selectedProfile == profile
        return Button { selectedProfile = profile } label: {
            Text(profile.shortLabel)
                .font(.caption.weight(.bold))
                .foregroundStyle(selected ? Theme.ground : Theme.muted)
                .padding(.horizontal, 10).frame(height: 28)
                .background(selected ? Theme.text : Theme.raised, in: Capsule())
        }
        .buttonStyle(.borderless)
        .accessibilityIdentifier("schedule.quality.\(profile.shortLabel)")
    }

    private func handleStartStream() {
        if let plan = day.plan, !plan.canStream {
            if team.isOwner {
                day.paywallPrompt = .subscribe
            } else {
                day.problem = "Ask your team owner to enable streaming."
            }
            return
        }
        let requested: StreamVideoProfile? = (day.plan?.tier == .pro && day.isOwner) ? selectedProfile : nil
        Task { await day.startStream(videoProfile: requested) }
    }
}

/// The watch link, in every state: a 16:9 tile (the live picture with a play glyph, else the
/// team's crest), the link and what it does, and Share.
private struct WatchRow: View {
    let team: TeamMembership
    let base: URL
    let live: Bool
    let poster: URL?
    let open: () -> Void
    let share: () -> Void

    var body: some View {
        HStack(spacing: 12) {
            Button(action: open) {
                HStack(spacing: 12) {
                    tile
                    VStack(alignment: .leading, spacing: 3) {
                        Text(TeamSlug.linkText(team.watchURL(base: base)))
                            .font(.subheadline.weight(.semibold)).foregroundStyle(Theme.text)
                            .lineLimit(1).truncationMode(.middle)
                        Text(live ? "Watch now" : "Your team's watch link")
                            .font(.footnote.weight(live ? .semibold : .regular))
                            .foregroundStyle(live ? Theme.text : Theme.secondary)
                            .lineLimit(1).minimumScaleFactor(0.85)
                            .multilineTextAlignment(.leading)
                    }
                    Spacer(minLength: 0)
                }
                .contentShape(Rectangle())
            }
            .buttonStyle(.borderless)
            .accessibilityElement(children: .ignore)
            .accessibilityLabel(live ? "Watch the stream" : "Watch link")
            .accessibilityValue(TeamSlug.linkText(team.watchURL(base: base)))
            .accessibilityAddTraits(.isButton)
            .accessibilityIdentifier("schedule.watch")
            Button(action: share) {
                Image(systemName: "square.and.arrow.up").font(.system(size: 16, weight: .semibold)).foregroundStyle(Theme.text)
                    .offset(y: -1)
                    .frame(width: 44, height: 44).background(Theme.raised, in: Circle())
            }
            .buttonStyle(.borderless)
            .accessibilityLabel("Share watch link")
            .accessibilityIdentifier("schedule.share")
        }
    }

    private var tile: some View {
        ZStack {
            if live {
                Color.black
                PosterImage(url: poster)
                Image(systemName: "play.fill").font(.system(size: 14, weight: .bold)).foregroundStyle(.white)
                    .frame(width: 30, height: 30).background(Theme.scrim, in: Circle())
            } else {
                Theme.teamColor(team.color)
                Text(team.shortName).font(Theme.score(20)).foregroundStyle(Theme.onTeam(team.color))
                    .lineLimit(1).minimumScaleFactor(0.5).padding(.horizontal, 8)
            }
        }
        .frame(width: 96, height: 54)
        .clipShape(RoundedRectangle(cornerRadius: 10, style: .continuous))
        .accessibilityHidden(true)
    }
}

/// The live picture, fetched again every 20 s; the last one stays until the next arrives.
private struct PosterImage: View {
    let url: URL?
    @State private var image: UIImage?

    var body: some View {
        Group {
            if let image { Image(uiImage: image).resizable().scaledToFill() } else { Color.clear }
        }
        .task(id: url) {
            guard let url else { image = nil; return }
            while !Task.isCancelled {
                var request = URLRequest(url: url, cachePolicy: .reloadIgnoringLocalCacheData, timeoutInterval: 15)
                request.setValue("image/*", forHTTPHeaderField: "Accept")
                if let (data, response) = try? await URLSession.shared.data(for: request),
                   (response as? HTTPURLResponse)?.statusCode == 200, let fetched = UIImage(data: data) {
                    image = fetched
                }
                try? await Task.sleep(for: .seconds(20))
            }
        }
    }
}

/// Everything about the stream: how it's doing, the camera (with Open camera / Take over camera),
/// YouTube, what shows between matches, and (owners) Extend and End stream.
private struct StreamDetailsSheet: View {
    @ObservedObject var app: AppModel
    @ObservedObject var store: StoreModel
    @ObservedObject var day: MatchDayModel
    let team: TeamMembership
    let channel: TeamYouTube??
    let beginCamera: () -> Void
    @Environment(\.dismiss) private var dismiss
    @State private var confirmEnd = false
    @State private var showingPaywall = false
    /// Another phone is the camera now, while Take over camera asks before switching.
    @State private var takingOver: String?

    private var stream: TeamStreamView? { day.stream }
    private var state: StreamState { stream?.state ?? .off }
    private var running: Bool { state == .starting || state == .live }

    var body: some View {
        NavigationStack {
            ScrollView {
                VStack(alignment: .leading, spacing: 18) {
                    status
                    cameraCard
                    if app.isAdult, let plan = day.plan {
                        planCard(plan)
                    }
                    group {
                        DetailRow(symbol: "play.rectangle.fill", title: "Also on YouTube",
                                  value: ChannelText.name(channel, team: team),
                                  valueColor: ChannelText.missing(channel) && team.isOwner ? Theme.warn : Theme.text)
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
                    let wasLive = day.stream?.state == .live
                    let streamKey = "\(team.id):\(Int(Date().timeIntervalSince1970 / 3600))"
                    Task {
                        await day.endStream()
                        if day.stream?.state != .live, day.stream?.state != .starting {
                            if wasLive, day.problem == nil {
                                app.reviewPrompt.record(.streamEnded(id: streamKey))
                            }
                            dismiss()
                        }
                    }
                }
                .accessibilityIdentifier("schedule.endStream.confirm")
            } message: {
                Text("Viewers see it end. The schedule and scores stay.")
            }
            .modifier(CameraTakeOverAlert(phone: $takingOver, idPrefix: "streamDetails.camera") {
                dismiss()
                beginCamera()
            })
            .sheet(isPresented: Binding(get: { app.isAdult && showingPaywall }, set: { showingPaywall = $0 })) {
                PaywallView(app: app, store: store, highlightPro: day.plan?.tier == .hd) {
                    Task { await day.refresh() }
                }
            }
        }
        .presentationDetents([.large])
        .presentationDragIndicator(.visible)
    }

    private func planCard(_ plan: TeamPlanView) -> some View {
        group {
            DetailRow(symbol: "dot.radiowaves.left.and.right", title: "Streaming plan",
                      value: Self.planLabel(plan, activeProfile: running ? stream?.videoProfile : nil),
                      valueColor: plan.canStream ? Theme.text : Theme.warn)
            if day.isOwner && plan.tier != .pro {
                Divider().overlay(Theme.line)
                Button { showingPaywall = true } label: {
                    HStack {
                        Text(plan.tier == .hd ? "Upgrade to Team Pro (1080p)" : "View streaming plans")
                            .font(.subheadline.weight(.semibold))
                            .foregroundStyle(Theme.ok)
                        Spacer()
                        Image(systemName: "chevron.right").font(.footnote.weight(.semibold)).foregroundStyle(Theme.secondary)
                    }
                    .frame(minHeight: 46)
                    .contentShape(Rectangle())
                }
                .buttonStyle(.plain)
                .accessibilityIdentifier("streamDetails.upgradePlan")
            }
        }
    }

    private static func planLabel(_ plan: TeamPlanView, activeProfile: StreamVideoProfile?) -> String {
        let base: String
        switch plan.tier {
        case .pro: base = "Pro · 1080p"
        case .hd: base = "HD · 720p"
        case .trial: base = "1 free 720p trial stream"
        case .free: base = plan.trialAvailable ? "1 free 720p trial stream" : "Free"
        case .unknown: base = "Streaming"
        }
        if let activeProfile, plan.tier == .pro, activeProfile == .hd720 {
            return "Pro (720p active)"
        }
        return base
    }

    // MARK: Parts

    private var cameraCard: some View {
        let otherCamera = day.cameraToTakeOver
        let missing = stream?.camera == nil
        let needsCamera = running && otherCamera == nil
        return VStack(alignment: .leading, spacing: 12) {
            HStack(spacing: 10) {
                Image(systemName: missing && running ? "video.slash.fill" : "video.fill")
                    .font(.system(size: 14, weight: .semibold))
                    .foregroundStyle(missing && running ? Theme.warn : Theme.secondary)
                    .frame(width: 20).accessibilityHidden(true)
                Text("Camera").font(.subheadline.weight(.medium)).foregroundStyle(Theme.muted)
                Spacer(minLength: 8)
                Text(stream?.camera?.deviceName ?? "No camera")
                    .font(.subheadline.weight(.semibold))
                    .foregroundStyle(missing ? (running ? Theme.warn : Theme.secondary) : Theme.text)
                    .lineLimit(1).truncationMode(.middle)
            }
            .frame(minHeight: 28)
            .accessibilityElement(children: .combine)
            .accessibilityIdentifier("streamDetails.camera")
            Button(action: openCamera) {
                Label(otherCamera == nil ? "Open camera" : "Take over camera", systemImage: "video.fill")
            }
            .buttonStyle(BigButtonStyle(kind: needsCamera ? .primary : .raised, height: needsCamera ? 48 : 46))
            .accessibilityHint(otherCamera == nil ? "Makes this phone the team's camera" : "Asks before moving the camera to this phone")
            .accessibilityIdentifier("streamDetails.openCamera")
        }
        .padding(14)
        .background(Theme.surface, in: RoundedRectangle(cornerRadius: 14, style: .continuous))
    }

    private func openCamera() {
        if let camera = day.cameraToTakeOver {
            takingOver = camera.deviceName
        } else {
            dismiss()
            beginCamera()
        }
    }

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

/// "Camera      Riley's iPhone".
private struct DetailRow: View {
    let symbol: String
    let title: String
    let value: String
    let valueColor: Color

    var body: some View {
        HStack(spacing: 10) {
            Image(systemName: symbol).font(.system(size: 14, weight: .semibold)).foregroundStyle(Theme.secondary)
                .frame(width: 20).accessibilityHidden(true)
            Text(title).font(.subheadline.weight(.medium)).foregroundStyle(Theme.muted)
            Spacer(minLength: 8)
            Text(value).font(.subheadline.weight(.semibold)).foregroundStyle(valueColor)
                .lineLimit(1).truncationMode(.middle)
        }
        .frame(minHeight: 48)
        .accessibilityElement(children: .combine)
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

/// Asks before moving the team's camera from another phone that's sending the stream's video.
struct CameraTakeOverAlert: ViewModifier {
    @Binding var phone: String?
    var idPrefix: String = "home.camera"
    let takeOver: () -> Void

    func body(content: Content) -> some View {
        content.alert(phone.map { "\($0) is the camera. Take over?" } ?? "",
                      isPresented: Binding(get: { phone != nil }, set: { if !$0 { phone = nil } })) {
            Button("Take over", action: takeOver)
                .accessibilityIdentifier("\(idPrefix).takeOver")
            Button("Cancel", role: .cancel) {}
                .accessibilityIdentifier("\(idPrefix).cancel")
        } message: {
            Text("Viewers see this phone instead. That one keeps recording.")
        }
    }
}
