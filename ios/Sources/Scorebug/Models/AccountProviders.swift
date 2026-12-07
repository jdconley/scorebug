import Foundation
import ScorebugCore

/// Opens the Google sign-in page and returns the `scorebug://auth` callback URL.
/// `ASWebAuthenticationSession` in the app; a fake in tests.
@MainActor protocol SignInBrowser {
    /// Throws `SignInBrowserError.cancelled` when the person closes the sheet.
    func open(_ url: URL, callbackScheme: String) async throws -> URL
}

enum SignInBrowserError: Error { case cancelled, unavailable }

/// Proves to the server that a device account comes from the real app on a real iPhone:
/// `DCAppAttestService` in the app; a fake in tests.
@MainActor protocol DeviceAttester {
    /// A new App Attest key (its base64 key ID) and Apple's attestation of it, whose client
    /// data hash is SHA-256 of `challenge`.
    func attest(challenge: String) async throws -> (keyId: String, attestation: Data)
}

/// The Sign in with Apple sheet: `ASAuthorizationController` in the app; a fake in tests.
@MainActor protocol AppleSignInSheet {
    /// `hashed` is `AppleNonce.make().hashed`. Throws `SignInBrowserError.cancelled` when
    /// the person closes the sheet.
    func signIn(nonce hashed: String) async throws -> AppleCredential
}
