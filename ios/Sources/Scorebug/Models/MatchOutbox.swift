import Foundation
import ScorebugCore

/// Where the scoring phone keeps what the server hasn't heard yet: an operation log per match,
/// `<directory>/oplog-<gameId>.json`, so a queue stuck for one match never holds back another,
/// beside each team's last schedule (`schedules`).
///
/// Every model in the process gets its logs here, so a match has one `OperationLog` however many
/// screens show it. A log goes once the server shows its match ended with nothing queued and no
/// notice unread; any log untouched for two days goes on the process's first refresh of a match day.
/// Files from before the log (`pending-command-*.json`) are never read.
@MainActor final class MatchOutbox {
    static let prefix = "oplog-"
    static let staleAfter: TimeInterval = 2 * 24 * 60 * 60

    /// Application Support/Scorebug, for the whole app.
    nonisolated static let standard = MatchOutbox(directory: FileManager.default.urls(for: .applicationSupportDirectory, in: .userDomainMask)[0]
        .appendingPathComponent("Scorebug", isDirectory: true))

    let directory: URL
    var schedules: ScheduleCache { ScheduleCache(directory: directory) }
    private var logs: [String: (log: OperationLog, scope: String, credentials: ScoringCredentials)] = [:]
    private var swept = false

    nonisolated init(directory: URL) { self.directory = directory }

    /// This process's log for the match, opened on first use (`client` is only made then). Every
    /// call hands the log the caller's current access, so a new session token is used from then on.
    /// A different endpoint or device gets a log of its own, which refuses a file made for another
    /// (`scopeMismatch`) rather than use it.
    func log(for gameId: String, endpoint: String, deviceId: String, source: ScoringCredentials.Source,
             client: @autoclosure () -> MatchHTTPClient) -> OperationLog {
        let scope = "\(endpoint)|\(deviceId)"
        if let open = logs[gameId], open.scope == scope {
            open.credentials.use(source)
            return open.log
        }
        let client = client()
        let credentials = ScoringCredentials(source, client: client)
        let log = OperationLog(client: client, credentials: credentials, gameId: gameId, deviceId: deviceId,
                               endpointScope: scope, store: JSONFileOperationLogStore(url: url(for: gameId)))
        logs[gameId] = (log, scope, credentials)
        return log
    }

    /// The match has a log, open or on disk.
    func hasLog(_ gameId: String) -> Bool {
        logs[gameId] != nil || FileManager.default.fileExists(atPath: url(for: gameId).path)
    }

    func url(for gameId: String) -> URL { Self.file(Self.prefix, gameId, in: directory) }

    /// `<directory>/<prefix><id>.json`, the id percent-encoded to letters, digits, `-` and `_` so it
    /// can't leave the directory.
    nonisolated static func file(_ prefix: String, _ id: String, in directory: URL) -> URL {
        var allowed = CharacterSet.alphanumerics
        allowed.insert(charactersIn: "-_")
        let name = id.addingPercentEncoding(withAllowedCharacters: allowed) ?? UUID().uuidString
        return directory.appendingPathComponent("\(prefix)\(name).json")
    }

    /// Drops the logs of these ended matches unless something waits in them: the server's score is
    /// final, but queued changes still go (and come back refused) and a notice stays until read.
    /// Only a log read from disk that shows nothing waiting goes: an unreadable one is kept.
    func clear(ended gameIds: [String]) {
        for id in gameIds where hasLog(id) {
            // The file is the log's committed record: the log saves before it changes its memory.
            guard let record = try? JSONFileOperationLogStore(url: url(for: id)).load() else {
                if !FileManager.default.fileExists(atPath: url(for: id).path) { logs[id] = nil }
                continue
            }
            guard record.pending.isEmpty, record.creation == nil, record.discarded == nil else { continue }
            logs[id] = nil
            try? FileManager.default.removeItem(at: url(for: id))
        }
    }

    /// Drops logs untouched for two days (no match runs that long), once per process.
    func sweepOnce(now: Date = Date()) {
        guard !swept else { return }
        swept = true
        let open = Set(logs.keys.map { url(for: $0).lastPathComponent })
        for file in files() where file.lastPathComponent.hasPrefix(Self.prefix) && !open.contains(file.lastPathComponent) {
            let modified = (try? file.resourceValues(forKeys: [.contentModificationDateKey]))?.contentModificationDate ?? .distantPast
            if now.timeIntervalSince(modified) > Self.staleAfter { try? FileManager.default.removeItem(at: file) }
        }
    }

    /// Reopen logs with the next account session. Queued scores stay on disk.
    func releaseSession() { logs.removeAll() }

    /// Every log and cached schedule, for a reset.
    func removeAll() {
        logs = [:]
        for file in files() where file.lastPathComponent.hasPrefix(Self.prefix) || file.lastPathComponent.hasPrefix(ScheduleCache.prefix) {
            try? FileManager.default.removeItem(at: file)
        }
    }

    private func files() -> [URL] {
        (try? FileManager.default.contentsOfDirectory(at: directory, includingPropertiesForKeys: [.contentModificationDateKey])) ?? []
    }
}
