import AVFoundation

/// Every sample in a movie, read without decoding: how tests check what a recording holds.
struct MediaSampleCount {
    let videoFrames: Int64
    let audioPackets: Int64
    let duration: Double

    static func read(_ url: URL) async throws -> MediaSampleCount {
        let asset = AVURLAsset(url: url)
        let duration = try await asset.load(.duration).seconds
        var counts: [Int64] = []
        for type in [AVMediaType.video, .audio] {
            var count: Int64 = 0
            for track in try await asset.loadTracks(withMediaType: type) {
                let reader = try AVAssetReader(asset: asset)
                let output = AVAssetReaderTrackOutput(track: track, outputSettings: nil)
                output.alwaysCopiesSampleData = false
                reader.add(output)
                guard reader.startReading() else { throw reader.error ?? CocoaError(.fileReadCorruptFile) }
                while let sample = output.copyNextSampleBuffer() {
                    // A sample with no data is an edit boundary marker, not a frame.
                    if CMSampleBufferGetTotalSampleSize(sample) > 0 { count += Int64(CMSampleBufferGetNumSamples(sample)) }
                }
                guard reader.status == .completed else { throw reader.error ?? CocoaError(.fileReadCorruptFile) }
            }
            counts.append(count)
        }
        return MediaSampleCount(videoFrames: counts[0], audioPackets: counts[1], duration: duration)
    }
}
