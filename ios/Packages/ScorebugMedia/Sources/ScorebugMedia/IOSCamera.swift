#if os(iOS) && !targetEnvironment(macCatalyst)
@preconcurrency import AVFoundation
import Foundation

public enum CameraCaptureError: Error, Sendable {
    case permissionDenied, invalidState, unavailableDevice, unsupportedFormat, unsupportedOutput
    case startupFailed, missingClock
}

/// The back camera and microphone, running from when the live screen opens until it closes.
/// Recordings come and go on top of it, so starting and stopping one never restarts the camera.
/// Only preview-layer attachment may use `session`; configuration is private.
public final class IOSCamera: Sendable {
    private let core = CameraCore()
    public init() {}
    deinit { core.requestClose() }
    public var session: AVCaptureSession { core.session }

    /// Asks for permission the first time, then starts the picture.
    public func open(format: CameraFormat, stabilization: Bool, zoom: Double) async throws -> CameraCapabilities {
        guard await AVCaptureDevice.requestAccess(for: .video),
              await AVCaptureDevice.requestAccess(for: .audio) else { throw CameraCaptureError.permissionDenied }
        return try await core.run { try $0.open(format: format, stabilization: stabilization, zoom: zoom) }
    }
    /// What the cameras can do, without opening them.
    public func capabilities() async -> CameraCapabilities? { try? await core.run { try $0.capabilities() } }
    /// Changes the picture before a recording. Refused while one is running.
    public func configure(format: CameraFormat, stabilization: Bool) async throws {
        try await core.run { try $0.configure(format: format, stabilization: stabilization) }
    }
    public func close() async { await core.close() }

    /// 1 is the main camera. Moves between lenses on its own; allowed while recording.
    public func setZoom(_ zoom: Double, smooth: Bool) { core.setZoom(zoom, smooth: smooth) }
    /// Focuses and exposes at a point of the sensor picture (see `captureDevicePointConverted`).
    /// Unlocked, it goes back to automatic once the scene changes.
    public func focus(at point: CGPoint, locked: Bool) { core.focus(at: point, locked: locked) }
    public func resetFocus() { core.resetFocus() }
    public func setExposureBias(_ bias: Float) { core.setExposureBias(bias) }
    /// Rotates recorded and streamed frames to match how the phone is held: 0 (landscape right,
    /// the sensor's own orientation) or 180 (landscape left). Frames stay landscape either way, so
    /// it can change mid-recording without changing the encoded dimensions.
    public func setVideoRotationAngle(_ angle: CGFloat) { core.setVideoRotationAngle(angle) }

    /// One recording of the running camera. The camera must already be in the profile's format.
    public func recordingSource(profile: ArchiveProfile) -> CameraRecordingSource {
        CameraRecordingSource(core: core, profile: profile)
    }
}

/// One-use capture source over a running camera. Stopping it leaves the camera running.
public final class CameraRecordingSource: CaptureSource, Sendable {
    private let core: CameraCore
    private let profile: ArchiveProfile
    private let id = UUID()
    fileprivate init(core: CameraCore, profile: ArchiveProfile) { self.core = core; self.profile = profile }
    deinit { core.requestEndRecording(id) }
    public var diagnosticSnapshot: CaptureSourceDiagnostics { core.diagnosticSnapshot }

    public func prepare(callbacks: CaptureSourceCallbacks) async throws -> CMTime {
        try await core.run { [id, profile] in try $0.prepareRecording(id, profile: profile, callbacks: callbacks) }
    }
    public func start() async throws { try await core.run { [id] in try $0.startRecording(id) } }
    public func stop() async { try? await core.run { [id] in $0.endRecording(id) } }
}

