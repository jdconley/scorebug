import AVFoundation
import AVKit
import ScorebugCore
import ScorebugMedia
import SwiftUI
import UIKit

/// Every match filmed on this phone, newest first and grouped by day. Each video goes to Photos on
/// its own when recording stops, so a row's one job is to say where its video is: in Photos,
/// on its way, or waiting for a Save.
struct RecordingsView: View {
    @ObservedObject var film: FilmModel
    let preferences: AppPreferences
    @State private var playing: Playback?
    @State private var titles: [String: String] = [:]
    @State private var sharing: URL?
    @State private var note: String?
    @State private var opening: String?
    @State private var confirmDelete: RecordingEntry?

    var body: some View {
        ScrollView {
            LazyVStack(alignment: .leading, spacing: 12) {
                Text(storage).font(.subheadline).foregroundStyle(Theme.secondary)
                    .padding(.bottom, 4)
                if let banner = note ?? film.message {
                    Text(banner).font(.callout).foregroundStyle(Theme.text)
                        .padding(14).frame(maxWidth: .infinity, alignment: .leading)
                        .background(Theme.raised, in: RoundedRectangle(cornerRadius: 14, style: .continuous))
                        .accessibilityIdentifier("recordings.note")
                }
                if !film.isScanning && film.recordings.isEmpty { empty }
                ForEach(days, id: \.day) { group in
                    SectionLabel(group.title).padding(.top, 14)
                    ForEach(group.entries) { entry in
                        RecordingCard(entry: entry, matchTitle: titles[entry.id],
                                      state: RecordingRowState(entry: entry, saving: film.savingIDs.contains(entry.id)),
                                      opening: opening == entry.id,
                                      deleting: film.deletingIDs.contains(entry.id),
                                      canSave: film.canStart,
                                      loadThumbnail: { await film.thumbnail(id: $0) }) { action in
                            Task { await run(action, entry) }
                        }
                    }
                }
            }
            .padding(.horizontal, 20).padding(.bottom, 32)
            .frame(maxWidth: 640).frame(maxWidth: .infinity)
        }
        .screenBackground()
        .navigationTitle("Recordings")
        .navigationBarTitleDisplayMode(.large)
        .toolbarBackground(Theme.ground, for: .navigationBar)
        .task {
            titles = preferences.recordingTitles
            await film.refreshRecordings(pruneMissingPhotos: true)
            titles = preferences.recordingTitles
        }
        .refreshable {
            await film.refreshRecordings(pruneMissingPhotos: true)
            titles = preferences.recordingTitles
        }
        .fullScreenCover(item: $playing) { RecordingPlayer(playback: $0) }
        .sheet(item: Binding(get: { sharing.map(IdentifiedURL.init) }, set: { sharing = $0?.url })) { item in
            ActivitySheet(items: [item.url]).ignoresSafeArea()
        }
        .confirmationDialog(
            "Delete this recording?",
            isPresented: Binding(get: { confirmDelete != nil }, set: { if !$0 { confirmDelete = nil } }),
            titleVisibility: .visible,
            presenting: confirmDelete
        ) { entry in
            Button("Delete recording", role: .destructive) {
                confirmDelete = nil
                Task { await performDelete(entry) }
            }
            .accessibilityIdentifier("recordings.delete.confirm")
            Button("Cancel", role: .cancel) { confirmDelete = nil }
        } message: { _ in
            Text("It hasn't been saved to Photos yet and will be permanently deleted.")
        }
    }

    private var empty: some View {
        VStack(spacing: 10) {
            Image(systemName: "video").font(.largeTitle).foregroundStyle(Theme.secondary)
            Text("No recordings yet").font(.headline)
            Text("Every match you film goes to Photos when you stop recording, and is listed here.")
                .multilineTextAlignment(.center).foregroundStyle(Theme.secondary)
        }
        .frame(maxWidth: .infinity).padding(.top, 60)
    }

    private var storage: String {
        guard let bytes = film.freeBytes else { return "Each video goes to Photos when you stop recording." }
        return "\(ByteCountFormatter.string(fromByteCount: bytes, countStyle: .file)) free on this iPhone"
    }

