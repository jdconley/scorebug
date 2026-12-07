import Foundation

/// The scope must identify both the canonical server endpoint and the account,
/// using a nonsecret identifier. Never put an authentication token in this record.
public struct PendingMatchCommand: Codable, Equatable, Sendable {
    public let endpointScope: String
    public let command: MatchCommand
    public let originalScorerDeviceId: String

    public init(endpointScope: String, command: MatchCommand, originalScorerDeviceId: String) {
        self.endpointScope = endpointScope
        self.command = command
        self.originalScorerDeviceId = originalScorerDeviceId
    }
}

/// Each store must have one active coordinator owner. A save must atomically
/// replace the previous value, including when clearing with nil, or throw.
/// A thrown save must leave the previous committed value unchanged, so a new
/// coordinator can recover the same uncertainty after process termination.
public protocol PendingCommandStore: Sendable {
    func load() throws -> PendingMatchCommand?
    func save(_ pending: PendingMatchCommand?) throws
}

/// An atomic JSON outbox. Missing files mean empty; malformed/unreadable files
/// throw and are never silently replaced. Use an app-private directory.
public struct JSONFilePendingCommandStore: PendingCommandStore {
    public let url: URL

    typealias FileOperation = AtomicFileOperation
    private let beforeFileOperation: @Sendable (FileOperation, URL) throws -> Void

    public init(url: URL) { self.init(url: url, beforeFileOperation: { _, _ in }) }

    init(url: URL, beforeFileOperation: @escaping @Sendable (FileOperation, URL) throws -> Void) {
        self.url = url
        self.beforeFileOperation = beforeFileOperation
    }

    public func load() throws -> PendingMatchCommand? {
        guard let data = try AtomicFile.read(url) else { return nil }
        return try JSONDecoder().decode(PendingMatchCommand?.self, from: data)
    }

    public func save(_ pending: PendingMatchCommand?) throws {
        try AtomicFile.write(try JSONEncoder().encode(pending), to: url, beforeFileOperation: beforeFileOperation)
    }
}