/// Session configuration belongs to controlQueue. Delegate delivery belongs to
/// sampleQueue. The short gate lock joins notification callbacks with teardown;
/// it never waits for encoding, networking, or MainActor work.
fileprivate final class CameraCore: NSObject, @unchecked Sendable,
    AVCaptureVideoDataOutputSampleBufferDelegate, AVCaptureAudioDataOutputSampleBufferDelegate {
    let session = AVCaptureSession()
    private let controlQueue = DispatchQueue(label: "live.scorebug.camera.control", qos: .userInitiated)
    private let sampleQueue = DispatchQueue(label: "live.scorebug.camera.samples", qos: .userInitiated)
    private let video = AVCaptureVideoDataOutput()
    private let audio = AVCaptureAudioDataOutput()
    private var camera: AVCaptureDevice?
    private var format: CameraFormat?
    private var opened = false
    private var observers: [NSObjectProtocol] = []
    private var pressureObservation: NSKeyValueObservation?
    private var rotationAngle: CGFloat = 0

    private struct Recording {
        let id: UUID
        let callbacks: CaptureSourceCallbacks
        let origin: CMTime
        var delivering = false
    }
    private let gate = NSLock()
    private var recording: Recording?
    private var diagnostics = CaptureSourceDiagnostics()
    var diagnosticSnapshot: CaptureSourceDiagnostics { gate.withLock { diagnostics } }

    func run<T: Sendable>(_ work: @escaping @Sendable (CameraCore) throws -> T) async throws -> T {
        try await withCheckedThrowingContinuation { continuation in
            controlQueue.async { continuation.resume(with: Result { try work(self) }) }
        }
    }

    // MARK: Opening

    func open(format: CameraFormat, stabilization: Bool, zoom: Double) throws -> CameraCapabilities {
        if !opened {
            do { try connect() } catch { closeOnControlQueue(); throw error }
            opened = true
        }
        try configure(format: format, stabilization: stabilization)
        applyZoom(zoom, smooth: false)
        if !session.isRunning { session.startRunning() }
        guard session.isRunning else { throw CameraCaptureError.startupFailed }
        return try capabilities()
    }

    private func connect() throws {
        let audioSession = AVAudioSession.sharedInstance()
        try audioSession.setCategory(.record, mode: .videoRecording)
        try audioSession.setPreferredSampleRate(48_000)
        try audioSession.setActive(true)
        session.beginConfiguration()
        defer { session.commitConfiguration() }
        session.usesApplicationAudioSession = true
        session.automaticallyConfiguresApplicationAudioSession = false
        session.automaticallyConfiguresCaptureDeviceForWideColor = false
        session.sessionPreset = .inputPriority
        guard let camera = Self.backCamera(),
              let microphone = AVCaptureDevice.default(for: .audio) else { throw CameraCaptureError.unavailableDevice }
        let cameraInput = try AVCaptureDeviceInput(device: camera)
        let microphoneInput = try AVCaptureDeviceInput(device: microphone)
        guard session.canAddInput(cameraInput), session.canAddInput(microphoneInput) else {
            throw CameraCaptureError.unavailableDevice
        }
        session.addInput(cameraInput)
        session.addInput(microphoneInput)
        guard video.availableVideoPixelFormatTypes.contains(kCVPixelFormatType_420YpCbCr8BiPlanarVideoRange),
              session.canAddOutput(video), session.canAddOutput(audio) else { throw CameraCaptureError.unsupportedOutput }
        video.videoSettings = [kCVPixelBufferPixelFormatTypeKey as String: kCVPixelFormatType_420YpCbCr8BiPlanarVideoRange]
        video.alwaysDiscardsLateVideoFrames = true
        // Both delegates use one ordered callback queue.
        video.setSampleBufferDelegate(self, queue: sampleQueue)
        audio.setSampleBufferDelegate(self, queue: sampleQueue)
        session.addOutput(video)
        session.addOutput(audio)
        self.camera = camera
        pressureObservation = camera.observe(\.systemPressureState, options: [.initial, .new]) { [weak self] camera, _ in
            let level = camera.systemPressureState.level
            let name = level == .nominal ? "nominal" : level == .fair ? "fair" :
                level == .serious ? "serious" : level == .critical ? "critical" :
                level == .shutdown ? "shutdown" : "unknown"
            self?.gate.withLock { self?.diagnostics.cameraPressureLevel = name }
        }
        installObservers()
    }

    /// The most lenses behind one zoom: the system switches between them.
    private static func backCamera() -> AVCaptureDevice? {
        let types: [AVCaptureDevice.DeviceType] = [.builtInTripleCamera, .builtInDualWideCamera, .builtInDualCamera, .builtInWideAngleCamera]
        return types.lazy.compactMap { AVCaptureDevice.default($0, for: .video, position: .back) }.first
    }

    func configure(format wanted: CameraFormat, stabilization: Bool) throws {
        guard let camera else { throw CameraCaptureError.invalidState }
        guard gate.withLock({ recording == nil }) else { throw CameraCaptureError.invalidState }
        guard let match = Self.match(wanted, in: camera) else { throw CameraCaptureError.unsupportedFormat }
        let zoom = camera.videoZoomFactor
        session.beginConfiguration()
        defer { session.commitConfiguration() }
        try camera.lockForConfiguration()
        if camera.activeFormat != match { camera.activeFormat = match }
        let duration = CMTime(value: 1, timescale: Int32(wanted.framesPerSecond))
        camera.activeVideoMinFrameDuration = duration
        camera.activeVideoMaxFrameDuration = duration
        camera.automaticallyAdjustsVideoHDREnabled = false
        if match.isVideoHDRSupported { camera.isVideoHDREnabled = false }
        camera.videoZoomFactor = min(max(zoom, camera.minAvailableVideoZoomFactor), camera.maxAvailableVideoZoomFactor)
        automaticFocus(camera)
        camera.unlockForConfiguration()
        guard let connection = video.connection(with: .video), connection.isVideoRotationAngleSupported(0) else {
            throw CameraCaptureError.unsupportedOutput
        }
        // Sensor landscape (0) or upside down (180) at the selected capture dimensions.
        connection.videoRotationAngle = connection.isVideoRotationAngleSupported(rotationAngle) ? rotationAngle : 0
        if connection.isVideoStabilizationSupported {
            connection.preferredVideoStabilizationMode = stabilization && match.isVideoStabilizationModeSupported(.standard) ? .standard : .off
        }
        format = wanted
    }

    /// Prefers the full sensor over a binned read, and the format made for the slower rates.
    private static func match(_ wanted: CameraFormat, in camera: AVCaptureDevice) -> AVCaptureDevice.Format? {
        func topRate(_ format: AVCaptureDevice.Format) -> Double { format.videoSupportedFrameRateRanges.map(\.maxFrameRate).max() ?? 0 }
        return camera.formats.filter {
            let size = CMVideoFormatDescriptionGetDimensions($0.formatDescription)
            return Int(size.width) == wanted.resolution.width && Int(size.height) == wanted.resolution.height &&
                CMFormatDescriptionGetMediaSubType($0.formatDescription) == kCVPixelFormatType_420YpCbCr8BiPlanarVideoRange &&
                $0.videoSupportedFrameRateRanges.contains {
                    $0.minFrameRate <= Double(wanted.framesPerSecond) && $0.maxFrameRate >= Double(wanted.framesPerSecond)
                }
        }.min { ($0.isVideoBinned ? 1 : 0, topRate($0)) < ($1.isVideoBinned ? 1 : 0, topRate($1)) }
    }

    /// The raw zoom factor of the main camera: 2 behind an ultra wide, else 1.
    private func wideFactor(_ camera: AVCaptureDevice) -> Double {
        guard camera.constituentDevices.first?.deviceType == .builtInUltraWideCamera,
              let first = camera.virtualDeviceSwitchOverVideoZoomFactors.first else { return 1 }
        return first.doubleValue
    }

    func capabilities() throws -> CameraCapabilities {
        guard let camera = camera ?? Self.backCamera() else { throw CameraCaptureError.unavailableDevice }
        let wide = wideFactor(camera)
        // Past this the picture is mostly upscaling.
        let maximum = min(Double(camera.maxAvailableVideoZoomFactor) / wide, 15)
        let minimum = Double(camera.minAvailableVideoZoomFactor) / wide
        return CameraCapabilities(
            formats: Set(CameraFormat.candidates.filter { Self.match($0, in: camera) != nil }),
            lenses: CameraCapabilities.lenses(switchOvers: camera.virtualDeviceSwitchOverVideoZoomFactors.map(\.doubleValue), wide: wide,
                                              hasUltraWide: wide > 1, maximum: maximum),
            zoomRange: minimum...max(minimum, maximum),
            stabilization: camera.formats.contains { $0.isVideoStabilizationModeSupported(.standard) },
            exposureBias: max(camera.minExposureTargetBias, -3)...min(camera.maxExposureTargetBias, 3))
    }

    func close() async {
        await withCheckedContinuation { continuation in
            controlQueue.async { self.closeOnControlQueue(); continuation.resume() }
        }
    }
    func requestClose() { controlQueue.async { self.closeOnControlQueue() } }

    private func closeOnControlQueue() {
        if let id = gate.withLock({ recording?.id }) { endRecording(id) }
        observers.forEach(NotificationCenter.default.removeObserver)
        observers.removeAll()
        pressureObservation = nil
        video.setSampleBufferDelegate(nil, queue: nil)
        audio.setSampleBufferDelegate(nil, queue: nil)
        if session.isRunning { session.stopRunning() }
        sampleQueue.sync {}
        session.beginConfiguration()
        session.inputs.forEach(session.removeInput)
        session.outputs.forEach(session.removeOutput)
        session.commitConfiguration()
        camera = nil; format = nil; opened = false
        try? AVAudioSession.sharedInstance().setActive(false, options: .notifyOthersOnDeactivation)
    }

    // MARK: Controls

    func setZoom(_ zoom: Double, smooth: Bool) { controlQueue.async { self.applyZoom(zoom, smooth: smooth) } }

    private func applyZoom(_ zoom: Double, smooth: Bool) {
        configureCamera { camera in
            let factor = min(max(zoom * wideFactor(camera), camera.minAvailableVideoZoomFactor), camera.maxAvailableVideoZoomFactor)
            if smooth { camera.ramp(toVideoZoomFactor: factor, withRate: 12) }
            else {
                if camera.isRampingVideoZoom { camera.cancelVideoZoomRamp() }
                camera.videoZoomFactor = factor
            }
        }
    }

    func focus(at point: CGPoint, locked: Bool) {
        controlQueue.async {
            self.configureCamera { camera in
                if camera.isFocusPointOfInterestSupported { camera.focusPointOfInterest = point }
                if camera.isExposurePointOfInterestSupported { camera.exposurePointOfInterest = point }
                // One focus and one exposure pass, then they hold.
                if locked {
                    if camera.isFocusModeSupported(.autoFocus) { camera.focusMode = .autoFocus }
                    if camera.isExposureModeSupported(.autoExpose) { camera.exposureMode = .autoExpose }
                } else {
                    if camera.isFocusModeSupported(.continuousAutoFocus) { camera.focusMode = .continuousAutoFocus }
                    if camera.isExposureModeSupported(.continuousAutoExposure) { camera.exposureMode = .continuousAutoExposure }
                }
                camera.isSubjectAreaChangeMonitoringEnabled = !locked
                camera.setExposureTargetBias(0)
            }
        }
    }

    func resetFocus() { controlQueue.async { self.configureCamera { self.automaticFocus($0) } } }

    func setExposureBias(_ bias: Float) {
        controlQueue.async {
            self.configureCamera { $0.setExposureTargetBias(min(max(bias, $0.minExposureTargetBias), $0.maxExposureTargetBias)) }
        }
    }

    private func automaticFocus(_ camera: AVCaptureDevice) {
        let center = CGPoint(x: 0.5, y: 0.5)
        if camera.isFocusPointOfInterestSupported { camera.focusPointOfInterest = center }
        if camera.isExposurePointOfInterestSupported { camera.exposurePointOfInterest = center }
        if camera.isSmoothAutoFocusSupported { camera.isSmoothAutoFocusEnabled = true }
        if camera.isFocusModeSupported(.continuousAutoFocus) { camera.focusMode = .continuousAutoFocus }
        if camera.isExposureModeSupported(.continuousAutoExposure) { camera.exposureMode = .continuousAutoExposure }
        camera.isSubjectAreaChangeMonitoringEnabled = false
        camera.setExposureTargetBias(0)
    }

    private func configureCamera(_ change: (AVCaptureDevice) -> Void) {
        guard let camera, (try? camera.lockForConfiguration()) != nil else { return }
        change(camera)
        camera.unlockForConfiguration()
    }

    func setVideoRotationAngle(_ angle: CGFloat) {
        guard angle == 0 || angle == 180 else { return }
        controlQueue.async {
            self.rotationAngle = angle
            guard let connection = self.video.connection(with: .video), connection.isVideoRotationAngleSupported(angle),
                  connection.videoRotationAngle != angle else { return }
            connection.videoRotationAngle = angle
        }
    }

    // MARK: Recording

    func prepareRecording(_ id: UUID, profile: ArchiveProfile, callbacks: CaptureSourceCallbacks) throws -> CMTime {
        try profile.validate()
        guard opened, session.isRunning, let format, format.resolution.width == profile.width,
              format.resolution.height == profile.height, format.framesPerSecond == profile.framesPerSecond else {
            throw CameraCaptureError.invalidState
        }
        guard let clock = session.synchronizationClock else { throw CameraCaptureError.missingClock }
        let origin = CMClockGetTime(clock)
        guard origin.isNumeric, origin.seconds.isFinite else { throw CameraCaptureError.missingClock }
        try gate.withLock {
            guard recording == nil else { throw CameraCaptureError.invalidState }
            let pressure = diagnostics.cameraPressureLevel
            diagnostics = CaptureSourceDiagnostics()
            diagnostics.cameraPressureLevel = pressure
            recording = Recording(id: id, callbacks: callbacks, origin: origin)
        }
        return origin
    }

    func startRecording(_ id: UUID) throws {
        guard session.isRunning else { throw CameraCaptureError.invalidState }
        try gate.withLock {
            guard recording?.id == id else { throw CameraCaptureError.invalidState }
            recording?.delivering = true
        }
    }

    /// Clears delivery under the same lock as callback invocation, then joins the delegate queue:
    /// no callback can remain active after this returns.
    func endRecording(_ id: UUID) {
        gate.withLock { if recording?.id == id { recording = nil } }
        sampleQueue.sync {}
    }
    func requestEndRecording(_ id: UUID) { controlQueue.async { self.endRecording(id) } }

    private func installObservers() {
        let center = NotificationCenter.default
        observers.append(center.addObserver(forName: AVCaptureSession.runtimeErrorNotification, object: session, queue: nil) { [weak self] _ in
            self?.report(.failed)
            // The picture comes back by itself; a recording it cut off is already saved.
            self?.controlQueue.async { if let self, self.opened, !self.session.isRunning { self.session.startRunning() } }
        })
        observers.append(center.addObserver(forName: AVCaptureSession.wasInterruptedNotification, object: session, queue: nil) { [weak self] _ in
            self?.report(.interrupted)
        })
        observers.append(center.addObserver(forName: AVAudioSession.interruptionNotification, object: AVAudioSession.sharedInstance(), queue: nil) { [weak self] note in
            if (note.userInfo?[AVAudioSessionInterruptionTypeKey] as? UInt) == AVAudioSession.InterruptionType.began.rawValue {
                self?.report(.interrupted)
            } else {
                try? AVAudioSession.sharedInstance().setActive(true)
            }
        })
        observers.append(center.addObserver(forName: AVAudioSession.routeChangeNotification, object: AVAudioSession.sharedInstance(), queue: nil) { [weak self] _ in
            self?.report(.interrupted, onlyWhileDelivering: true)
        })
        observers.append(center.addObserver(forName: AVCaptureDevice.subjectAreaDidChangeNotification, object: camera, queue: nil) { [weak self] _ in
            self?.resetFocus()
        })
    }

    private func report(_ event: CaptureSourceEvent, onlyWhileDelivering: Bool = false) {
        gate.withLock {
            guard let recording, recording.delivering || !onlyWhileDelivering else { return }
            recording.callbacks.event(event)
        }
    }

    func captureOutput(_ output: AVCaptureOutput, didOutput sampleBuffer: CMSampleBuffer, from connection: AVCaptureConnection) {
        gate.withLock {
            guard let recording, recording.delivering else { return }
            let timestamp = sampleBuffer.presentationTimeStamp
            guard timestamp.isNumeric, timestamp.seconds.isFinite else { recording.callbacks.event(.failed); return }
            // Frames captured before the recording's origin are outside it.
            guard timestamp >= recording.origin else { return }
            do {
                let sample = try CapturedMediaSample(sampleBuffer: sampleBuffer, kind: output === video ? .video : .audio)
                diagnostics.delivered(video: output === video)
                recording.callbacks.sample(sample)
            } catch { recording.callbacks.event(.failed) }
        }
    }

    /// Changing lens, heat and high frame rates all drop the odd frame. It's counted; the recording goes on.
    func captureOutput(_ output: AVCaptureOutput, didDrop sampleBuffer: CMSampleBuffer, from connection: AVCaptureConnection) {
        gate.withLock {
            guard let recording, recording.delivering else { return }
            let timestamp = sampleBuffer.presentationTimeStamp
            if timestamp.isNumeric, timestamp < recording.origin { return }
            let reason = CMGetAttachment(sampleBuffer, key: kCMSampleBufferAttachmentKey_DroppedFrameReason, attachmentModeOut: nil) as? String
            let classified: CaptureVideoDropReason
            if reason == (kCMSampleBufferDroppedFrameReason_FrameWasLate as String) { classified = .frameWasLate }
            else if reason == (kCMSampleBufferDroppedFrameReason_OutOfBuffers as String) { classified = .outOfBuffers }
            else if reason == (kCMSampleBufferDroppedFrameReason_Discontinuity as String) { classified = .discontinuity }
            else { classified = .unknown }
            diagnostics.dropped(classified)
        }
    }
}
#endif
