import ScorebugCore
import SwiftUI
import UIKit

/// Type or paste a code: K7P-4QX scores one match someone else is filming, ABCD-EFGH is a
/// team invite. Neither needs a sign-in; a team asks for the name teammates will see.
struct JoinSheet: View {
    @ObservedObject var app: AppModel
    @State private var code = ""
    @State private var name = ""
    @FocusState private var focus: Field?
    private enum Field { case code, name }
    @Environment(\.dismiss) private var dismiss

    var body: some View {
        NavigationStack {
            ScrollView {
                VStack(alignment: .leading, spacing: 18) {
                    Text("Enter the code from a team invite. Helping score a match? Ask the person filming to tap Invite scorer and read you its code.")
                        .foregroundStyle(Theme.muted).fixedSize(horizontal: false, vertical: true)
                    SectionLabel("Code")
                    TextField("K7P-4QX", text: Binding(get: { code }, set: { code = Self.format($0) }))
                        .font(Theme.score(34)).kerning(4)
                        .multilineTextAlignment(.center)
                        .textInputAutocapitalization(.characters).autocorrectionDisabled()
                        .focused($focus, equals: .code)
                        .fieldStyle()
                        .accessibilityIdentifier("join.code")
                    Button { paste() } label: { Label("Paste invite link", systemImage: "doc.on.clipboard") }
                        .foregroundStyle(Theme.muted).frame(minHeight: 44)
                    if asksName {
                        SectionLabel("Your name")
                        TextField("Sam Lee", text: $name)
                            .textContentType(.name).textInputAutocapitalization(.words)
                            .focused($focus, equals: .name)
                            .submitLabel(.join)
                            .onSubmit { if canSubmit { Task { await submit(code) } } }
                            .fieldStyle()
                            .accessibilityIdentifier("join.name")
                        Text("Your teammates see this name.").font(.footnote).foregroundStyle(Theme.secondary)
                    }
                    if let error = app.error {
                        Text(error).font(.callout).foregroundStyle(Theme.warn).accessibilityIdentifier("join.error")
                    }
                    Button {
                        Task { await submit(code) }
                    } label: {
                        if app.busy { ProgressView().tint(Theme.ground) } else { Text(isTeamCode ? "Join team" : "Join and score") }
                    }
                    .buttonStyle(BigButtonStyle())
                    .disabled(!canSubmit || app.busy)
                    .accessibilityIdentifier("join.submit")
                }
                .padding(20)
            }
            .screenBackground()
            .navigationTitle("Join with a code")
            .navigationBarTitleDisplayMode(.inline)
            .toolbar { ToolbarItem(placement: .cancellationAction) { Button("Cancel") { app.error = nil; dismiss() } } }
            .onAppear { app.error = nil; focus = .code }
            .animation(.default, value: asksName)
            // A whole team code typed: on to the name.
            .onChange(of: asksName) { _, asks in if asks, focus == .code { focus = .name } }
        }
    }

    private var isTeamCode: Bool { TeamInviteCode.normalize(code) != nil }
    private var isValid: Bool { InviteCode.normalize(code) != nil || isTeamCode }
    private var asksName: Bool { isTeamCode && app.needsName }
    private var canSubmit: Bool {
        isValid && (!asksName || !name.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty)
    }

    private func submit(_ text: String) async {
        if await app.join(text: text, name: asksName ? name : nil) { dismiss() }
    }

    /// Puts a pasted link's or code's code in the field, to join with a tap.
    private func paste() {
        let text = UIPasteboard.general.string ?? ""
        let pasted: String?
        switch ScorebugLink(string: text, hosts: app.linkHosts) {
        case .teamInvite(let code)?, .matchJoin(let code)?: pasted = code
        case nil: pasted = InviteCode.normalize(text) ?? TeamInviteCode.normalize(text)
        }
        guard let pasted else {
            app.error = "Copy the invite link or the code first."
            return
        }
        app.error = nil
        code = Self.format(pasted)
        focus = asksName ? .name : nil
    }

    /// "ABC-DEF" for a six-character match code, "ABCD-EFGH" for an eight-character team code.
    static func format(_ input: String) -> String {
        let raw = String(input.uppercased().filter { InviteCode.alphabet.contains($0) }.prefix(TeamInviteCode.length))
        if raw.count > 6 { return "\(raw.prefix(4))-\(raw.dropFirst(4))" }
        return raw.count > 3 ? "\(raw.prefix(3))-\(raw.dropFirst(3))" : raw
    }
}
