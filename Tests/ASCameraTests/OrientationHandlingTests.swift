import CoreGraphics
import Foundation
import Testing
@testable import ASCamera

@MainActor
@Suite("Camera orientation handling")
struct OrientationHandlingTests {
    @Test("Locked orientation produces a fixed preview angle at init")
    func lockedPreviewAngle() {
        let portrait = Camera.makeForTesting(
            configuration: CameraConfiguration().orientation(.lockedPortrait)
        )
        #expect(portrait.previewRotationAngle == 90)

        let landscapeRight = Camera.makeForTesting(
            configuration: CameraConfiguration().orientation(.lockedLandscapeRight)
        )
        #expect(landscapeRight.previewRotationAngle == 0)

        let landscapeLeft = Camera.makeForTesting(
            configuration: CameraConfiguration().orientation(.lockedLandscapeLeft)
        )
        #expect(landscapeLeft.previewRotationAngle == 180)
    }

    @Test("Start pushes the resolved rotation angle to the engine")
    func anglePushedToEngineOnStart() async throws {
        let engine = FakeCameraEngine()
        let camera = Camera.makeForTesting(
            configuration: CameraConfiguration().orientation(.lockedPortrait),
            engine: engine
        )
        try await camera.start()
        #expect(await engine.lastRotationAngle == 90)
    }

    @Test("Recording start resolves the rotation angle again instead of reusing the last pushed one")
    func anglePushedToEngineOnRecordingStart() async throws {
        let engine = FakeCameraEngine()
        let camera = Camera.makeForTesting(
            configuration: CameraConfiguration().orientation(.lockedPortrait),
            engine: engine
        )
        try await camera.start()
        // Drop the angle recorded by `start()` so only a fresh push can satisfy the expectation
        // below — the interface can rotate between starting the session and starting a recording
        // without the device physically moving, and nothing would report that.
        await engine.clearRotationAngle()

        try await camera.startRecording(outputURL: URL(fileURLWithPath: "/tmp/ascamera-test.mov"))

        #expect(await engine.rotationAngleAtRecordingStart == 90)
        #expect(await engine.lastRotationAngle == 90)
    }

    @Test("A failed recording start still resolved the angle first")
    func anglePushedEvenWhenRecordingStartFails() async throws {
        let engine = FakeCameraEngine()
        await engine.setStartRecordingError(.recordingFailed(reason: "no disk space"))
        let camera = Camera.makeForTesting(
            configuration: CameraConfiguration().orientation(.lockedLandscapeLeft),
            engine: engine
        )
        try await camera.start()
        await engine.clearRotationAngle()

        await #expect(throws: CameraError.self) {
            try await camera.startRecording(outputURL: URL(fileURLWithPath: "/tmp/ascamera-test.mov"))
        }

