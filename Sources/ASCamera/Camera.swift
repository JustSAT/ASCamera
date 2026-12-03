import AVFoundation
import CoreGraphics
import Foundation
import Observation
#if canImport(UIKit)
import UIKit
#endif

/// The primary entry point of ASCamera.
///
/// `Camera` is a `@MainActor`, `@Observable` facade over an internal capture engine. It exposes a
/// small, safe, concurrency-friendly API for previewing and recording video, while keeping all
/// AVFoundation details private. It can be driven from a SwiftUI view, a view model, a coordinator,
/// or any async context — there is no dependency on UI controls.
///
/// ```swift
/// let camera = Camera()
/// // In SwiftUI: CameraPreview(camera: camera)
/// try await camera.start()
/// try await camera.startRecording()
/// let result = try await camera.stopRecording()
/// ```
@MainActor
@Observable
public final class Camera {
    // MARK: - Observable state

    /// The current lifecycle state. Observe directly from SwiftUI.
    public var state: CameraState { stateMachine.state }

    /// The elapsed duration of the in-progress recording. Starts at `.zero` and updates
    /// continuously while recording, then resets to `.zero` when the recording stops (the finished
    /// recording's duration remains available via ``lastRecordingResult`` and
    /// ``recordingFinishedStream()``).
    public private(set) var currentRecordingDuration: Duration = .zero

    /// The most recently completed recording, including auto-stopped recordings.
    public private(set) var lastRecordingResult: RecordingResult?

    /// The configuration currently applied to the camera.
    public private(set) var configuration: CameraConfiguration

    /// The clockwise video rotation angle (degrees) the preview should apply. Bound by
    /// ``CameraPreview``; also exposed for advanced consumers.
    public internal(set) var previewRotationAngle: CGFloat

    /// Why the running session records no audio, or `nil` when audio is wired up. Audio is
    /// best-effort — a session that cannot add the microphone still starts and still records video
    /// — so this is the only way for a consumer to notice that the resulting files will have no
    /// audio track. Re-evaluated on every ``start()``.
    public private(set) var audioUnavailableReason: String?

    // MARK: - Permission state

    /// The current camera authorization status.
    public var cameraPermission: PermissionStatus { authorization.status(for: .video) }

    /// The current microphone authorization status.
    public var microphonePermission: PermissionStatus { authorization.status(for: .audio) }

    // MARK: - Private state

    // NOT @ObservationIgnored: `state` is a computed property derived from `stateMachine`, so the
    // machine must be observed for SwiftUI to react to lifecycle transitions (idle → running → …).
    private var stateMachine = CameraStateMachine()
    @ObservationIgnored private let engine: any CameraEngine
    @ObservationIgnored private let authorization: any AuthorizationProviding
    @ObservationIgnored private var eventTask: Task<Void, Never>?
    @ObservationIgnored private var pendingStop: CheckedContinuation<RecordingResult, any Error>?
    @ObservationIgnored private var durationContinuations: [UUID: AsyncStream<Duration>.Continuation] = [:]
    @ObservationIgnored private var finishedContinuations: [UUID: AsyncStream<RecordingResult>.Continuation] = [:]
    @ObservationIgnored private var sensorCalibrations: [CameraPosition: SensorCalibration] = [:]
    @ObservationIgnored private nonisolated(unsafe) var orientationObserver: (any NSObjectProtocol)?

    // MARK: - Init

    /// Creates a camera with the given configuration (defaults to ``CameraConfiguration()``).
    public convenience init(configuration: CameraConfiguration = CameraConfiguration()) {
        self.init(
            configuration: configuration,
            engine: CameraSession(),
            authorization: AVAuthorizationProvider()
        )
    }

    /// Designated initializer with injectable dependencies, used by tests.
    init(
        configuration: CameraConfiguration,
        engine: any CameraEngine,
        authorization: any AuthorizationProviding
    ) {
        self.configuration = configuration
        self.engine = engine
        self.authorization = authorization
        self.previewRotationAngle = OrientationResolver.rotationAngle(
            for: configuration.orientation,
            deviceOrientation: .portrait,
            position: configuration.position
        )
        startConsumingEvents()
        startObservingDeviceOrientation()
    }

    deinit {
        eventTask?.cancel()
        if let orientationObserver {
            NotificationCenter.default.removeObserver(orientationObserver)
        }
    }

    /// The underlying capture session box for the preview layer. Internal; used by ``CameraPreview``.
    var captureSessionBox: UncheckedSendableBox<AVCaptureSession>? {
        engine.captureSessionBox
    }

    /// The attached preview surface, set by ``CameraPreview``. Weak: the view is owned by SwiftUI.
    /// Used to bridge the gap in the feed when the capture device is swapped.
    @ObservationIgnored weak var previewTransitionTarget: (any PreviewTransitioning)?

