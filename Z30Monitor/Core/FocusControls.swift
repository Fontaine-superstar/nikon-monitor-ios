import Foundation

/// Descriptor-driven focus mode and AF-area choices for the monitor's focus popup.
/// The maps are the ones used by OpenCine's Nikon decoders. The camera's own GetPropDesc is the
/// authority for what can be written on the current photo/movie side; these only label and
/// encode the raw values it advertises.
public enum FocusControls {
    public static let stillFocusProperty: UInt16 = 0xD061
    public static let stillAreaProperty: UInt16 = 0xD05D
    public static let stillAreaPropertyLegacy: UInt16 = 0x501C
    public static let movieFocusProperty: UInt16 = 0xD1FA
    public static let movieAreaProperty: UInt16 = 0xD1F8

    /// Raw value for a requested mode on the active side. OpenCine represents stills AF-A as the
    /// legacy value 5 on StillFocusMode (D061), not as AF-C 1. Video AF-F is 2. A choice not
    /// advertised by the descriptor is never substituted.
    public static func focusModeCode(_ label: String, movie: Bool) -> Int64? {
        switch label {
        case "AF-S": return 0
        case "AF-C": return 1
        case "AF-F": return movie ? 2 : nil
        case "AF-A": return movie ? nil : 5
        case "MF": return 4
        default: return nil
        }
    }

    /// Mode labels in the user's requested order (AF-A, AF-C, AF-S, MF on stills; movie adds
    /// AF-F and has no AF-A). Only labels whose raw code is in the descriptor's writable choices
    /// are returned, so a body that names its choices differently never shows a dead option.
    public static func focusModeLabels(choices: [Int64], movie: Bool) -> [String] {
        let wanted = movie ? ["AF-S", "AF-C", "AF-F", "MF"] : ["AF-A", "AF-C", "AF-S", "MF"]
        let accepted = Set(choices)
        return wanted.filter { label in
            guard let raw = focusModeCode(label, movie: movie) else { return false }
            return accepted.contains(raw)
        }
    }

    /// Ordered AF-area labels for a descriptor on the active side. The order follows the
    /// camera's own advertised enum order; labels come from CameraReadout (which follows
    /// OpenCine). Every advertised, decodable area remains selectable (including Wide-C1/C2).
    public static func areaLabels(choices: [Int64], movie: Bool) -> [String] {
        choices.map { CameraReadout.focusAreaLabel($0, movie: movie) }
    }

    /// Raw value to send for a label the UI displayed, if it is present in this descriptor.
    public static func areaCode(_ label: String, choices: [Int64], movie: Bool) -> Int64? {
        choices.first { CameraReadout.focusAreaLabel($0, movie: movie) == label }
    }
}

/// Whether a touch at a picture point may move the AF point in the current area mode. C1/C2 are
/// wide custom areas: the camera still moves their centre via ChangeAfArea just like Single/Wide-L,
/// so they must remain operable (the header parser was rejecting their larger boxes). Automatic
/// zones (Auto, Auto people/animal, 3D tracking, subject tracking) and MF are not movable points;
/// reporting that explicitly is better than sending a command the body cannot apply. Derived from
/// OpenCine's area labels, not a device model assumption.
public enum FocusTouchPolicy {
    public static func isMovablePoint(area: String) -> Bool {
        switch area {
        case "单点", "微点", "动态区域", "动态区域 S", "动态区域 M", "动态区域 L",
             "宽区域 S", "宽区域 L", "宽区域 L（人）", "宽区域 L（动物）",
             "宽区域 C1", "宽区域 C2":
            return true
        default: return false
        }
    }
}
