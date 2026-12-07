import ScorebugCore
import SwiftUI

/// What the camera phone sees, a few frames a second, for a scorer who can't see it from the
/// bench. Shut, it is one row; open, the picture (no taller than 180 pt, so the score halves keep
/// their room on the smallest phone) with how fresh it is, and Watch stream while live. It asks
/// for frames only while open and on screen.
struct CameraPreviewPanel: View {
    @ObservedObject var model: CameraPreviewModel
    /// The phone that is the camera, named on the shut row.
    let cameraName: String?
    let canWatch: Bool
    let watch: () -> Void
    @AppStorage("scorer.previewOpen") private var open = false

    var body: some View {
        Group {
            if open { picture } else { shutRow }
        }
        .task(id: open) { if open { await model.run() } }
    }

    // MARK: Shut

    /// "▶ Camera            Riley's iPhone ⌄"
    private var shutRow: some View {
        Button { toggle() } label: {
            HStack(spacing: 10) {
                Image(systemName: "video.fill").font(.system(size: 13, weight: .semibold))
                    .foregroundStyle(Theme.secondary).frame(width: 18).accessibilityHidden(true)
                Text("Camera").font(.subheadline.weight(.semibold)).foregroundStyle(Theme.text)
                Spacer(minLength: 8)
                if let cameraName {
                    Text(cameraName).font(.subheadline).foregroundStyle(Theme.secondary)
                        .lineLimit(1).truncationMode(.middle)
                }
                Image(systemName: "chevron.down").font(.footnote.weight(.bold)).foregroundStyle(Theme.secondary)
                    .accessibilityHidden(true)
            }
            .padding(.horizontal, 14).frame(height: 44)
            .background(Theme.surface, in: RoundedRectangle(cornerRadius: 14, style: .continuous))
            .contentShape(Rectangle())
        }
        .buttonStyle(.borderless)
        .accessibilityLabel("Camera")
        .accessibilityValue(cameraName ?? "")
        .accessibilityHint("Shows what the camera sees")
        .accessibilityIdentifier("scorer.preview.open")
    }

    // MARK: Open

    private var picture: some View {
        let frame = CappedWidescreen(maxHeight: 180)
        return frame {
            Color.black
                .overlay {
                    if let image = model.image {
                        Image(uiImage: image).resizable().scaledToFill()
                            .accessibilityLabel("The camera's picture")
                            .accessibilityIdentifier("scorer.preview.image")
                    } else if model.state == .noCamera {
                        Label("No picture from the camera", systemImage: "video.slash")
                            .font(.subheadline.weight(.medium)).foregroundStyle(Theme.secondary)
                            .accessibilityIdentifier("scorer.preview.none")
                    } else {
                        ProgressView().tint(Theme.secondary)
                    }
                }
                .clipped()
                .overlay(alignment: .topLeading) { age.padding(10) }
                .overlay(alignment: .topTrailing) { shutButton.padding(4) }
                .overlay(alignment: .bottomTrailing) {
                    if canWatch { watchButton.padding(10) }
                }
        }
        .clipShape(RoundedRectangle(cornerRadius: 14, style: .continuous))
        .overlay { RoundedRectangle(cornerRadius: 14, style: .continuous).stroke(Theme.line, lineWidth: 1) }
    }

    /// "● Live", or "3 s ago" once the picture is older than 2 s.
    @ViewBuilder private var age: some View {
        if model.state == .showing, let capturedAt = model.capturedAt {
            TimelineView(.periodic(from: .now, by: 1)) { context in
                let seconds = Int(context.date.timeIntervalSince(capturedAt).rounded(.down))
                HStack(spacing: 6) {
                    if seconds <= 2 { StatusDot(color: Theme.ok) }
                    Text(seconds <= 2 ? "Live" : "\(seconds) s ago").monospacedDigit()
                }
                .font(.footnote.weight(.semibold)).foregroundStyle(Theme.text)
                .padding(.horizontal, 10).frame(height: 26)
                .background(Theme.scrim, in: Capsule())
                .accessibilityElement(children: .combine)
                .accessibilityIdentifier("scorer.preview.age")
            }
        }
    }

    private var shutButton: some View {
        Button { toggle() } label: {
            Image(systemName: "chevron.up").font(.footnote.weight(.bold)).foregroundStyle(Theme.text)
                .frame(width: 30, height: 30).background(Theme.scrim, in: Circle())
                .frame(width: 44, height: 44).contentShape(Rectangle())
        }
        .buttonStyle(.borderless)
        .accessibilityLabel("Hide camera")
        .accessibilityIdentifier("scorer.preview.close")
    }

    private var watchButton: some View {
        Button(action: watch) {
            Label("Watch stream", systemImage: "play.fill")
                .font(.footnote.weight(.bold)).foregroundStyle(Theme.ground)
                .padding(.horizontal, 12).frame(height: 32)
                .background(Theme.text, in: Capsule())
                .frame(minHeight: 44).contentShape(Rectangle())
        }
        .buttonStyle(.borderless)
        .accessibilityHint("Plays the stream as viewers see it")
        .accessibilityIdentifier("scorer.preview.watch")
    }

    private func toggle() { withAnimation(.snappy(duration: 0.25)) { open.toggle() } }
}

/// The full width, 16:9, but no taller than `maxHeight` (the picture is cropped to fit).
private struct CappedWidescreen: Layout {
    let maxHeight: CGFloat

    func sizeThatFits(proposal: ProposedViewSize, subviews: Subviews, cache: inout ()) -> CGSize {
        let width = proposal.width ?? 320
        return CGSize(width: width, height: min(width * 9 / 16, maxHeight))
    }

    func placeSubviews(in bounds: CGRect, proposal: ProposedViewSize, subviews: Subviews, cache: inout ()) {
        for subview in subviews { subview.place(at: bounds.origin, proposal: ProposedViewSize(bounds.size)) }
    }
}