    /// The rotation angle the preview should currently apply, computed live from the interface
    /// orientation. Read (without mutating observed state) by the preview view on layout, so the
    /// preview re-orients exactly when the interface does — and stays put when the app is locked.
    /// The angle the capture device reports is corrected by the one observed on the preview layer
    /// (see ``updateSensorCalibration(_:)``).
    var currentInterfaceRotationAngle: CGFloat {
        let calibration = sensorCalibrations[configuration.position]
        return OrientationResolver.rotationAngle(
            for: configuration.orientation,
            deviceOrientation: currentDeviceOrientation(),
            position: configuration.position,
            sensorAngle: { [engine] orientation in
                guard let calibration else { return engine.sensorRotationAngle(for: orientation) }
                return OrientationResolver.rotationAngle(
                    for: orientation,
                    calibration: calibration,
                    sensorAngle: engine.sensorRotationAngle(for:)
                )
            }
        )
    }

    /// Records the angle the preview saw the system ask for. Before iOS 27 the capture device
    /// cannot be asked for the angle of an arbitrary orientation, so this observation is what
    /// tells a differently mounted sensor apart from the fixed tables. From iOS 27 on it corrects
    /// the device angle where the interface orientation is not the orientation of the camera body.
    func updateSensorCalibration(_ calibration: SensorCalibration) {
        sensorCalibrations[calibration.position] = calibration
    }

    /// The angle the capture device itself reports for `orientation`, before any calibration.
    /// Exposed to the preview for diagnostics only.
    func deviceReportedRotationAngle(for orientation: DeviceOrientation) -> CGFloat? {
        engine.sensorRotationAngle(for: orientation)
    }

    // MARK: - Lifecycle

    /// Starts the camera: verifies permissions, configures the session, and begins the preview.
    ///
    /// - Throws: ``CameraError/cameraPermissionDenied`` or ``CameraError/microphonePermissionDenied``
    ///   if permissions are missing (the state becomes ``CameraState/permissionDenied``), or a
    ///   configuration error (the state becomes ``CameraState/failed(_:)``).
    public func start() async throws {
        // If already active, starting is a no-op.
        if stateMachine.state == .running || stateMachine.state.hasActiveRecording { return }
        guard stateMachine.canStart else { return }

        guard await ensureAuthorization(.video) else {
            stateMachine.markPermissionDenied()
            throw CameraError.cameraPermissionDenied
        }
        if configuration.isAudioEnabled {
            guard await ensureAuthorization(.audio) else {
                stateMachine.markPermissionDenied()
                throw CameraError.microphonePermissionDenied
            }
        }

        try stateMachine.beginStarting()
        audioUnavailableReason = nil
        do {
            try await engine.apply(configuration)
            let angle = recomputeOrientationAngle()
            await engine.setVideoRotationAngle(angle)
            try await engine.start()
            stateMachine.markRunning()
        } catch {
            let cameraError = Self.cameraError(from: error)
            stateMachine.markFailed(cameraError)
            throw cameraError
        }
    }

    /// Stops the camera and returns to the idle state. Safe to call when already idle.
    public func stop() async {
        await engine.stop()
        if stateMachine.state.hasActiveRecording, let pendingStop {
            self.pendingStop = nil
            pendingStop.resume(throwing: CameraError.cancelled)
        }
        stateMachine.markIdle()
    }

    /// Applies a new configuration. If the session is currently running (and not recording), it is
    /// reconfigured live; otherwise the configuration is stored for the next ``start()``.
    public func updateConfiguration(_ configuration: CameraConfiguration) async throws {
        // Only a device swap tears the video input out of the session; every other change is
        // applied without interrupting the feed and must not trigger a transition.
        let interruptsPreview = configuration.position != self.configuration.position
        self.configuration = configuration
        recomputeOrientationAngle()
        guard stateMachine.state == .running else { return }
        if interruptsPreview {
            previewTransitionTarget?.beginPreviewTransition()
        }
        do {
            try await engine.apply(configuration)
            // Resolved after the apply: the sensor mounting belongs to the new device.
            await engine.setVideoRotationAngle(recomputeOrientationAngle())
        } catch {
            if interruptsPreview {
                previewTransitionTarget?.endPreviewTransition()
            }
            throw Self.cameraError(from: error)
        }
        if interruptsPreview {
            previewTransitionTarget?.endPreviewTransition()
        }
    }

    // MARK: - Recording

    /// Starts recording video to a library-generated file URL in the temporary directory, named
    /// with the extension of ``CameraConfiguration/fileType``.
    ///
    /// - Throws: ``CameraError/recordingAlreadyInProgress`` if a recording is active,
    ///   ``CameraError/sessionNotRunning`` if the session is not running.
    public func startRecording() async throws {
        try await startRecording(outputURL: Self.makeDefaultRecordingURL(fileType: configuration.fileType))
    }

