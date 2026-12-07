import ScorebugCore
import SwiftUI
import UIKit

/// Settings › AI agent: how to connect Claude or Muse to Scorebug's MCP server, so it can add a
/// team's matches from a tournament schedule. The agent signs in on the web, which finds an
/// account by Apple or Google and never makes one, so a device account links one first.
struct AgentConnectView: View {
    @ObservedObject var app: AppModel

    static let serverURL = URL(string: "https://scorebug.live/mcp")!
    static let examplePrompt = "Add my team's matches from <tournament link> to Scorebug."

    var body: some View {
        ScrollView {
            VStack(alignment: .leading, spacing: 28) {
                hero
                if deviceOnly { signInFirst }
                server
                steps
                example
            }
            .padding(.horizontal, 20).padding(.top, 8).padding(.bottom, 32)
            .frame(maxWidth: 560).frame(maxWidth: .infinity)
        }
        .screenBackground()
        .navigationTitle("AI agent")
        .navigationBarTitleDisplayMode(.inline)
        .onAppear { app.error = nil }
        .animation(.default, value: deviceOnly)
    }

    /// Known to have no Apple or Google sign-in. Nothing while the account is still loading.
    private var deviceOnly: Bool { app.me?.isDeviceOnly == true }

    private var hero: some View {
        VStack(alignment: .leading, spacing: 8) {
            Text("Add matches from a tournament link").font(Theme.score(32))
                .fixedSize(horizontal: false, vertical: true)
                .accessibilityAddTraits(.isHeader)
            Text("Give your AI agent a tournament schedule link. It finds your team's matches and adds them here.")
                .font(.body).foregroundStyle(Theme.muted).fixedSize(horizontal: false, vertical: true)
        }
        .padding(.top, 8)
    }

    /// A device account has no Apple or Google sign-in for the agent's web sign-in to find.
    private var signInFirst: some View {
        VStack(alignment: .leading, spacing: 12) {
            Label("Sign in first", systemImage: "person.crop.circle.badge.exclamationmark")
                .font(.headline).foregroundStyle(Theme.warn)
                .accessibilityAddTraits(.isHeader)
            Text("Your agent signs in to Scorebug on the web with Apple or Google. This iPhone's account has neither yet.")
                .font(.subheadline).foregroundStyle(Theme.muted).fixedSize(horizontal: false, vertical: true)
            SignInButtons(app: app, type: .continue).padding(.top, 4)
            if let error = app.error {
                Text(error).font(.footnote).foregroundStyle(Theme.warn).fixedSize(horizontal: false, vertical: true)
                    .accessibilityIdentifier("agent.error")
            }
        }
        .padding(16)
        .card(Theme.warn.opacity(0.06))
        .overlay(RoundedRectangle(cornerRadius: 16, style: .continuous).stroke(Theme.warn.opacity(0.35), lineWidth: 1))
        .accessibilityElement(children: .contain)
        .accessibilityIdentifier("agent.signInFirst")
    }

    private var server: some View {
        VStack(alignment: .leading, spacing: 10) {
            SectionLabel("Server URL")
            Text(Self.serverURL.absoluteString)
                .font(.system(.body, design: .monospaced).weight(.medium))
                .lineLimit(1).minimumScaleFactor(0.7)
                .textSelection(.enabled)
                .frame(maxWidth: .infinity, alignment: .leading)
                .padding(.horizontal, 16).frame(minHeight: 56)
                .card()
                .accessibilityIdentifier("agent.url")
            HStack(spacing: 10) {
                CopyButton(text: Self.serverURL.absoluteString, title: "Copy URL", prominent: true)
                    .accessibilityIdentifier("agent.copyURL")
                ShareLink(item: Self.serverURL) {
                    Label("Share", systemImage: "square.and.arrow.up")
                }
                .buttonStyle(BigButtonStyle(kind: .surface, height: 52))
                .accessibilityIdentifier("agent.share")
            }
        }
    }

    private var steps: some View {
        VStack(alignment: .leading, spacing: 10) {
            SectionLabel("Connect")
            VStack(alignment: .leading, spacing: 0) {
                step("Claude", "claude.ai → Settings → Connectors → Add custom connector → paste the URL → Connect, then sign in with Apple or Google.")
                Divider().overlay(Theme.line).padding(.leading, 16)
                step("Muse", "Add the URL as a remote MCP server, then sign in with Apple or Google when it asks.")
            }
            .card()
        }
    }

    private func step(_ agent: String, _ text: String) -> some View {
        VStack(alignment: .leading, spacing: 4) {
            Text(agent).font(Theme.score(22)).accessibilityAddTraits(.isHeader)
            Text(text).font(.subheadline).foregroundStyle(Theme.muted).fixedSize(horizontal: false, vertical: true)
        }
        .frame(maxWidth: .infinity, alignment: .leading)
        .padding(16)
        .accessibilityElement(children: .combine)
    }

    private var example: some View {
        VStack(alignment: .leading, spacing: 10) {
            SectionLabel("Then ask")
            (Text("Add my team's matches from ") + Text("<tournament\u{00A0}link>").foregroundStyle(Theme.warn) + Text(" to Scorebug."))
                .font(.body.weight(.medium)).fixedSize(horizontal: false, vertical: true)
                .textSelection(.enabled)
                .frame(maxWidth: .infinity, alignment: .leading)
                .padding(16)
                .card()
                .accessibilityLabel(Self.examplePrompt)
                .accessibilityIdentifier("agent.prompt")
            CopyButton(text: Self.examplePrompt, title: "Copy prompt")
                .accessibilityIdentifier("agent.copyPrompt")
        }
    }
}

/// Copies `text` and says "Copied" for a moment.
private struct CopyButton: View {
    let text: String
    let title: String
    var prominent = false
    @State private var copied = false
    /// Each tap restarts the "Copied" moment; the task ends with the view.
    @State private var copies = 0

    var body: some View {
        Button {
            UIPasteboard.general.string = text
            UIAccessibility.post(notification: .announcement, argument: "Copied")
            copied = true
            copies += 1
        } label: {
            Label(copied ? "Copied" : title, systemImage: copied ? "checkmark" : "doc.on.doc")
                .contentTransition(.opacity)
        }
        .buttonStyle(BigButtonStyle(kind: prominent ? .primary : .surface, height: 52))
        .animation(.easeOut(duration: 0.15), value: copied)
        .task(id: copies) {
            guard copies > 0 else { return }
            do { try await Task.sleep(for: .seconds(1.5)) } catch { return }
            copied = false
        }
    }
}
