import ScorebugCore
import SwiftUI
import UIKit

/// The team's permanent watch link, for the parents in the stands: a large QR code, the link,
/// Share and Copy. Owners change the part after `scorebug.live/`. Side by side in landscape (the
/// camera opens it).
struct WatchLinkSheet: View {
    @ObservedObject var app: AppModel
    let team: TeamMembership
    let base: URL
    let canEdit: Bool
    var startEditing = false
    @StateObject private var model: TeamModel
    @State private var editing = false
    @State private var draft = ""
    @State private var copied = false
    @FocusState private var fieldFocused: Bool
    @Environment(\.dismiss) private var dismiss
    @Environment(\.verticalSizeClass) private var verticalSize

    init(app: AppModel, team: TeamMembership, base: URL, canEdit: Bool, startEditing: Bool = false) {
        self.app = app
        self.team = team
        self.base = base
        self.canEdit = canEdit
        self.startEditing = startEditing
        _model = StateObject(wrappedValue: TeamModel(teamId: team.id))
    }

    /// The team as it is now: a changed link shows at once.
    private var current: TeamMembership { app.teams.first { $0.id == team.id } ?? team }
    private var url: URL { current.watchURL(base: base) }

    var body: some View {
        NavigationStack {
            ScrollView {
                Group {
                    if verticalSize == .compact {
                        HStack(alignment: .center, spacing: 28) {
                            if !editing { code.frame(width: 220) }
                            VStack(spacing: 18) { details }.frame(maxWidth: 420)
                        }
                    } else {
                        VStack(spacing: 22) {
                            if !editing { code.frame(maxWidth: 260) }
                            details
                        }
                        .frame(maxWidth: 440)
                    }
                }
                .padding(.horizontal, 24).padding(.top, 8).padding(.bottom, 24)
                .frame(maxWidth: .infinity)
            }
            .scrollBounceBehavior(.basedOnSize)
            .screenBackground()
            .navigationTitle("Watch link")
            .navigationBarTitleDisplayMode(.inline)
            .toolbar {
                ToolbarItem(placement: .confirmationAction) {
                    Button("Done") { dismiss() }.accessibilityIdentifier("watchLink.done")
                }
            }
        }
        .presentationDetents([.large])
        .presentationDragIndicator(.visible)
        .onAppear { if startEditing, canEdit { beginEditing() } }
    }

    // MARK: Parts

    /// White behind the code, with a quiet zone, so any phone's camera reads it.
    private var code: some View {
        QRCodeImage(text: url.absoluteString)
            .accessibilityLabel("QR code for \(TeamSlug.linkText(url))")
            .padding(16)
            .background(.white, in: RoundedRectangle(cornerRadius: 22, style: .continuous))
            .accessibilityIdentifier("watchLink.qr")
    }

    @ViewBuilder private var details: some View {
        if editing { editor } else { link }
        if !editing {
            HStack(spacing: 10) {
                ShareLink(item: url, subject: WatchLinkText.subject(current.name), message: WatchLinkText.message(current.name, url)) {
                    Label("Share", systemImage: "square.and.arrow.up")
                }
                .buttonStyle(BigButtonStyle(height: 54))
                .accessibilityIdentifier("watchLink.share")
                Button(action: copy) {
                    Label(copied ? "Copied" : "Copy", systemImage: copied ? "checkmark" : "doc.on.doc")
                        .contentTransition(.symbolEffect(.replace))
                }
                .buttonStyle(BigButtonStyle(kind: .surface, height: 54))
                .accessibilityIdentifier("watchLink.copy")
            }
            Text("Parents can bookmark it. It plays whenever the team is live.")
                .font(.footnote).foregroundStyle(Theme.secondary)
                .multilineTextAlignment(.center)
                .fixedSize(horizontal: false, vertical: true)
        }
    }

