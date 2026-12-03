import CoreGraphics
import Foundation

/// A device physical orientation, decoupled from UIKit so the mapping logic stays pure and
/// unit-testable.
enum DeviceOrientation: Sendable, Equatable {
    case portrait
    case portraitUpsideDown
    case landscapeLeft
    case landscapeRight
    /// Face up/down or genuinely unknown — callers should fall back to a sensible default.
    case unknown
}

/// The rotation angle one camera was seen to need in one interface orientation.
///
/// It tells how the sensor is mounted, which is enough to work out the angle for every other
/// orientation (see ``OrientationResolver/rotationAngle(for:calibration:)``), and how far the
/// interface is turned from the camera body where the device reports its own angles (see
/// ``OrientationResolver/rotationAngle(for:calibration:sensorAngle:)``).
struct SensorCalibration: Sendable, Equatable {
    let position: CameraPosition
    let orientation: DeviceOrientation
    let angle: CGFloat
}

/// Resolves an ``OrientationStrategy`` (plus the current device orientation) into the clockwise
/// video rotation angle, in degrees, expected by `AVCaptureConnection.videoRotationAngle`.
///
/// This type is intentionally pure (no AVFoundation, no UIKit, no shared state) so the orientation
/// rules can be exhaustively unit tested. The chosen convention is:
///
/// | Orientation          | Angle |
/// |----------------------|-------|
/// | portrait             | 90°   |
/// | portrait upside down | 270°  |
/// | landscape left       | 180°  |
/// | landscape right      | 0°    |
///
/// Locked strategies always return their fixed angle and ignore the device orientation, which is
/// what guarantees the preview *and* the exported video stay fixed regardless of how the device is
/// physically rotated.
enum OrientationResolver {
    static let portraitAngle: CGFloat = 90
    static let portraitUpsideDownAngle: CGFloat = 270
    static let landscapeLeftAngle: CGFloat = 180
    static let landscapeRightAngle: CGFloat = 0

    /// The rotation angle (degrees, clockwise) for the given strategy and device orientation, as
    /// seen by the back camera. Use ``rotationAngle(for:deviceOrientation:position:)`` for a
    /// connection fed by a concrete camera.
    static func rotationAngle(
        for strategy: OrientationStrategy,
        deviceOrientation: DeviceOrientation
    ) -> CGFloat {
        switch strategy {
        case .lockedPortrait:
            return portraitAngle
        case .lockedLandscapeLeft:
            return landscapeLeftAngle
        case .lockedLandscapeRight:
            return landscapeRightAngle
        case .device:
            return angle(for: deviceOrientation)
        }
    }

    /// The rotation angle (degrees, clockwise) for the preview and recording connections of the
    /// camera at `position`. The front sensor is mounted opposite to the back one, so its
    /// landscape angles are swapped — reusing the back-camera angle turns landscape front-camera
    /// frames upside down. Preview mirroring only flips horizontally, so the preview needs the
    /// same angle as the recording.
    static func rotationAngle(
        for strategy: OrientationStrategy,
        deviceOrientation: DeviceOrientation,
        position: CameraPosition
    ) -> CGFloat {
        let angle = rotationAngle(for: strategy, deviceOrientation: deviceOrientation)
        guard position == .front else { return angle }
        switch angle {
        case landscapeLeftAngle:
            return landscapeRightAngle
        case landscapeRightAngle:
            return landscapeLeftAngle
        default:
            return angle
        }
    }

    /// The rotation angle for the camera at `position`, preferring the angle the capture device
    /// itself reports for the orientation the strategy resolves to.
    ///
    /// The fixed tables above describe the sensor mounting of older iPhones. Newer devices mount
    /// their cameras differently — the Center Stage front camera of the iPhone 17 line and the
    /// iPad cameras — so a table angle turns their video a quarter or half turn. `sensorAngle`
    /// asks the device; when it cannot answer (older systems, test doubles) the tables apply.
    static func rotationAngle(
        for strategy: OrientationStrategy,
        deviceOrientation: DeviceOrientation,
        position: CameraPosition,
        sensorAngle: (DeviceOrientation) -> CGFloat?
    ) -> CGFloat {
        let orientation = resolvedOrientation(for: strategy, deviceOrientation: deviceOrientation)
        if let angle = sensorAngle(orientation) {
            return angle
        }
        return rotationAngle(for: strategy, deviceOrientation: deviceOrientation, position: position)
    }

    /// The rotation angle for `orientation`, worked out from an angle observed on the same camera.
    ///
    /// Turning the device turns every sensor by the same amount, so a camera mounted differently
    /// from the tables is off by one constant angle in all orientations. The calibration gives
    /// that constant; the tables give how the angle moves between orientations.
    static func rotationAngle(
        for orientation: DeviceOrientation,
        calibration: SensorCalibration
    ) -> CGFloat {
        func tableAngle(_ orientation: DeviceOrientation) -> CGFloat {
            rotationAngle(for: .device, deviceOrientation: orientation, position: calibration.position)
        }
        let mountingOffset = calibration.angle - tableAngle(calibration.orientation)
        let angle = (tableAngle(orientation) + mountingOffset).truncatingRemainder(dividingBy: 360)
        return angle < 0 ? angle + 360 : angle
    }

    /// The rotation angle for `orientation` on a device that can be asked for it, corrected by an
    /// angle observed on the preview layer of the same camera.
    ///
    /// The device answers for an orientation of its body. ``Camera`` asks it about the interface
    /// orientation, and the two can be a constant turn apart — the inner screen of a foldable is
    /// landscape while the half that carries the camera is held upright. The preview layer knows
    /// where it sits in the interface, so the angle it observed gives that constant; the device
    /// gives how the angle moves between orientations. When both agree the device angle stands.
    /// Without a device angle the tables take its place (see ``rotationAngle(for:calibration:)``).
    static func rotationAngle(
        for orientation: DeviceOrientation,
        calibration: SensorCalibration,
        sensorAngle: (DeviceOrientation) -> CGFloat?
    ) -> CGFloat {
        guard let deviceAngle = sensorAngle(orientation),
              let calibratedDeviceAngle = sensorAngle(calibration.orientation) else {
            return rotationAngle(for: orientation, calibration: calibration)
        }
        let interfaceOffset = calibration.angle - calibratedDeviceAngle
        let angle = (deviceAngle + interfaceOffset).truncatingRemainder(dividingBy: 360)
        return angle < 0 ? angle + 360 : angle
    }

    /// The interface orientation a strategy resolves to: the fixed one for locked strategies, the
    /// current one (portrait when unknown) for ``OrientationStrategy/device``.
    static func resolvedOrientation(
        for strategy: OrientationStrategy,
        deviceOrientation: DeviceOrientation
    ) -> DeviceOrientation {
        switch strategy {
        case .lockedPortrait:
            return .portrait
        case .lockedLandscapeLeft:
            return .landscapeLeft
        case .lockedLandscapeRight:
            return .landscapeRight
        case .device:
            return deviceOrientation == .unknown ? .portrait : deviceOrientation
        }
    }

    private static func angle(for orientation: DeviceOrientation) -> CGFloat {
        switch orientation {
        case .portrait:
            return portraitAngle
        case .portraitUpsideDown:
            return portraitUpsideDownAngle
        case .landscapeLeft:
            return landscapeLeftAngle
        case .landscapeRight:
            return landscapeRightAngle
        case .unknown:
            // Default to portrait when the physical orientation can't be determined.
            return portraitAngle
        }
    }
}
