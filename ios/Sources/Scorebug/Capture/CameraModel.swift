import AVFoundation
import Combine
import Foundation
import ScorebugMedia

/// How the camera films. Kept between matches; changed in the camera panel or in Settings.
struct CameraSettings: Codable, Equatable, Sendable {
    var format = CameraFormat()
    /// For a hand-held phone; a tripod needs none, and it crops the picture a little.
    var stabilization = false
    var grid = false
    /// The zoom the camera opens at.
    var openingZoom = 1.0

    /// "1080p · 30"
    var label: String { "\(format.resolution.label) · \(format.framesPerSecond)" }
    var profile: ArchiveProfile { ArchiveProfile(format) }
}

extension CameraFormat.Resolution {
    var label: String { self == .hd1080 ? "1080p" : "4K" }
}

extension ArchiveProfile {
    init(_ format: CameraFormat) {
        let base = format.resolution == .hd1080 ? 12_000_000 : 30_000_000
        let rate = format.framesPerSecond > 60 ? base * 5 / 2 : format.framesPerSecond > 30 ? base * 8 / 5 : base
        self.init(width: format.resolution.width, height: format.resolution.height,
                  framesPerSecond: format.framesPerSecond, videoBitRate: rate)
    }
    /// Pixels per second next to 1080p30, so queues hold the same stretch of time at every format.
    var captureQueueScale: Int { max(1, Int((Double(width * height * framesPerSecond) / Double(1920 * 1080 * 30)).rounded(.up))) }
}

/// The camera hardware, or its stand-in on the Simulator and in tests.
@MainActor protocol CameraBackend: AnyObject {
    var previewSession: AVCaptureSession? { get }
    /// Readable without opening the camera (Settings).
    func capabilities() async -> CameraCapabilities?
    func open(format: CameraFormat, stabilization: Bool, zoom: Double) async throws -> CameraCapabilities
    func configure(format: CameraFormat, stabilization: Bool) async throws
    func close() async
    func setZoom(_ zoom: Double, smooth: Bool)
    /// A point of the sensor picture, 0...1 from its top left.
    func focus(at point: CGPoint, locked: Bool)
    func resetFocus()
    func setExposureBias(_ bias: Float)
    func setRotation(_ angle: CGFloat)
    func recordingSource(profile: ArchiveProfile) throws -> any CaptureSource
}

/// The camera as the live screen and Settings show it.
@MainActor final class CameraModel: ObservableObject {
    enum State: Equatable { case closed, opening, ready, denied, failed }

    @Published private(set) var state: State = .closed
    @Published private(set) var settings: CameraSettings
    @Published private(set) var capabilities: CameraCapabilities?
    @Published private(set) var zoom: Double
    @Published private(set) var focusLocked = false
    @Published private(set) var exposureBias: Float = 0

    let backend: any CameraBackend
    private let preferences: AppPreferences
    /// Opening, closing and format changes run one at a time, in order.
    private var work: Task<Void, Never>?
    private var wantsOpen = false

    init(backend: any CameraBackend, preferences: AppPreferences) {
        self.backend = backend
        self.preferences = preferences
        let settings = preferences.cameraSettings
        self.settings = settings
        zoom = settings.openingZoom
    }

    // MARK: Lifecycle

    func open() async {
        wantsOpen = true
        await enqueue { [self] in
            guard wantsOpen, state != .ready else { return }
            state = .opening
            if capabilities == nil { capabilities = await backend.capabilities() }
            settings.format = supported(settings.format)
            zoom = clamped(settings.openingZoom)
            focusLocked = false; exposureBias = 0
            do {
                capabilities = try await backend.open(format: settings.format, stabilization: settings.stabilization, zoom: zoom)
                state = .ready
            } catch {
                state = Self.isPermission(error) ? .denied : .failed
            }
        }
    }

    func close() async {
        wantsOpen = false
        await enqueue { [self] in
            guard !wantsOpen, state != .closed else { return }
            await backend.close()
            state = .closed
        }
    }

    /// Reads what this phone's cameras can do, for Settings.
    func loadCapabilities() async {
        guard capabilities == nil else { return }
        capabilities = await backend.capabilities()
    }

    /// Waits for a format change in progress, so a recording starts in the format on screen.
    func settle() async { await work?.value }

    private func enqueue(_ step: @escaping @MainActor () async -> Void) async {
        let previous = work
        let task = Task { await previous?.value; await step() }
        work = task
        await task.value
    }

    private static func isPermission(_ error: Error) -> Bool {
        #if os(iOS)
        if case CameraCaptureError.permissionDenied = error { return true }
        #endif
        return false
    }

    // MARK: Format

    var resolutions: [CameraFormat.Resolution] {
        CameraFormat.Resolution.allCases.filter { !rates($0).isEmpty }
    }
    /// Frame rates this phone records at a resolution, slowest first.
    func rates(_ resolution: CameraFormat.Resolution) -> [Int] {
        (capabilities?.formats ?? [CameraFormat(resolution: resolution)])
            .filter { $0.resolution == resolution }.map(\.framesPerSecond).sorted()
    }