    /// Starts recording video to the provided file URL.
    ///
    /// - Parameter outputURL: The destination file URL. Its extension must match
    ///   ``CameraConfiguration/fileType`` — a QuickTime take relabelled `.mp4` reads back without its
    ///   audio track, so a mismatch is refused instead of recorded.
    /// - Throws: ``CameraError/unsupportedConfiguration(reason:)`` if the extension does not match
    ///   the configured file type, ``CameraError/recordingAlreadyInProgress`` if a recording is
    ///   active, ``CameraError/sessionNotRunning`` if the session is not running.
    public func startRecording(outputURL: URL) async throws {
        guard configuration.fileType.accepts(outputURL) else {
            throw CameraError.unsupportedConfiguration(
                reason: "Output URL extension '\(outputURL.pathExtension)' does not match the configured file type "
                    + "'\(configuration.fileType.pathExtension)'."
            )
        }
        try stateMachine.beginRecording()
        resetDuration()
        // Resolve the rotation angle HERE rather than trusting the last value pushed by `start()`,
        // `updateConfiguration(_:)` or a device-rotation notification. The angle is baked into the
        // movie connection when recording begins, and the interface can rotate without the device
        // physically moving — an orientation-mask change, iPad multitasking, Stage Manager, a window
        // resize — none of which emit `UIDevice.orientationDidChangeNotification`. Without this the
        // preview (which re-resolves the angle on every layout pass) and the recorded file could
        // disagree, and the take was written in the previously resolved orientation.
        await engine.setVideoRotationAngle(recomputeOrientationAngle())
        do {
            try await engine.startRecording(to: outputURL, configuration: configuration)
        } catch {
            stateMachine.finishRecording()
            throw Self.cameraError(from: error)
        }
    }

    /// Stops the in-progress recording and returns its result.
    ///
    /// - Returns: The ``RecordingResult`` for the finished recording.
    /// - Throws: ``CameraError/noRecordingInProgress`` if no recording is active, or a
    ///   ``CameraError`` describing a recording failure.
    @discardableResult
    public func stopRecording() async throws -> RecordingResult {
        try stateMachine.beginStoppingRecording()
        return try await withCheckedThrowingContinuation { continuation in
            self.pendingStop = continuation
            Task { await self.engine.stopRecording() }
        }
    }

    // MARK: - Duration tracking

    /// An async stream of the recording duration, updated continuously while recording. Yields the
    /// current value immediately on subscription, then ticks during recording (resetting to zero
    /// when a new recording starts). Multiple concurrent consumers are supported.
    ///
    /// ```swift
    /// for await duration in camera.recordingDurationStream() {
    ///     timerLabel = duration.formatted()
    /// }
    /// ```
    public func recordingDurationStream() -> AsyncStream<Duration> {
        let id = UUID()
        let (stream, continuation) = AsyncStream<Duration>.makeStream(
            bufferingPolicy: .bufferingNewest(1)
        )
        durationContinuations[id] = continuation
        continuation.onTermination = { [weak self] _ in
            Task { @MainActor [weak self] in
                self?.durationContinuations.removeValue(forKey: id)
            }
        }
        continuation.yield(currentRecordingDuration)
        return stream
    }

    /// An async stream of completed recordings. This is how consumers receive the result of a
    /// recording that auto-stopped because ``CameraConfiguration/maximumRecordingDuration`` was
    /// reached (no `stopRecording()` caller is awaiting in that case).
    public func recordingFinishedStream() -> AsyncStream<RecordingResult> {
        let id = UUID()
        let (stream, continuation) = AsyncStream<RecordingResult>.makeStream(
            bufferingPolicy: .bufferingNewest(4)
        )
        finishedContinuations[id] = continuation
        continuation.onTermination = { [weak self] _ in
            Task { @MainActor [weak self] in
                self?.finishedContinuations.removeValue(forKey: id)
            }
        }
        return stream
    }

    // MARK: - Event handling

    private func startConsumingEvents() {
        let stream = engine.makeEventStream()
        eventTask = Task { [weak self] in
            for await event in stream {
                guard let self else { return }
                self.handle(event)
            }
        }
    }

