@preconcurrency import AVFoundation
import Foundation
import UniformTypeIdentifiers

/// Plays a recording straight from its committed fragments: AVPlayer sees one fragmented MP4, and
/// each byte range it asks for is read from the fragment files. Nothing is copied or exported first,
/// so a whole match starts as fast as a short clip.
public final class ArchivePlayback: NSObject, AVAssetResourceLoaderDelegate, @unchecked Sendable {
    /// Keep this object alive while the asset is in use; the asset holds its loader weakly.
    public let asset: AVURLAsset
    private let files: [(start: Int64, length: Int64, url: URL)]
    private let total: Int64
    private let queue = DispatchQueue(label: "live.scorebug.playback", qos: .userInitiated)
    /// Touched only on `queue`.
    private var open: (index: Int, handle: FileHandle)?

    public init(_ archive: RecoveredArchive) throws {
        guard archive.hasMedia else { throw ArchiveStoreError.initializationRequired }
        var offset: Int64 = 0
        files = archive.segments.map { segment in
            defer { offset += Int64(segment.byteCount) }
            return (offset, Int64(segment.byteCount), archive.payload(segment))
        }
        total = offset
        // Any scheme AVFoundation doesn't know sends every request to the delegate.
        asset = AVURLAsset(url: URL(string: "scorebug-recording://\(archive.directory.lastPathComponent)/recording.mp4")!)
        super.init()
        asset.resourceLoader.setDelegate(self, queue: queue)
    }

    public func resourceLoader(_ resourceLoader: AVAssetResourceLoader,
                               shouldWaitForLoadingOfRequestedResource request: AVAssetResourceLoadingRequest) -> Bool {
        if let information = request.contentInformationRequest {
            information.contentType = UTType.mpeg4Movie.identifier
            information.contentLength = total
            information.isByteRangeAccessSupported = true
        }
        guard let data = request.dataRequest else { request.finishLoading(); return true }
        let end = data.requestsAllDataToEndOfResource ? total : min(total, data.requestedOffset + Int64(data.requestedLength))
        serve(request, data, from: data.currentOffset, to: end)
        return true
    }

    /// One bounded chunk per turn of the queue, so a cancelled read-to-the-end stops at once and a
    /// seek's request doesn't wait behind it.
    private func serve(_ request: AVAssetResourceLoadingRequest, _ data: AVAssetResourceLoadingDataRequest, from offset: Int64, to end: Int64) {
        guard !request.isCancelled else { return }
        guard offset < end else { request.finishLoading(); return }
        do {
            let chunk = try read(at: offset, upTo: Int(min(512 * 1024, end - offset)))
            data.respond(with: chunk)
            queue.async { self.serve(request, data, from: offset + Int64(chunk.count), to: end) }
        } catch { request.finishLoading(with: error) }
    }

    private func read(at offset: Int64, upTo count: Int) throws -> Data {
        var low = 0, high = files.count - 1
        while low < high {
            let middle = (low + high + 1) / 2
            if files[middle].start <= offset { low = middle } else { high = middle - 1 }
        }
        let file = files[low]
        if open?.index != low {
            try? open?.handle.close()
            open = nil
            open = (low, try FileHandle(forReadingFrom: file.url))
        }
        let handle = open!.handle
        let within = offset - file.start
        try handle.seek(toOffset: UInt64(within))
        let data = try handle.read(upToCount: Int(min(Int64(count), file.length - within))) ?? Data()
        guard !data.isEmpty else { throw ArchiveStoreError.corruptArchive("Payload size mismatch") }
        return data
    }
}
