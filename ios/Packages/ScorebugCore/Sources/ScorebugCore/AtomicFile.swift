import Foundation

/// Atomically replaces a small private file: a 0600 temporary sibling, fsynced, then renamed over
/// the target. A thrown write leaves the previous committed file unchanged.
public enum AtomicFile {
    /// The file's bytes, or nil when it does not exist. Any other read failure throws.
    public static func read(_ url: URL) throws -> Data? {
        do { return try Data(contentsOf: url) }
        catch let error as CocoaError where error.code == .fileReadNoSuchFile { return nil }
    }

    public static func write(_ data: Data, to url: URL) throws {
        let directory = url.deletingLastPathComponent()
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true,
                                                attributes: [.posixPermissions: 0o700])
        let temporary = directory.appendingPathComponent(".\(url.lastPathComponent)-\(UUID().uuidString).tmp")
        defer { try? FileManager.default.removeItem(at: temporary) }

        // Prepare a private sibling completely before changing the target.
        // Exclusive creation avoids following any pre-existing temporary path.
        let descriptor = open(temporary.path, O_WRONLY | O_CREAT | O_EXCL, 0o600)
        guard descriptor >= 0 else { throw fileError() }
        let handle = FileHandle(fileDescriptor: descriptor, closeOnDealloc: true)
        do {
            try handle.write(contentsOf: data)
            try handle.synchronize()
            try handle.close()
        } catch {
            try? handle.close()
            throw error
        }
        try FileManager.default.setAttributes([.posixPermissions: 0o600], ofItemAtPath: temporary.path)

        // Same-directory POSIX rename atomically installs the prepared file.
        // This is the last fallible operation: success cannot subsequently be
        // reported as a failure with the old value already gone.
        guard rename(temporary.path, url.path) == 0 else { throw fileError() }
    }

    private static func fileError() -> POSIXError {
        POSIXError(POSIXErrorCode(rawValue: errno) ?? .EIO)
    }
}
