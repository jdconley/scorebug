import Foundation
import Security

/// This phone's claim on its team's camera, kept so a relaunch resumes it rather than taking the
/// camera back from a phone that took over meanwhile. The publish URL is never saved.
struct SavedCameraClaim: Codable, Equatable {
    var endpoint: String
    var sessionToken: String
    var teamId: String
    var deviceId: String
    var epoch: Int

    func matches(_ access: TeamAccess) -> Bool {
        endpoint == access.endpoint && sessionToken == access.token && teamId == access.teamId && deviceId == access.deviceId
    }
}

protocol CameraClaimStorage {
    func load() throws -> SavedCameraClaim?
    /// Nil forgets the claim.
    func save(_ claim: SavedCameraClaim?) throws
}

/// The device-only Keychain.
struct CameraClaimKeychain: CameraClaimStorage {
    struct Failure: Error { let status: OSStatus }
    private let query: [String: Any] = [kSecClass as String: kSecClassGenericPassword,
        kSecAttrService as String: "live.scorebug.capture.setup", kSecAttrAccount as String: "native-capture"]

    func load() throws -> SavedCameraClaim? {
        var result: CFTypeRef?
        let status = SecItemCopyMatching(query.merging([kSecReturnData as String: true, kSecMatchLimit as String: kSecMatchLimitOne]) { _, new in new } as CFDictionary, &result)
        if status == errSecItemNotFound { return nil }
        guard status == errSecSuccess, let data = result as? Data else { throw Failure(status: status) }
        // A claim this build can't read is no claim: the camera screen claims again.
        return try? JSONDecoder().decode(SavedCameraClaim.self, from: data)
    }

    func save(_ claim: SavedCameraClaim?) throws {
        guard let claim else {
            let status = SecItemDelete(query as CFDictionary)
            guard status == errSecSuccess || status == errSecItemNotFound else { throw Failure(status: status) }
            return
        }
        let attributes: [String: Any] = [kSecValueData as String: try JSONEncoder().encode(claim),
            kSecAttrAccessible as String: kSecAttrAccessibleAfterFirstUnlockThisDeviceOnly]
        var status = SecItemUpdate(query as CFDictionary, attributes as CFDictionary)
        if status == errSecItemNotFound { status = SecItemAdd(query.merging(attributes) { _, new in new } as CFDictionary, nil) }
        guard status == errSecSuccess else { throw Failure(status: status) }
    }
}
