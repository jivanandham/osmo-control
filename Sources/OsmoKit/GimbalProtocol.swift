import Foundation

/// How the yaw/pitch/roll values of a rotation command are interpreted.
public enum RotationMode: UInt8, CaseIterable, Identifiable {
    /// Rotate by the given number of degrees from the current attitude.
    case relative = 0x04
    /// Rotate to the given attitude (degrees, relative to the handle's neutral position).
    case absolute = 0x05
    /// Rotate at the given speed (degrees per second) for the given duration.
    case speed = 0x80

    public var id: UInt8 { rawValue }

    public var label: String {
        switch self {
        case .relative: return "Relative"
        case .absolute: return "Absolute"
        case .speed: return "Speed"
        }
    }
}

/// Command builders for the Osmo Mobile gimbal (DUML command set 0x04).
///
/// Wire format verified against traffic captured from the official app
/// (see https://github.com/alkersan/om-research, tested on OM2, OM3 and OM4):
///
/// ```
/// cmdSet 0x04, cmdId 0x14 (angle) or 0x0C (speed)
/// payload: yaw:int16  roll:int16  pitch:int16  mode:uint8  time:uint8
///          (angles/speeds in 0.1°, 0.1°/s; time in 0.1 s)
/// ```
public enum GimbalProtocol {
    public static let gimbalCommandSet: UInt8 = 0x04
    public static let angleCommand: UInt8 = 0x14
    public static let speedCommand: UInt8 = 0x0C

    /// Longest duration one command can carry (255 × 0.1 s).
    public static let maxDuration: TimeInterval = 25.5

    public static func rotate(yaw: Double,
                              pitch: Double,
                              roll: Double = 0,
                              duration: TimeInterval,
                              mode: RotationMode,
                              sequence: UInt16,
                              commandType: UInt8 = 0x00) -> DUMLFrame {
        var payload: [UInt8] = []
        payload += le16(tenths(yaw))
        payload += le16(tenths(roll))
        payload += le16(tenths(pitch))
        payload.append(mode.rawValue)
        payload.append(UInt8(clamping: Int((max(0, duration) * 10).rounded())))
        return DUMLFrame(sequence: sequence,
                         commandType: commandType,
                         commandSet: gimbalCommandSet,
                         commandID: mode == .speed ? speedCommand : angleCommand,
                         payload: payload)
    }

    /// Return to the neutral position (yaw 0, pitch 0, roll 0).
    /// Pan and tilt back to centre. `orientation` keeps the phone in portrait if it was turned.
    public static func recenter(duration: TimeInterval = 1.0, orientation: GimbalOrientation = .landscape,
                                sequence: UInt16) -> DUMLFrame {
        rotate(yaw: 0, pitch: 0, roll: orientation.roll, duration: duration, mode: .absolute, sequence: sequence)
    }

    /// Turns the phone between landscape and portrait with the roll motor (absolute roll 0° or 90°).
    /// DJI's own app has no documented command for this, so it uses the plain rotate command.
    public static func orientation(_ orientation: GimbalOrientation, duration: TimeInterval = 1.2,
                                   sequence: UInt16) -> DUMLFrame {
        rotate(yaw: 0, pitch: 0, roll: orientation.roll, duration: duration, mode: .absolute, sequence: sequence)
    }

    /// Zero speed: stops any motion started with a speed command.
    public static func stop(sequence: UInt16) -> DUMLFrame {
        rotate(yaw: 0, pitch: 0, roll: 0, duration: 0.1, mode: .speed, sequence: sequence)
    }

    static func tenths(_ value: Double) -> Int16 {
        Int16(clamping: Int((value * 10).rounded()))
    }

    static func le16(_ value: Int16) -> [UInt8] {
        let raw = UInt16(bitPattern: value)
        return [UInt8(raw & 0xFF), UInt8(raw >> 8)]
    }
}

/// Information decoded from packets the gimbal sends on its own.
public enum GimbalTelemetry: Equatable {
    /// cmdSet 0x05 / cmdId 0x06: battery push. Verified on OM2–OM4.
    case battery(percent: Int, charging: Bool)
    /// cmdSet 0x04 / cmdId 0x05: gimbal attitude push as used by other DJI
    /// gimbals (pitch, roll, yaw in 0.1°). Experimental on the Osmo Mobile.
    case attitude(pitch: Double, roll: Double, yaw: Double)

    public init?(frame: DUMLFrame) {
        let p = frame.payload
        switch (frame.commandSet, frame.commandID) {
        case (0x05, 0x06) where p.count >= 2:
            self = .battery(percent: Int(p[0]), charging: p[p.count - 1] == 1)
        case (0x04, 0x05) where p.count >= 6 && !frame.isResponse:
            func i16(_ i: Int) -> Double { Double(Int16(bitPattern: UInt16(p[i]) | UInt16(p[i + 1]) << 8)) / 10 }
            self = .attitude(pitch: i16(0), roll: i16(2), yaw: i16(4))
        default:
            return nil
        }
    }
}

/// Which way the phone faces in the clamp.
public enum GimbalOrientation: String, CaseIterable, Sendable {
    case landscape
    case portrait

    /// Absolute roll angle in degrees for this orientation.
    public var roll: Double { self == .portrait ? 90 : 0 }

    public var toggled: GimbalOrientation { self == .portrait ? .landscape : .portrait }

    public var title: String { self == .portrait ? "Portrait" : "Landscape" }
}