    /// The nearest format the camera has: the resolution first, then the rate at or below.
    private func supported(_ format: CameraFormat) -> CameraFormat {
        guard let capabilities, !capabilities.formats.contains(format) else { return format }
        let available = rates(format.resolution)
        if let rate = available.last(where: { $0 <= format.framesPerSecond }) ?? available.first {
            return CameraFormat(resolution: format.resolution, framesPerSecond: rate)
        }
        return CameraFormat()
    }

    /// Saves a change and, with the camera open, shows it. Call only while not recording.
    func update(_ change: (inout CameraSettings) -> Void) {
        var next = settings
        change(&next)
        next.format = supported(next.format)
        guard next != settings else { return }
        let reconfigure = next.format != settings.format || next.stabilization != settings.stabilization
        settings = next
        preferences.cameraSettings = next
        guard reconfigure, state == .ready || state == .opening else { return }
        Task {
            await enqueue { [self] in
                guard state == .ready else { return }
                do { try await backend.configure(format: settings.format, stabilization: settings.stabilization) }
                catch { state = .failed }
            }
        }
    }

    // MARK: Zoom, focus, exposure

    var lenses: [Double] { capabilities?.lenses ?? [1] }
    /// The lens button the current zoom belongs to.
    var activeLens: Double { lenses.last { $0 <= zoom + 0.001 } ?? lenses.first ?? 1 }

    func setZoom(_ value: Double, smooth: Bool = false) {
        let value = clamped(value)
        guard value != zoom else { return }
        zoom = value
        backend.setZoom(value, smooth: smooth)
    }

    private func clamped(_ value: Double) -> Double {
        guard let range = capabilities?.zoomRange else { return value }
        return min(max(value, range.lowerBound), range.upperBound)
    }

    func focus(at point: CGPoint, locked: Bool) {
        focusLocked = locked
        exposureBias = 0
        backend.focus(at: point, locked: locked)
    }
    func resetFocus() {
        focusLocked = false
        exposureBias = 0
        backend.resetFocus()
    }
    func setExposureBias(_ bias: Float) {
        let range = capabilities?.exposureBias ?? -2...2
        exposureBias = min(max(bias, range.lowerBound), range.upperBound)
        backend.setExposureBias(exposureBias)
    }

    /// "1×", "0.5×", "1.4×"
    static func zoomLabel(_ zoom: Double) -> String {
        let rounded = (zoom * 10).rounded() / 10
        if rounded < 1 { return ".\(Int((rounded * 10).rounded()))" }
        return rounded == rounded.rounded() ? "\(Int(rounded))" : String(format: "%.1f", rounded)
    }
}

#if os(iOS) && !targetEnvironment(macCatalyst)
/// The phone's back cameras.
@MainActor final class DeviceCamera: CameraBackend {
    private let camera = IOSCamera()
    var previewSession: AVCaptureSession? { camera.session }
    func capabilities() async -> CameraCapabilities? { await camera.capabilities() }
    func open(format: CameraFormat, stabilization: Bool, zoom: Double) async throws -> CameraCapabilities {
        try await camera.open(format: format, stabilization: stabilization, zoom: zoom)
    }
    func configure(format: CameraFormat, stabilization: Bool) async throws {
        try await camera.configure(format: format, stabilization: stabilization)
    }
    func close() async { await camera.close() }
    func setZoom(_ zoom: Double, smooth: Bool) { camera.setZoom(zoom, smooth: smooth) }
    func focus(at point: CGPoint, locked: Bool) { camera.focus(at: point, locked: locked) }
    func resetFocus() { camera.resetFocus() }
    func setExposureBias(_ bias: Float) { camera.setExposureBias(bias) }
    func setRotation(_ angle: CGFloat) { camera.setVideoRotationAngle(angle) }
    func recordingSource(profile: ArchiveProfile) throws -> any CaptureSource { camera.recordingSource(profile: profile) }
}
#endif

/// A pretend camera with a Pro iPhone's lenses: the Simulator and tests.
@MainActor final class SimulatedCamera: CameraBackend {
    private let source: (ArchiveProfile) throws -> any CaptureSource
    init(source: @escaping (ArchiveProfile) throws -> any CaptureSource) { self.source = source }
    private(set) var configured: [CameraFormat] = []
    private(set) var isOpen = false
    var openError: Error?
    var previewSession: AVCaptureSession? { nil }
    var available = CameraCapabilities(formats: Set(CameraFormat.candidates), lenses: [0.5, 1, 2, 4], zoomRange: 0.5...15,
                                       stabilization: true, exposureBias: -3...3)
    func capabilities() async -> CameraCapabilities? { available }
    func open(format: CameraFormat, stabilization: Bool, zoom: Double) async throws -> CameraCapabilities {
        if let openError { throw openError }
        isOpen = true
        configured.append(format)
        return available
    }
    func configure(format: CameraFormat, stabilization: Bool) async throws { configured.append(format) }
    func close() async { isOpen = false }
    func setZoom(_ zoom: Double, smooth: Bool) {}
    func focus(at point: CGPoint, locked: Bool) {}
    func resetFocus() {}
    func setExposureBias(_ bias: Float) {}
    func setRotation(_ angle: CGFloat) {}
    func recordingSource(profile: ArchiveProfile) throws -> any CaptureSource { try source(profile) }
}
