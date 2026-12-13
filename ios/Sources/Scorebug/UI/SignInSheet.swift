import AuthenticationServices
import ScorebugCore
import SwiftUI

/// Sign in from Welcome: for someone whose teams are on another phone, or who wants to keep
/// this phone's. Whatever this phone already has comes along.
struct SignInSheet: View {
    @ObservedObject var app: AppModel
    @Environment(\.dismiss) private var dismiss

    var body: some View {
        NavigationStack {
            ScrollView {
                VStack(alignment: .leading, spacing: 16) {
                    Text("Your teams follow your account, on this phone and any other.")
                        .foregroundStyle(Theme.muted).fixedSize(horizontal: false, vertical: true)
                    SignInButtons(app: app) { dismiss() }
                    if let error = app.error {
                        Text(error).font(.callout).foregroundStyle(Theme.warn)
                            .fixedSize(horizontal: false, vertical: true)
                            .accessibilityIdentifier("signIn.error")
                    }
                    Text("Teammates see your name. With Apple you can hide your email.")
                        .font(.footnote).foregroundStyle(Theme.secondary).fixedSize(horizontal: false, vertical: true)
                }
                .padding(.horizontal, 20).padding(.vertical, 8)
            }
            .screenBackground()
            .navigationTitle("Sign in to Scorebug Live")
            .toolbar { ToolbarItem(placement: .cancellationAction) { Button("Cancel") { app.error = nil; dismiss() } } }
            .navigationBarTitleDisplayMode(.inline)
            .onAppear { app.error = nil }
        }
    }
}

/// Sign in with Apple, then Google. `done` runs once a sign-in has finished on this phone.
/// In a List, give each provider its own row (`providers`), so a tap reaches one button.
struct SignInButtons: View {
    @ObservedObject var app: AppModel
    var type: ASAuthorizationAppleIDButton.ButtonType = .signIn
    var providers: [IdentityProvider] = IdentityProvider.allCases
    var done: () -> Void = {}

    var body: some View {
        VStack(spacing: 12) {
            if providers.contains(.apple) {
                AppleSignInButton(type: type) { run { await app.signInWithApple() } }
                    .frame(height: 56)
                    .accessibilityIdentifier("signIn.apple")
            }
            if providers.contains(.google) { google }
        }
        .disabled(app.busy)
    }

    private var google: some View {
        Button { run { await app.signInWithGoogle() } } label: {
            if app.busy { ProgressView().tint(Theme.text) } else {
                HStack(spacing: 10) {
                    GoogleMark()
                    Text(type == .continue ? "Continue with Google" : "Sign in with Google")
                }
            }
        }
        .buttonStyle(BigButtonStyle(kind: .surface, height: 56))
        .accessibilityIdentifier("signIn.google")
    }

    private func run(_ signIn: @escaping () async -> Void) {
        let before = app.account?.token
        Task {
            await signIn()
            if app.error == nil, let after = app.account?.token, after != before { done() }
        }
    }
}