    /// "Today", "Yesterday", then "Saturday, Dec 6".
    private var days: [(day: Date, title: String, entries: [RecordingEntry])] {
        let calendar = Calendar.current
        var groups: [(day: Date, title: String, entries: [RecordingEntry])] = []
        for entry in film.recordings {
            let day = calendar.startOfDay(for: entry.createdAt)
            if groups.last?.day == day { groups[groups.count - 1].entries.append(entry); continue }
            let title = calendar.isDateInToday(day) ? "Today" : calendar.isDateInYesterday(day) ? "Yesterday"
                : day.formatted(.dateTime.weekday(.wide).month(.abbreviated).day())
            groups.append((day, title, [entry]))
        }
        return groups
    }

    private func run(_ action: RecordingCard.Action, _ entry: RecordingEntry) async {
        note = nil
        switch action {
        case .save:
            await film.save(id: entry.id)
        case .play:
            // Its files are moving into Photos; it plays from there in a moment.
            guard !film.savingIDs.contains(entry.id) else { note = "This video plays as soon as it's in Photos."; return }
            opening = entry.id
            defer { opening = nil }
            if let id = entry.photosAssetID {
                do { playing = Playback(id: entry.id, asset: try await PhotosPlayback.asset(localIdentifier: id), source: nil) }
                catch PhotosPlayback.Failure.missing {
                    await film.refreshRecordings(pruneMissingPhotos: true)
                    titles = preferences.recordingTitles
                    note = PhotosPlayback.Failure.missing.errorDescription
                } catch { note = "Couldn't play that video: \(error.localizedDescription)" }
            } else if let playback = await film.playback(id: entry.id) {
                playing = Playback(id: entry.id, asset: playback.asset, source: playback)
            } else { note = film.message }
        case .share:
            opening = entry.id
            defer { opening = nil }
            if let id = entry.photosAssetID {
                do {
                    let asset = try await PhotosPlayback.asset(localIdentifier: id)
                    guard let url = (asset as? AVURLAsset)?.url else { throw PhotosPlayback.Failure.missing }
                    sharing = url
                } catch PhotosPlayback.Failure.missing {
                    await film.refreshRecordings(pruneMissingPhotos: true)
                    titles = preferences.recordingTitles
                    note = PhotosPlayback.Failure.missing.errorDescription
                } catch { note = "Couldn't share that video: \(error.localizedDescription)" }
            } else if let url = await film.shareableFile(id: entry.id) {
                sharing = url
            } else { note = "Save this video to Photos, then share it from here or from Photos." }
        case .delete:
            if entry.photosAssetID != nil {
                // PhotoKit presents its own native confirmation sheet before deleting from Photos.
                await performDelete(entry)
            } else {
                confirmDelete = entry
            }
        }
    }

    private func performDelete(_ entry: RecordingEntry) async {
        await film.delete(id: entry.id)
        titles = preferences.recordingTitles
    }
}

private struct Playback: Identifiable {
    let id: String
    let asset: AVAsset
    /// Reads the recording's fragments; keep it alive while the asset plays.
    let source: ArchivePlayback?
}

private struct IdentifiedURL: Identifiable {
    let url: URL
    var id: String { url.absoluteString }
}

/// One recording: a picture and what it was, then where its video is, with the one action that
/// state needs. Tapping the picture or the title plays it.
private struct RecordingCard: View {
    enum Action { case play, save, share, delete }

    let entry: RecordingEntry
    /// "Eagles vs Hawks", "Eagles warmup"; nil when the recording has no name.
    let matchTitle: String?
    let state: RecordingRowState
    let opening: Bool
    let deleting: Bool
    let canSave: Bool
    let loadThumbnail: (String) async -> URL?
    let perform: (Action) -> Void
    @State private var thumbnail: UIImage?
    @Environment(\.dynamicTypeSize) private var typeSize

    var body: some View {
        VStack(alignment: .leading, spacing: 0) {
            Button { perform(.play) } label: { summary }
                .buttonStyle(.plain)
                .disabled(state == .unavailable || deleting)
                .accessibilityLabel("Play \(title)")
                .accessibilityIdentifier("recordings.play")
            Rectangle().fill(Theme.line).frame(height: 1).padding(.vertical, 12)
            footer
        }
        .padding(14)
        .background(Theme.surface, in: RoundedRectangle(cornerRadius: 18, style: .continuous))
        .opacity(state == .unavailable ? 0.7 : 1)
        .contextMenu {
            if state != .saving && !deleting {
                if state != .unavailable {
                    Button { perform(.share) } label: { Label("Share", systemImage: "square.and.arrow.up") }
                }
                if canSave {
                    Button(role: .destructive) { perform(.delete) } label: { Label("Delete", systemImage: "trash") }
                }
            }
        }
        .task(id: entry.id) {
            if let url = await loadThumbnail(entry.id), let image = UIImage(contentsOfFile: url.path) {
                thumbnail = await image.byPreparingForDisplay() ?? image
            }
        }
        .accessibilityElement(children: .contain)
        .accessibilityIdentifier("recordings.\(entry.id)")
    }