    /// "scorebug.live/eagles-k3f9x", and Change link for owners.
    private var link: some View {
        VStack(spacing: 8) {
            Text(TeamSlug.linkText(url))
                .font(Theme.score(30)).foregroundStyle(Theme.text)
                .lineLimit(1).minimumScaleFactor(0.55)
                .textSelection(.enabled)
                .accessibilityIdentifier("watchLink.link")
            if canEdit {
                Button(action: beginEditing) {
                    Label("Change link", systemImage: "pencil")
                        .font(.subheadline.weight(.semibold)).foregroundStyle(Theme.muted)
                        .padding(.horizontal, 14).frame(minHeight: 34)
                        .background(Theme.raised, in: Capsule())
                        .frame(minHeight: 44)
                }
                .buttonStyle(.borderless)
                .accessibilityIdentifier("watchLink.change")
            }
        }
    }

    /// "scorebug.live/" then the editable part, checked as the server checks it.
    private var editor: some View {
        VStack(alignment: .leading, spacing: 12) {
            SectionLabel("Change link")
            HStack(spacing: 0) {
                Text(TeamSlug.prefix(base: base)).foregroundStyle(Theme.secondary)
                    .fixedSize()
                TextField("your-team", text: $draft)
                    .foregroundStyle(Theme.text)
                    .textInputAutocapitalization(.never).autocorrectionDisabled()
                    .keyboardType(.asciiCapable)
                    .submitLabel(.done)
                    .focused($fieldFocused)
                    .onSubmit(save)
                    .onChange(of: draft) { _, text in
                        let lower = text.lowercased()
                        if lower != text { draft = lower }
                        model.error = nil
                    }
                    .accessibilityIdentifier("watchLink.field")
                if !draft.isEmpty {
                    Button { draft = ""; model.error = nil } label: {
                        Image(systemName: "xmark.circle.fill").foregroundStyle(Theme.secondary)
                            .frame(width: 28, height: 28)
                    }
                    .buttonStyle(.borderless)
                    .accessibilityLabel("Clear link")
                    .accessibilityIdentifier("watchLink.clear")
                }
            }
            .font(.body.weight(.semibold))
            .fieldStyle()
            .overlay {
                if model.error != nil {
                    RoundedRectangle(cornerRadius: 12, style: .continuous).stroke(Theme.warn, lineWidth: 1.5)
                }
            }
            Text(model.error ?? "Letters, numbers and dashes. The old link stops working.")
                .font(.footnote.weight(model.error == nil ? .regular : .semibold))
                .foregroundStyle(model.error == nil ? Theme.secondary : Theme.warn)
                .fixedSize(horizontal: false, vertical: true)
                .accessibilityIdentifier("watchLink.message")
            HStack(spacing: 10) {
                Button("Cancel") { withAnimation(.snappy(duration: 0.25)) { editing = false }; model.error = nil }
                    .buttonStyle(BigButtonStyle(kind: .surface, height: 52))
                    .accessibilityIdentifier("watchLink.cancel")
                Button(action: save) {
                    if model.busy { ProgressView().tint(Theme.ground) } else { Text("Save") }
                }
                .buttonStyle(BigButtonStyle(height: 52))
                .disabled(model.busy || draft.isEmpty)
                .accessibilityIdentifier("watchLink.save")
            }
            .padding(.top, 4)
        }
    }

    // MARK: Actions

    private func beginEditing() {
        draft = current.slug
        model.error = nil
        withAnimation(.snappy(duration: 0.25)) { editing = true }
        fieldFocused = true
    }

    private func save() {
        Task {
            if await model.setSlug(draft, app: app) {
                fieldFocused = false
                withAnimation(.snappy(duration: 0.25)) { editing = false }
            }
        }
    }

    private func copy() {
        UIPasteboard.general.url = url
        withAnimation { copied = true }
        Task {
            try? await Task.sleep(for: .seconds(2))
            withAnimation { copied = false }
        }
    }
}
