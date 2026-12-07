import Foundation

/// Persists the operation log. Each store has one active `OperationLog` owner. A save must
/// atomically replace the previous record or throw, leaving the previous record unchanged.
public protocol OperationLogStore: Sendable {
    func load() throws -> OperationLogRecord?
    func save(_ record: OperationLogRecord) throws
}

/// An atomic JSON operation log. A missing file means no log; a malformed or unreadable file
/// throws and is never silently replaced. Use an app-private directory.
public struct JSONFileOperationLogStore: OperationLogStore {
    public let url: URL

    public init(url: URL) { self.url = url }

    public func load() throws -> OperationLogRecord? {
        guard let data = try AtomicFile.read(url) else { return nil }
        return try JSONDecoder().decode(OperationLogRecord.self, from: data)
    }

    public func save(_ record: OperationLogRecord) throws {
        try AtomicFile.write(try JSONEncoder().encode(record), to: url)
    }
}
