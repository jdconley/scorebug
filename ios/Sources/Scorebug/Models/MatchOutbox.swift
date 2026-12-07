import Foundation
import ScorebugCore

/// The unsent-commands queue, kept per match so a command stuck for one match never holds back
/// another: `<directory>/pending-command-<gameId>.json`, each holding at most one
/// `PendingMatchCommand` (`null` once the server confirmed it). A match's file goes when the
/// schedule (or a guest's read) shows the match ended, since the server's score is then final,
/// and any file untouched for two days goes on the first refresh of a match day.
struct MatchOutbox: Sendable {
    static let prefix = "pending-command-"
    static let staleAfter: TimeInterval = 2 * 24 * 60 * 60

    let directory: URL

    /// Application Support/Scorebug.
    static var standard: MatchOutbox {
        MatchOutbox(directory: FileManager.default.urls(for: .applicationSupportDirectory, in: .userDomainMask)[0]
            .appendingPathComponent("Scorebug", isDirectory: true))
    }

    func store(for gameId: String) -> any PendingCommandStore { JSONFilePendingCommandStore(url: url(for: gameId)) }

    /// The game id, percent-encoded to letters, digits, `-` and `_`, so it can't leave the directory.
    func url(for gameId: String) -> URL {
        var allowed = CharacterSet.alphanumerics
        allowed.insert(charactersIn: "-_")
        let name = gameId.addingPercentEncoding(withAllowedCharacters: allowed) ?? UUID().uuidString
        return directory.appendingPathComponent("\(Self.prefix)\(name).json")
    }

    func clear(_ gameIds: some Sequence<String>) {
        for id in gameIds { try? FileManager.default.removeItem(at: url(for: id)) }
    }

    /// Drops queues untouched for two days: no match runs that long.
    func sweep(now: Date = Date()) {
        let files = (try? FileManager.default.contentsOfDirectory(at: directory, includingPropertiesForKeys: [.contentModificationDateKey])) ?? []
        for file in files where file.lastPathComponent.hasPrefix(Self.prefix) {
            let modified = (try? file.resourceValues(forKeys: [.contentModificationDateKey]))?.contentModificationDate ?? .distantPast
            if now.timeIntervalSince(modified) > Self.staleAfter { try? FileManager.default.removeItem(at: file) }
        }
    }

    /// Every queue file, for a reset.
    func removeAll() {
        let files = (try? FileManager.default.contentsOfDirectory(at: directory, includingPropertiesForKeys: nil)) ?? []
        for file in files where file.lastPathComponent.hasPrefix(Self.prefix) { try? FileManager.default.removeItem(at: file) }
    }
}
