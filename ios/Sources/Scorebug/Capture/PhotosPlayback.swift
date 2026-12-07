import AVFoundation
import Photos

/// A saved video, read back from Photos to play or share. Needs read access, which iOS asks for the
/// first time; limited access is enough because Scorebug created the asset.
enum PhotosPlayback {
    enum Failure: Error, LocalizedError {
        case accessDenied, missing
        var errorDescription: String? {
            switch self {
            case .accessDenied: return "Allow Scorebug to see its videos in Photos in Settings."
            case .missing: return "That video is no longer in Photos."
            }
        }
    }

    static func asset(localIdentifier: String) async throws -> AVAsset {
        let access = await PHPhotoLibrary.requestAuthorization(for: .readWrite)
        guard access == .authorized || access == .limited else { throw Failure.accessDenied }
        guard let asset = PHAsset.fetchAssets(withLocalIdentifiers: [localIdentifier], options: nil).firstObject else {
            throw Failure.missing
        }
        let options = PHVideoRequestOptions()
        options.version = .original
        options.deliveryMode = .highQualityFormat
        options.isNetworkAccessAllowed = true
        return try await withCheckedThrowingContinuation { continuation in
            PHImageManager.default().requestAVAsset(forVideo: asset, options: options) { video, _, info in
                if let video { continuation.resume(returning: UncheckedAsset(video).value) }
                else { continuation.resume(throwing: (info?[PHImageErrorKey] as? Error) ?? Failure.missing) }
            }
        }
    }
}

/// AVAsset isn't Sendable; this one is handed over once and never touched by PhotoKit again.
private struct UncheckedAsset: @unchecked Sendable {
    let value: AVAsset
    init(_ value: AVAsset) { self.value = value }
}
