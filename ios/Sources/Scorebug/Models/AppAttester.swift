#if os(iOS)
import CryptoKit
import DeviceCheck
import Foundation

/// App Attest: a new key in the Secure Enclave, and Apple's attestation that it belongs to this
/// app on a genuine iPhone. The server checks it before making a device account.
@MainActor final class AppAttester: DeviceAttester {
    enum Failure: Error { case unsupported }

    func attest(challenge: String) async throws -> (keyId: String, attestation: Data) {
        let clientDataHash = Data(SHA256.hash(data: Data(challenge.utf8)))
        #if DEBUG && targetEnvironment(simulator)
        // The Simulator has no App Attest. The local dev Worker accepts any attestation.
        let keyId = Data((0..<32).map { _ in UInt8.random(in: .min ... .max) }).base64EncodedString()
        return (keyId, clientDataHash)
        #else
        let service = DCAppAttestService.shared
        guard service.isSupported else { throw Failure.unsupported }
        let keyId = try await service.generateKey()
        let attestation = try await service.attestKey(keyId, clientDataHash: clientDataHash)
        return (keyId, attestation)
        #endif
    }
}
#endif