    private func handle(_ event: CameraEngineEvent) {
        switch event {
        case .recordingProgress(let duration):
            currentRecordingDuration = duration
            broadcastDuration(duration)

        case .recordingFinished(let result):
            if stateMachine.state.hasActiveRecording {
                stateMachine.finishRecording()
            }
            currentRecordingDuration = .zero
            lastRecordingResult = result
            broadcastDuration(.zero)
            broadcastFinished(result)
            if let pendingStop {
                self.pendingStop = nil
                pendingStop.resume(returning: result)
            }

        case .recordingFailed(let error):
            if stateMachine.state.hasActiveRecording {
                stateMachine.finishRecording()
            }
            if let pendingStop {
                self.pendingStop = nil
                pendingStop.resume(throwing: error)
            }

        case .audioUnavailable(let reason):
            audioUnavailableReason = reason

        case .interrupted, .interruptionEnded, .runtimeError:
            // The engine attempts automatic recovery for these; the public state is unchanged.
            break
        }
    }

    // MARK: - Helpers

    private func ensureAuthorization(_ mediaType: CameraMediaType) async -> Bool {
        switch authorization.status(for: mediaType) {
        case .authorized:
            return true
        case .notDetermined:
            return await authorization.requestAccess(for: mediaType)
        case .denied, .restricted:
            return false
        }
    }

    private func resetDuration() {
        currentRecordingDuration = .zero
        broadcastDuration(.zero)
    }

    private func broadcastDuration(_ duration: Duration) {
        for continuation in durationContinuations.values {
            continuation.yield(duration)
        }
    }

    private func broadcastFinished(_ result: RecordingResult) {
        for continuation in finishedContinuations.values {
            continuation.yield(result)
        }
    }

    @discardableResult
    private func recomputeOrientationAngle() -> CGFloat {
        let angle = currentInterfaceRotationAngle
        previewRotationAngle = angle
        return angle
    }

    /// Re-resolves the interface rotation angle and pushes it to the capture session when it no
    /// longer matches the angle last resolved. Called by ``CameraPreview`` on layout — the one place
    /// that reliably observes every interface rotation, including those the device never physically
    /// performed (and therefore never reported through
    /// `UIDevice.orientationDidChangeNotification`).
    ///
    /// Skipped while a recording is in flight: that take's orientation is already fixed, and its
    /// connection must not be re-angled mid-file. The work is deferred to the next main-actor turn
    /// so observed state is never mutated from inside a layout pass.
    func refreshOrientationIfNeeded() {
        let angle = currentInterfaceRotationAngle
        guard angle != previewRotationAngle, !stateMachine.state.hasActiveRecording else { return }
        Task { @MainActor [weak self] in
            guard let self, !stateMachine.state.hasActiveRecording else { return }
            let current = currentInterfaceRotationAngle
            guard current != previewRotationAngle else { return }
            previewRotationAngle = current
            await engine.setVideoRotationAngle(current)
        }
    }

    /// The orientation that drives preview/recording, derived from the **interface** orientation
    /// (not the physical `UIDevice.current.orientation`). This way the camera honors the host app's
    /// orientation lock: when the app is locked to portrait, `interfaceOrientation` stays `.portrait`
    /// and the preview/recording stay upright instead of following the physical device rotation.
    ///
    private func currentDeviceOrientation() -> DeviceOrientation {
        #if canImport(UIKit)
        switch activeInterfaceOrientation() {
        case .portrait: return .portrait
        case .portraitUpsideDown: return .portraitUpsideDown
        case .landscapeLeft: return .landscapeLeft
        case .landscapeRight: return .landscapeRight
        default: return .portrait
        }
        #else
        return .portrait
        #endif
    }

    #if canImport(UIKit)
    private func activeInterfaceOrientation() -> UIInterfaceOrientation {
        let scenes = UIApplication.shared.connectedScenes.compactMap { $0 as? UIWindowScene }
        let scene = scenes.first { $0.activationState == .foregroundActive } ?? scenes.first
        return scene?.interfaceOrientation ?? .portrait
    }
    #endif

    private func startObservingDeviceOrientation() {
        #if canImport(UIKit)
        UIDevice.current.beginGeneratingDeviceOrientationNotifications()
        orientationObserver = NotificationCenter.default.addObserver(
            forName: UIDevice.orientationDidChangeNotification,
            object: nil,
            queue: .main
        ) { [weak self] _ in
            MainActor.assumeIsolated {
                guard let self else { return }
                let angle = self.recomputeOrientationAngle()
                Task { await self.engine.setVideoRotationAngle(angle) }
            }
        }
        #endif
    }

    private static func cameraError(from error: any Error) -> CameraError {
        (error as? CameraError) ?? .unknown(reason: error.localizedDescription)
    }

    /// Generates a unique file URL in the temporary directory for ``startRecording()``.
    static func makeDefaultRecordingURL(fileType: RecordingFileType) -> URL {
        FileManager.default.temporaryDirectory
            .appendingPathComponent("ASCamera-\(UUID().uuidString)")
            .appendingPathExtension(fileType.pathExtension)
    }
}