    private var summary: some View {
        let layout = typeSize.isAccessibilitySize
            ? AnyLayout(VStackLayout(alignment: .leading, spacing: 12))
            : AnyLayout(HStackLayout(alignment: .top, spacing: 14))
        return layout {
            picture
            VStack(alignment: .leading, spacing: 4) {
                Text(title).font(Theme.score(22)).foregroundStyle(Theme.text)
                    .lineLimit(2).minimumScaleFactor(0.8)
                Text(details).font(.footnote).foregroundStyle(Theme.secondary).lineLimit(2)
            }
            .frame(maxWidth: .infinity, alignment: .leading)
        }
        .contentShape(Rectangle())
    }

    private var picture: some View {
        ZStack {
            Theme.line
            if let thumbnail { Image(uiImage: thumbnail).resizable().scaledToFill() }
            else { Image(systemName: "video.fill").font(.title3).foregroundStyle(Theme.secondary) }
            if opening { Theme.scrim; ProgressView().tint(Theme.text) }
        }
        .frame(width: typeSize.isAccessibilitySize ? nil : 128, height: typeSize.isAccessibilitySize ? nil : 72)
        .aspectRatio(16 / 9, contentMode: .fit)
        .clipShape(RoundedRectangle(cornerRadius: 10, style: .continuous))
        .overlay(alignment: .bottomTrailing) {
            if entry.duration > 0 {
                Text(length).font(.caption2.weight(.semibold).monospacedDigit()).foregroundStyle(Theme.text)
                    .padding(.horizontal, 6).padding(.vertical, 3)
                    .background(Theme.scrim, in: RoundedRectangle(cornerRadius: 6, style: .continuous))
                    .padding(5)
            }
        }
        .accessibilityHidden(true)
    }

    @ViewBuilder private var footer: some View {
        HStack(spacing: 10) {
            if deleting {
                HStack(spacing: 8) {
                    ProgressView().tint(Theme.secondary).controlSize(.small)
                    Text("Deleting…").font(.subheadline.weight(.semibold)).foregroundStyle(Theme.muted)
                }
                .accessibilityElement(children: .combine)
                Spacer(minLength: 0)
            } else {
                switch state {
                case .inPhotos:
                    status("In Photos", icon: "checkmark.circle.fill", color: Theme.ok)
                    Spacer(minLength: 0)
                    deleteButton
                    share
                case .saving:
                    HStack(spacing: 8) {
                        ProgressView().tint(Theme.secondary).controlSize(.small)
                        Text("Saving to Photos…").font(.subheadline.weight(.semibold)).foregroundStyle(Theme.muted)
                    }
                    .accessibilityElement(children: .combine)
                    Spacer(minLength: 0)
                case .notSaved:
                    status("Not saved", icon: "exclamationmark.circle.fill", color: Theme.warn)
                    Spacer(minLength: 0)
                    save("Save to Photos")
                    moreMenu
                case .interrupted:
                    status("Interrupted", icon: "exclamationmark.triangle.fill", color: Theme.warn)
                    Spacer(minLength: 0)
                    save("Recover")
                    moreMenu
                case .unavailable:
                    VStack(alignment: .leading, spacing: 2) {
                        status("Can't be read", icon: "xmark.octagon.fill", color: Theme.secondary)
                        if let reason = entry.reason {
                            Text(reason).font(.caption).foregroundStyle(Theme.secondary).lineLimit(3)
                        }
                    }
                    Spacer(minLength: 0)
                    deleteButton
                }
            }
        }
        .frame(minHeight: 44)
    }

    private func status(_ text: String, icon: String, color: Color) -> some View {
        Label {
            Text(text).font(.subheadline.weight(.semibold)).foregroundStyle(Theme.text)
        } icon: {
            Image(systemName: icon).foregroundStyle(color)
        }
        .labelStyle(.titleAndIcon)
        .lineLimit(1)
    }

