import Foundation

/// When the camera's burst-speed property may be shown.
///
/// Only Low-speed Continuous (CL, 0x8010) has a camera-menu-configurable frame rate on the
/// supported Nikon Z bodies (e.g. Z 30 custom setting d1 controls CL from 1–4 fps, while CH is
/// fixed at about 5 fps and CH+ about 11 fps; see Nikon Z 30 Reference Guide "d1: CL-mode
/// shooting speed"). The body's PTP descriptor can still report the ContinuousSpeedHigh property
/// as writable on some models even though its speed is not operator-adjustable — that was the
/// false "速度设置" column in High-speed continuous. Therefore only CL may show a speed picker,
/// and only when the descriptor is writable and enumerates at least two values. Single, self-
/// timer, CH, CH+, C15–C120 and read-only descriptors stay hidden.
public enum DriveSpeedAvailability {
    /// `releaseRaw` is StillCaptureMode 0x5013. `editable` is the model's camera-confirmed
    /// writability/choices gate for the drive dial (false for stand-by samples or read-only).
    public static func allowed(releaseRaw: Int64?, editable: Bool) -> Bool {
        guard editable, let raw = releaseRaw.map({ UInt16(truncatingIfNeeded: $0) }) else { return false }
        return raw == 0x8010
    }
}
