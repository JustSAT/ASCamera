import CoreGraphics
import Testing
@testable import ASCamera

@Suite("Orientation resolver")
struct OrientationResolverTests {
    @Test("Locked portrait is always 90 regardless of device orientation")
    func lockedPortraitIgnoresDevice() {
        for device: DeviceOrientation in [.portrait, .landscapeLeft, .landscapeRight, .portraitUpsideDown, .unknown] {
            #expect(OrientationResolver.rotationAngle(for: .lockedPortrait, deviceOrientation: device) == 90)
        }
    }

    @Test("Locked landscape strategies ignore device orientation")
    func lockedLandscapeIgnoresDevice() {
        #expect(OrientationResolver.rotationAngle(for: .lockedLandscapeLeft, deviceOrientation: .portrait) == 180)
        #expect(OrientationResolver.rotationAngle(for: .lockedLandscapeRight, deviceOrientation: .portrait) == 0)
        // Even if the device is rotated the opposite way, the locked angle holds.
        #expect(OrientationResolver.rotationAngle(for: .lockedLandscapeLeft, deviceOrientation: .landscapeRight) == 180)
        #expect(OrientationResolver.rotationAngle(for: .lockedLandscapeRight, deviceOrientation: .landscapeLeft) == 0)
    }

    @Test("Device strategy follows the physical orientation")
    func deviceStrategyFollowsDevice() {
        #expect(OrientationResolver.rotationAngle(for: .device, deviceOrientation: .portrait) == 90)
        #expect(OrientationResolver.rotationAngle(for: .device, deviceOrientation: .portraitUpsideDown) == 270)
        #expect(OrientationResolver.rotationAngle(for: .device, deviceOrientation: .landscapeLeft) == 180)
        #expect(OrientationResolver.rotationAngle(for: .device, deviceOrientation: .landscapeRight) == 0)
    }

    @Test("Unknown device orientation falls back to portrait")
    func unknownFallsBackToPortrait() {
        #expect(OrientationResolver.rotationAngle(for: .device, deviceOrientation: .unknown) == 90)
    }

    @Test("Front camera swaps the landscape angles and keeps the portrait ones")
    func frontCameraCaptureAngles() {
        #expect(OrientationResolver.rotationAngle(for: .device, deviceOrientation: .landscapeLeft, position: .front) == 0)
        #expect(OrientationResolver.rotationAngle(for: .device, deviceOrientation: .landscapeRight, position: .front) == 180)
        #expect(OrientationResolver.rotationAngle(for: .device, deviceOrientation: .portrait, position: .front) == 90)
        #expect(OrientationResolver.rotationAngle(for: .device, deviceOrientation: .portraitUpsideDown, position: .front) == 270)
        #expect(OrientationResolver.rotationAngle(for: .lockedLandscapeLeft, deviceOrientation: .portrait, position: .front) == 0)
        #expect(OrientationResolver.rotationAngle(for: .lockedLandscapeRight, deviceOrientation: .portrait, position: .front) == 180)
    }

    @Test("Back camera uses the base angles")
    func backCameraCaptureAngles() {
        for strategy in OrientationStrategy.allCases {
            for device: DeviceOrientation in [.portrait, .landscapeLeft, .landscapeRight, .portraitUpsideDown, .unknown] {
                #expect(
                    OrientationResolver.rotationAngle(for: strategy, deviceOrientation: device, position: .back)
                        == OrientationResolver.rotationAngle(for: strategy, deviceOrientation: device)
                )
            }
        }
    }

    @Test("The sensor angle replaces the table angle")
    func sensorAngleWins() {
        for position in CameraPosition.allCases {
            let angle = OrientationResolver.rotationAngle(
                for: .device,
                deviceOrientation: .landscapeLeft,
                position: position,
                sensorAngle: { _ in 270 }
            )
            #expect(angle == 270)
        }
    }

    @Test("The sensor is asked about the orientation the strategy resolves to")
    func sensorAskedForResolvedOrientation() {
        func asked(_ strategy: OrientationStrategy, _ device: DeviceOrientation) -> DeviceOrientation? {
            var orientation: DeviceOrientation?
            _ = OrientationResolver.rotationAngle(
                for: strategy,
                deviceOrientation: device,
                position: .front,
                sensorAngle: { requested in
                    orientation = requested
                    return 0
                }
            )
            return orientation
        }
        #expect(asked(.lockedPortrait, .landscapeLeft) == .portrait)
        #expect(asked(.lockedLandscapeLeft, .portrait) == .landscapeLeft)
        #expect(asked(.lockedLandscapeRight, .portrait) == .landscapeRight)
        #expect(asked(.device, .portraitUpsideDown) == .portraitUpsideDown)
        #expect(asked(.device, .unknown) == .portrait)
    }

    @Test("Without a sensor angle the tables apply")
    func tablesApplyWithoutSensorAngle() {
        #expect(
            OrientationResolver.rotationAngle(
                for: .device, deviceOrientation: .landscapeLeft, position: .front, sensorAngle: { _ in nil }
            ) == 0
        )
        #expect(
            OrientationResolver.rotationAngle(
                for: .device, deviceOrientation: .portrait, position: .back, sensorAngle: { _ in nil }
            ) == 90
        )
    }

    @Test("An angle observed in one orientation gives the angles of the others")
    func calibratedAnglesFollowTheMounting() {
        // A front camera whose sensor is upright in portrait, where the tables say 90.
        let calibration = SensorCalibration(position: .front, orientation: .portrait, angle: 0)
        let expected: [(DeviceOrientation, CGFloat)] = [
            (.portrait, 0), (.landscapeLeft, 270), (.landscapeRight, 90), (.portraitUpsideDown, 180)
        ]
        for (orientation, angle) in expected {
            #expect(OrientationResolver.rotationAngle(for: orientation, calibration: calibration) == angle)
        }
    }

    @Test("A calibration that agrees with the tables changes nothing")
    func calibrationMatchingTablesIsNeutral() {
        for position in CameraPosition.allCases {
            for observed: DeviceOrientation in [.portrait, .landscapeLeft, .landscapeRight, .portraitUpsideDown] {
                let calibration = SensorCalibration(
                    position: position,
                    orientation: observed,
                    angle: OrientationResolver.rotationAngle(
                        for: .device, deviceOrientation: observed, position: position
                    )
                )
                for asked: DeviceOrientation in [.portrait, .landscapeLeft, .landscapeRight, .portraitUpsideDown] {
                    #expect(
                        OrientationResolver.rotationAngle(for: asked, calibration: calibration)
                            == OrientationResolver.rotationAngle(
                                for: .device, deviceOrientation: asked, position: position
                            )
                    )
                }
            }
        }
    }
}
