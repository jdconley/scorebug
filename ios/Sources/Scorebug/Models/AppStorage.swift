import Foundation
import ScorebugCore
import Security

/// The signed-in person and their Scorebug session token (revocable, kept in the Keychain).
struct Account: Codable, Equatable {
    var token: String
    var person: Person
}

/// What a team member's phone needs for a team's match routes.
struct TeamAccess: Equatable {
    var endpoint: String
    var token: String
    var teamId: String
    var deviceId: String
}

/// One match this phone scores with a score credential: joined with a match code (restored
/// after a relaunch), or a team match on the scorer or camera screen.
struct MatchSession: Codable, Equatable {
    var endpoint: String
    var credential: MatchCredential
    var layout: CourtLayout
    var startedAt: Date
}

/// The screen to reopen after a relaunch. Team routes keep only the team: the access is rebuilt
/// from the account, so a newer session token is always the one used.
enum SavedRoute: Codable, Equatable {
    case scorer(teamId: String)
    case camera(teamId: String)
    case guest(MatchSession)
}

/// Small secrets in the device-only Keychain. Tests use `MemorySecureStore`.
protocol SecureStore: AnyObject {
    func data(for key: String) throws -> Data?
    func set(_ data: Data?, for key: String) throws
}

extension SecureStore {
    func value<T: Decodable>(_ type: T.Type, for key: String) throws -> T? {
        try data(for: key).map { try JSONDecoder().decode(T.self, from: $0) }
    }
    func setValue<T: Encodable>(_ value: T?, for key: String) throws {
        try set(value.map { try JSONEncoder().encode($0) }, for: key)
    }
}

enum StoreKey {
    static let account = "account"
    /// The scorer, camera or match-code screen this phone was on.
    static let route = "route"
    /// This install's device ID for match credentials, kept across sign-outs.
    static let deviceId = "device-id"
}

struct SecureStoreError: Error, Equatable { let status: Int32 }

final class KeychainStore: SecureStore {
    private let service: String
    init(service: String = "live.scorebug.app") { self.service = service }

    private func query(_ key: String) -> [String: Any] {
        [kSecClass as String: kSecClassGenericPassword, kSecAttrService as String: service, kSecAttrAccount as String: key]
    }

    func data(for key: String) throws -> Data? {
        var item: CFTypeRef?
        var request = query(key)
        request[kSecReturnData as String] = true
        request[kSecMatchLimit as String] = kSecMatchLimitOne
        let status = SecItemCopyMatching(request as CFDictionary, &item)
        if status == errSecItemNotFound { return nil }
        guard status == errSecSuccess, let data = item as? Data else { throw SecureStoreError(status: status) }
        return data
    }

    func set(_ data: Data?, for key: String) throws {
        guard let data else {
            let status = SecItemDelete(query(key) as CFDictionary)
            guard status == errSecSuccess || status == errSecItemNotFound else { throw SecureStoreError(status: status) }
            return
        }
        let attributes: [String: Any] = [kSecValueData as String: data,
                                         kSecAttrAccessible as String: kSecAttrAccessibleAfterFirstUnlockThisDeviceOnly]
        var status = SecItemUpdate(query(key) as CFDictionary, attributes as CFDictionary)
        if status == errSecItemNotFound {
            status = SecItemAdd(query(key).merging(attributes) { _, new in new } as CFDictionary, nil)
        }
        guard status == errSecSuccess else { throw SecureStoreError(status: status) }
    }
}

final class MemorySecureStore: SecureStore {
    var values: [String: Data] = [:]
    var failWrites = false
    func data(for key: String) throws -> Data? { values[key] }
    func set(_ data: Data?, for key: String) throws {
        if failWrites { throw SecureStoreError(status: -1) }
        values[key] = data
    }
}

/// Non-secret preferences: the last match editor, the camera and (Debug) the server.
final class AppPreferences {
    private let defaults: UserDefaults
    init(defaults: UserDefaults = .standard) { self.defaults = defaults }

    private func read<T: Decodable>(_ key: String) -> T? {
        defaults.data(forKey: key).flatMap { try? JSONDecoder().decode(T.self, from: $0) }
    }
    private func write<T: Encodable>(_ value: T?, _ key: String) {
        defaults.set(value.flatMap { try? JSONEncoder().encode($0) }, forKey: key)
    }

    var lastDraft: NewMatchDraft? {
        get { read("scorebug.lastDraft") }
        set { write(newValue, "scorebug.lastDraft") }
    }
    var cameraSettings: CameraSettings {
        get { read("scorebug.camera") ?? CameraSettings() }
        set { write(newValue, "scorebug.camera") }
    }
    /// The account had a team at the last `/v1/me`, so a relaunch opens Home, not Welcome.
    var hasTeams: Bool {
        get { defaults.bool(forKey: "scorebug.hasTeams") }
        set { defaults.set(newValue, forKey: "scorebug.hasTeams") }
    }
    /// The team Home showed last, for a person on more than one.
    var scheduleTeamId: String? {
        get { defaults.string(forKey: "scorebug.scheduleTeamId") }
        set { defaults.set(newValue, forKey: "scorebug.scheduleTeamId") }
    }
    /// The live screen has shown how it works once.
    var sawLiveTutorial: Bool {
        get { defaults.bool(forKey: "scorebug.sawLiveTutorial") }
        set { defaults.set(newValue, forKey: "scorebug.sawLiveTutorial") }
    }
    /// Debug builds only: another server for local development, like http://localhost:8787.
    var serverOverride: String? {
        get { defaults.string(forKey: "scorebug.serverOverride") }
        set { defaults.set(newValue, forKey: "scorebug.serverOverride") }
    }
    /// Recording ID → what it's called ("Eagles vs Hawks", "Eagles warmup"), for Photos and the
    /// Recordings list.
    var recordingTitles: [String: String] {
        get { read("scorebug.recordingTitles") ?? [:] }
        set { write(newValue, "scorebug.recordingTitles") }
    }
    /// App Store review prompt milestones and cooldown state.
    var reviewPromptState: ReviewPromptState {
        get { read("scorebug.reviewPrompt") ?? ReviewPromptState() }
        set { write(newValue, "scorebug.reviewPrompt") }
    }
}