        #expect(await engine.rotationAngleAtRecordingStart == 180)
    }

    @Test("updateConfiguration re-resolves the preview angle for the new strategy")
    func updateConfigurationUpdatesAngle() async throws {
        let camera = Camera.makeForTesting(
            configuration: CameraConfiguration().orientation(.lockedPortrait)
        )
        #expect(camera.previewRotationAngle == 90)

        try await camera.updateConfiguration(
            CameraConfiguration().orientation(.lockedLandscapeLeft)
        )
        #expect(camera.previewRotationAngle == 180)
        #expect(camera.configuration.orientation == .lockedLandscapeLeft)
    }

    @Test("Front camera in landscape uses the swapped angle for both the recording and the preview")
    func frontCameraLandscapeAngle() async throws {
        let engine = FakeCameraEngine()
        let camera = Camera.makeForTesting(
            configuration: CameraConfiguration().orientation(.lockedLandscapeLeft).position(.front),
            engine: engine
        )
        try await camera.start()
        await engine.clearRotationAngle()

        try await camera.startRecording(outputURL: URL(fileURLWithPath: "/tmp/ascamera-test.mov"))

        #expect(await engine.rotationAngleAtRecordingStart == 0)
        #expect(camera.previewRotationAngle == 0)
    }

    @Test("Switching to the front camera pushes its landscape recording angle")
    func switchToFrontCameraPushesSwappedAngle() async throws {
        let engine = FakeCameraEngine()
        let camera = Camera.makeForTesting(
            configuration: CameraConfiguration().orientation(.lockedLandscapeLeft),
            engine: engine
        )
        try await camera.start()
        #expect(await engine.lastRotationAngle == 180)

        try await camera.updateConfiguration(camera.configuration.position(.front))

        #expect(await engine.lastRotationAngle == 0)
        #expect(camera.previewRotationAngle == 0)
    }

    @Test("The angle the capture device reports is pushed to the engine and the preview")
    func sensorAngleIsPushed() async throws {
        let engine = FakeCameraEngine()
        engine.setSensorAngles([.back: 90, .front: 0])
        let camera = Camera.makeForTesting(
            configuration: CameraConfiguration().orientation(.lockedPortrait).position(.front),
            engine: engine
        )
        try await camera.start()

        #expect(await engine.lastRotationAngle == 0)
        #expect(camera.previewRotationAngle == 0)
    }

    @Test("Switching cameras pushes the angle of the new device, not of the old one")
    func switchCameraPushesNewDeviceAngle() async throws {
        let engine = FakeCameraEngine()
        engine.setSensorAngles([.back: 90, .front: 0])
        let camera = Camera.makeForTesting(
            configuration: CameraConfiguration().orientation(.lockedPortrait),
            engine: engine
        )
        try await camera.start()
        #expect(await engine.lastRotationAngle == 90)

        try await camera.updateConfiguration(camera.configuration.position(.front))

        #expect(await engine.lastRotationAngle == 0)
        #expect(camera.previewRotationAngle == 0)
    }

    @Test("Without an engine angle the calibration observed by the preview is pushed")
    func previewCalibrationIsPushed() async throws {
        let engine = FakeCameraEngine()
        let camera = Camera.makeForTesting(
            configuration: CameraConfiguration().orientation(.lockedPortrait).position(.front),
            engine: engine
        )
        camera.updateSensorCalibration(SensorCalibration(position: .front, orientation: .portrait, angle: 0))
        try await camera.start()

        #expect(await engine.lastRotationAngle == 0)
        #expect(camera.previewRotationAngle == 0)
    }

    @Test("A calibration of one camera does not apply to the other")
    func calibrationIsPerCamera() async throws {
        let engine = FakeCameraEngine()
        let camera = Camera.makeForTesting(
            configuration: CameraConfiguration().orientation(.lockedPortrait),
            engine: engine
        )
        camera.updateSensorCalibration(SensorCalibration(position: .front, orientation: .portrait, angle: 0))
        try await camera.start()
        #expect(await engine.lastRotationAngle == 90)

        try await camera.updateConfiguration(camera.configuration.position(.front))
        #expect(await engine.lastRotationAngle == 0)
    }

    @Test("The angle the engine reports stands when the preview calibration agrees with it")
    func engineAngleStandsWhenCalibrationAgrees() async throws {
        let engine = FakeCameraEngine()
        engine.setSensorAngles([.front: 180])
        let camera = Camera.makeForTesting(
            configuration: CameraConfiguration().orientation(.lockedPortrait).position(.front),
            engine: engine
        )
        camera.updateSensorCalibration(SensorCalibration(position: .front, orientation: .portrait, angle: 180))
        try await camera.start()

        #expect(await engine.lastRotationAngle == 180)
    }

    @Test("A preview calibration that disagrees with the engine corrects the preview and the recording")
    func calibrationCorrectsEngineAngle() async throws {
        let engine = FakeCameraEngine()
        // The device answers for the interface orientation as if it were the body orientation;
        // the preview layer saw the angle that is actually level.
        engine.setSensorAngles([.back: 90])
        let camera = Camera.makeForTesting(
            configuration: CameraConfiguration().orientation(.lockedPortrait),
            engine: engine
        )
        camera.updateSensorCalibration(SensorCalibration(position: .back, orientation: .portrait, angle: 180))
        try await camera.start()

        #expect(camera.previewRotationAngle == 180)
        #expect(await engine.lastRotationAngle == 180)

        await engine.clearRotationAngle()
        try await camera.startRecording(outputURL: URL(fileURLWithPath: "/tmp/ascamera-test.mov"))

        #expect(await engine.rotationAngleAtRecordingStart == 180)
    }

    @Test("Switching cameras corrects only the camera that has a calibration")
    func calibrationAppliesOnlyToItsCameraWithEngineAngles() async throws {
        let engine = FakeCameraEngine()
        engine.setSensorAngles([.back: 90, .front: 270])
        let camera = Camera.makeForTesting(
            configuration: CameraConfiguration().orientation(.lockedPortrait),
            engine: engine
        )
        camera.updateSensorCalibration(SensorCalibration(position: .back, orientation: .portrait, angle: 180))
        try await camera.start()
        #expect(await engine.lastRotationAngle == 180)

        try await camera.updateConfiguration(camera.configuration.position(.front))

        #expect(await engine.lastRotationAngle == 270)
        #expect(camera.previewRotationAngle == 270)

        camera.updateSensorCalibration(SensorCalibration(position: .front, orientation: .portrait, angle: 0))
        try await camera.updateConfiguration(camera.configuration.position(.back))
        try await camera.updateConfiguration(camera.configuration.position(.front))

        #expect(await engine.lastRotationAngle == 0)
        #expect(camera.previewRotationAngle == 0)
    }

    @Test("A front camera calibration corrects the engine angle of the front camera")
    func frontCalibrationCorrectsEngineAngle() async throws {
        let engine = FakeCameraEngine()
        engine.setSensorAngles([.front: 270])
        let camera = Camera.makeForTesting(
            configuration: CameraConfiguration().orientation(.lockedPortrait).position(.front),
            engine: engine
        )
        camera.updateSensorCalibration(SensorCalibration(position: .front, orientation: .portrait, angle: 90))
        try await camera.start()

        #expect(await engine.lastRotationAngle == 90)
        #expect(camera.previewRotationAngle == 90)
    }
}
