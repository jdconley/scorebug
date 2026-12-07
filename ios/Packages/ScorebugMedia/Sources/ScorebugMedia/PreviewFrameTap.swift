import CoreImage
import CoreImage.CIFilterBuiltins
import CoreMedia
import Foundation
import ImageIO

/// Turns the live capture into small JPEG preview frames for the team's phones, only while the
/// server asks for them (`fps` is set). Encoding never runs on the capture queue: an accepted
/// sample's pixel buffer goes to the tap's own serial queue, and samples that arrive while it
/// is busy are dropped. The pixel buffer is retained for one encode only.
public final class PreviewFrameTap: @unchecked Sendable {
    /// A frame bigger than this is encoded again at `retryQuality`, then dropped.
    static let maxBytes = 60_000
    private static let retryQuality = 0.3

    private let width: Int
    private let quality: Double
    private let clock: @Sendable () -> ContinuousClock.Instant
    private let queue = DispatchQueue(label: "scorebug.preview-frames", qos: .userInitiated)
    private let context = CIContext(options: [.useSoftwareRenderer: false])
    private let lock = NSLock()
    private var rate: Int?
    private var handler: (@Sendable (Data) -> Void)?
    private var busy = false
    private var lastFrame: ContinuousClock.Instant?

    public init(width: Int = 480, quality: Double = 0.5,
                clock: @escaping @Sendable () -> ContinuousClock.Instant = { .now }) {
        self.width = width; self.quality = quality; self.clock = clock
    }

    /// Frames a second wanted; nil means off.
    public var fps: Int? {
        get { lock.withLock { rate } }
        set { lock.withLock { rate = newValue.flatMap { $0 > 0 ? $0 : nil } } }
    }

    /// Called on the tap's queue with each finished JPEG.
    public var onFrame: (@Sendable (Data) -> Void)? {
        get { lock.withLock { handler } }
        set { lock.withLock { handler = newValue } }
    }

    /// Cheap and non-blocking: checks the rate, then hands the pixel buffer to the encode queue.
    public func offer(_ sample: CapturedMediaSample) {
        guard sample.kind == .video, let pixels = sample.sampleBuffer.imageBuffer else { return }
        let now = clock()
        let accepted = lock.withLock {
            guard let rate, !busy else { return false }
            if let lastFrame, now - lastFrame < .seconds(1) / rate { return false }
            busy = true; lastFrame = now
            return true
        }
        guard accepted else { return }
        queue.async { [self] in
            let jpeg = encode(pixels)
            // Busy until the frame is handed over, so a slow receiver drops samples too.
            let deliver = lock.withLock { rate == nil ? nil : handler }
            if let jpeg { deliver?(jpeg) }
            lock.withLock { busy = false }
        }
    }

    private func encode(_ pixels: CVPixelBuffer) -> Data? {
        let source = CIImage(cvPixelBuffer: pixels)
        let scale = CGFloat(width) / source.extent.width
        guard scale.isFinite, scale > 0 else { return nil }
        let filter = CIFilter.lanczosScaleTransform()
        filter.inputImage = source; filter.scale = Float(scale); filter.aspectRatio = 1
        guard let image = filter.outputImage?.cropped(to: CGRect(x: 0, y: 0, width: width, height: Int((source.extent.height * scale).rounded()))) else { return nil }
        guard let space = CGColorSpace(name: CGColorSpace.sRGB) else { return nil }
        for q in [quality, Self.retryQuality] {
            let options = [kCGImageDestinationLossyCompressionQuality as CIImageRepresentationOption: q]
            guard let data = context.jpegRepresentation(of: image, colorSpace: space, options: options) else { return nil }
            if data.count <= Self.maxBytes { return data }
        }
        return nil
    }
}
