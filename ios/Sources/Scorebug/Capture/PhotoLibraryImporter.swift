import Foundation
import os
import Photos

/// Puts a finished video into Photos.
protocol PhotoLibraryImporting: Sendable {
    /// Asks for add access (the first time); throws `PhotoImportError.accessDenied` without it.
    func authorize() async throws
    /// Moves the file at `url` into the library under `fileName` and returns the new asset's local
    /// identifier. The file is gone once this returns.
    func importVideo(movingFileAt url: URL, fileName: String) async throws -> String
}

enum PhotoImportError: Error, LocalizedError {
    case accessDenied
    case noAsset

    var errorDescription: String? {
        switch self {
        case .accessDenied: return "Scorebug isn't allowed to add to Photos."
        case .noAsset: return "Photos didn't create the video."
        }
    }
}

/// PhotoKit with add-only access. The file is moved, not copied, so a whole match lands in Photos
/// in well under a second with no second copy on the phone.
struct PhotoLibraryImporter: PhotoLibraryImporting {
    private static let log = Logger(subsystem: "live.scorebug", category: "recordings")

    func authorize() async throws {
        guard await PHPhotoLibrary.requestAuthorization(for: .addOnly) == .authorized else { throw PhotoImportError.accessDenied }
    }

    func importVideo(movingFileAt url: URL, fileName: String) async throws -> String {
        try await authorize()
        let started = ContinuousClock.now
        let created = CreatedAsset()
        try await PHPhotoLibrary.shared().performChanges {
            let options = PHAssetResourceCreationOptions()
            options.shouldMoveFile = true
            options.originalFilename = fileName
            let request = PHAssetCreationRequest.forAsset()
            request.addResource(with: .video, fileURL: url, options: options)
            created.identifier = request.placeholderForCreatedAsset?.localIdentifier
        }
        guard let identifier = created.identifier else { throw PhotoImportError.noAsset }
        let elapsed = ContinuousClock.now - started
        Self.log.notice("Saved to Photos in \(elapsed.milliseconds, privacy: .public) ms")
        return identifier
    }
}

/// Carries the placeholder's identifier out of the change block.
private final class CreatedAsset: @unchecked Sendable {
    private let lock = NSLock()
    private var stored: String?
    var identifier: String? {
        get { lock.withLock { stored } }
        set { lock.withLock { stored = newValue } }
    }
}

private extension Duration {
    var milliseconds: Int64 { components.seconds * 1000 + components.attoseconds / 1_000_000_000_000_000 }
}
