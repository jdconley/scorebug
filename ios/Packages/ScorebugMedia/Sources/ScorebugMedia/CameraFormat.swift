import Foundation

/// A capture size and frame rate.
public struct CameraFormat: Hashable, Codable, Sendable {
    public enum Resolution: String, CaseIterable, Codable, Sendable {
        case hd1080, uhd2160
        public var width: Int { self == .hd1080 ? 1920 : 3840 }
        public var height: Int { self == .hd1080 ? 1080 : 2160 }
    }
    public var resolution: Resolution
    public var framesPerSecond: Int
    public init(resolution: Resolution = .hd1080, framesPerSecond: Int = 30) {
        self.resolution = resolution; self.framesPerSecond = framesPerSecond
    }

    /// The rates offered where the camera has them. H.264 recording stops at 4K60.
    public static let candidates: [CameraFormat] = [24, 25, 30, 60, 120].flatMap { rate in
        Resolution.allCases.compactMap { rate > 60 && $0 == .uhd2160 ? nil : CameraFormat(resolution: $0, framesPerSecond: rate) }
    }
}

/// What the back cameras can do. Zoom is as people say it: 1 is the main camera, 0.5 the ultra wide.
public struct CameraCapabilities: Equatable, Sendable {
    public var formats: Set<CameraFormat>
    /// Zoom levels with a button: each lens, and 2x on the main sensor.
    public var lenses: [Double]
    public var zoomRange: ClosedRange<Double>
    public var stabilization: Bool
    public var exposureBias: ClosedRange<Float>

    public init(formats: Set<CameraFormat>, lenses: [Double], zoomRange: ClosedRange<Double>, stabilization: Bool,
                exposureBias: ClosedRange<Float>) {
        self.formats = formats; self.lenses = lenses; self.zoomRange = zoomRange
        self.stabilization = stabilization; self.exposureBias = exposureBias
    }

    /// The zoom buttons for a camera, from its raw zoom factors. `wide` is the raw factor of the
    /// main camera (2 behind an ultra wide, else 1); `switchOvers` are where each next lens takes over.
    public static func lenses(switchOvers: [Double], wide: Double, hasUltraWide: Bool, maximum: Double) -> [Double] {
        var lenses = (hasUltraWide ? [1 / wide] : []) + [1]
        lenses += switchOvers.map { $0 / wide }.filter { $0 > 1 }
        if maximum >= 2, !lenses.contains(where: { $0 > 1.5 && $0 < 2.5 }) { lenses.append(2) }
        return lenses.map { ($0 * 10).rounded() / 10 }.sorted()
    }
}