    private func save(_ title: String) -> some View {
        Button { perform(.save) } label: {
            Text(title).font(.subheadline.weight(.bold)).foregroundStyle(Theme.ground)
                .lineLimit(1).minimumScaleFactor(0.85)
                .padding(.horizontal, 16).frame(minHeight: 40)
                .background(Theme.text, in: Capsule())
        }
        .buttonStyle(.plain)
        .disabled(!canSave)
        .opacity(canSave ? 1 : 0.45)
        .accessibilityIdentifier("recordings.save")
    }

    private var share: some View {
        Button { perform(.share) } label: {
            Image(systemName: "square.and.arrow.up").font(.body.weight(.semibold)).foregroundStyle(Theme.text)
                .frame(width: 44, height: 44)
                .background(Theme.line, in: Circle())
        }
        .buttonStyle(.plain)
        .accessibilityLabel("Share")
        .accessibilityIdentifier("recordings.share")
    }

    private var deleteButton: some View {
        Button { perform(.delete) } label: {
            Image(systemName: "trash").font(.body.weight(.semibold)).foregroundStyle(Theme.secondary)
                .frame(width: 44, height: 44)
                .background(Theme.line, in: Circle())
        }
        .buttonStyle(.plain)
        .disabled(!canSave)
        .opacity(canSave ? 1 : 0.45)
        .accessibilityLabel("Delete")
        .accessibilityIdentifier("recordings.delete")
    }

    private var moreMenu: some View {
        Menu {
            Button { perform(.share) } label: { Label("Share", systemImage: "square.and.arrow.up") }
            if canSave {
                Button(role: .destructive) { perform(.delete) } label: { Label("Delete", systemImage: "trash") }
            }
        } label: {
            Image(systemName: "ellipsis").font(.body.weight(.semibold)).foregroundStyle(Theme.text)
                .frame(width: 44, height: 44)
                .background(Theme.line, in: Circle())
        }
        .accessibilityLabel("More")
        .accessibilityIdentifier("recordings.more")
    }

    private var title: String { matchTitle.map(Self.unbroken) ?? "Recording" }

    /// A score never splits across lines: "RIVERSIDE 0–2 / NORTHSHORE", not "RIVERSIDE 0– / 2".
    private static func unbroken(_ text: String) -> String { text.replacingOccurrences(of: "–", with: "\u{2060}–\u{2060}") }

    /// "8:55 AM · 1080p", plus the space it takes while it's only on this phone.
    private var details: String {
        var parts = [entry.createdAt.formatted(date: .omitted, time: .shortened)]
        if let resolution = entry.resolutionLabel { parts.append(resolution) }
        if state != .inPhotos && entry.byteCount > 0 {
            parts.append(ByteCountFormatter.string(fromByteCount: entry.byteCount, countStyle: .file))
        }
        return parts.joined(separator: " · ")
    }

    private var length: String {
        Duration.seconds(entry.duration.rounded()).formatted(entry.duration >= 3600 ? .time(pattern: .hourMinuteSecond) : .time(pattern: .minuteSecond))
    }
}

struct ActivitySheet: UIViewControllerRepresentable {
    let items: [Any]
    func makeUIViewController(context: Context) -> UIActivityViewController {
        UIActivityViewController(activityItems: items, applicationActivities: nil)
    }
    func updateUIViewController(_ controller: UIActivityViewController, context: Context) {}
}

/// The system player, in any orientation the phone is held.
private struct RecordingPlayer: View {
    let playback: Playback
    @State private var player: AVPlayer?
    @Environment(\.dismiss) private var dismiss
    var body: some View {
        ZStack(alignment: .topTrailing) {
            Color.black.ignoresSafeArea()
            VideoPlayer(player: player).ignoresSafeArea()
            Button { dismiss() } label: {
                Image(systemName: "xmark").font(.headline).frame(width: 44, height: 44).background(Theme.scrim, in: Circle())
            }
            .padding(16)
            .accessibilityLabel("Close")
            .accessibilityIdentifier("recordings.closePlayer")
        }
        .onAppear {
            OrientationLock.allow(.allButUpsideDown)
            try? AVAudioSession.sharedInstance().setCategory(.playback, mode: .moviePlayback)
            try? AVAudioSession.sharedInstance().setActive(true)
            let player = AVPlayer(playerItem: AVPlayerItem(asset: playback.asset))
            self.player = player
            player.play()
        }
        .onDisappear {
            player?.pause(); player = nil
            try? AVAudioSession.sharedInstance().setActive(false, options: .notifyOthersOnDeactivation)
            OrientationLock.set(.portrait, rotateTo: .portrait)
        }
    }
}
