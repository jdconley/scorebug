import Foundation
import os
import Photos

/// Puts a finished video into Photos, checks whether saved videos are still there, and deletes them.
protocol PhotoLibraryImporting: Sendable {
    /// Asks for add access (the first time); throws `PhotoImportError.accessDenied` without it.
    func authorize() async throws
    /// Moves the file at `url` into the library under `fileName` and returns the new asset's local
    /// identifier. The file is gone once this returns.
    func importVideo(movingFileAt url: URL, fileName: String) async throws -> String
    /// Returns the subset of `identifiers` still present in Photos, or `nil` when Scorebug doesn't
    /// already have read access (never prompts).
    func existingAssetIDs(in identifiers: [String]) async -> Set<String>?
    /// Deletes the Photos asset with `localIdentifier`. Succeeds silently if it is already gone.
    func deleteAsset(localIdentifier: String) async throws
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

enum PhotoDeleteError: Error, LocalizedError, Equatable {
    case accessDenied
    case cancelled

    var errorDescription: String? {
        switch self {
        case .accessDenied: return "Allow Scorebug to access Photos in Settings to delete videos."
        case .cancelled: return "Deletion was cancelled."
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

    func existingAssetIDs(in identifiers: [String]) async -> Set<String>? {
        guard !identifiers.isEmpty else { return [] }
        let status = PHPhotoLibrary.authorizationStatus(for: .readWrite)
        guard status == .authorized || status == .limited else { return nil }
        let fetched = PHAsset.fetchAssets(withLocalIdentifiers: identifiers, options: nil)
        var present: Set<String> = []
        present.reserveCapacity(fetched.count)
        fetched.enumerateObjects { asset, _, _ in
            present.insert(asset.localIdentifier)
        }
        return present
    }

    func deleteAsset(localIdentifier: String) async throws {
        let access = await PHPhotoLibrary.requestAuthorization(for: .readWrite)
        guard access == .authorized || access == .limited else { throw PhotoDeleteError.accessDenied }
        let fetched = PHAsset.fetchAssets(withLocalIdentifiers: [localIdentifier], options: nil)
        guard fetched.count > 0 else { return }
        do {
            try await PHPhotoLibrary.shared().performChanges {
                PHAssetChangeRequest.deleteAssets(fetched)
            }
        } catch let error as PHPhotosError where error.code == .userCancelled {
            throw PhotoDeleteError.cancelled
        } catch let error as PHPhotosError where error.code == .accessUserDenied || error.code == .accessRestricted {
            throw PhotoDeleteError.accessDenied
        }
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
