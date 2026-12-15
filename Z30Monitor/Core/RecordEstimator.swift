import Foundation

/// Estimates remaining movie recording time from the body's free card space and the active
/// movie format. Bitrate table + pixel/fps scaling mirror OpenCine `RecordDurationEstimator`
/// (Nikon-published approximate bitrates, UHD 3840×2160 @ 24p reference).
public enum RecordEstimator {
    /// Per-codec base bitrate in Mbps at UHD 24p.
    private static let baseBitrateMbps: [String: Double] = [
        "R3D NE": 600,
        "N-RAW": 470,
        "ProRes RAW HQ": 1700,
        "ProRes 422 HQ": 707,
        "H.265": 190,
        "H.264": 75,
    ]
    private static let fallbackBitrateMbps = 250.0
    private static let referencePixels = 3840.0 * 2160.0
    private static let referenceFrameRate = 24.0

    /// Parsed movie geometry/cadence from labels like "4K 30p", "1080 60p", "6K 25p", "8K 24p".
    public struct Spec: Equatable {
        public let width: Int
        public let height: Int
        public let fps: Int
    }

    public static func parseSpec(_ label: String) -> Spec? {
        let parts = label.split(separator: " ").map(String.init)
        guard parts.count >= 2, let tail = parts.last else { return nil }
        guard tail.hasSuffix("p"), let fps = Int(tail.dropLast()), fps > 0 else { return nil }
        let resolution = parts.dropLast().joined(separator: " ").uppercased()
        let size: (Int, Int)
        switch resolution {
        case "8K": size = (7680, 4320)
        case "6K": size = (6048, 3402)
        case "4K": size = (3840, 2160)
        case "2.5K": size = (2560, 1440)
        case "1080": size = (1920, 1080)
        case "1080P": size = (1920, 1080)
        case "720": size = (1280, 720)
        default:
            let dims = resolution.split(whereSeparator: { $0 == "×" || $0 == "X" || $0 == "x" })
            guard dims.count == 2, let w = Int(dims[0]), let h = Int(dims[1]), w > 0, h > 0 else { return nil }
            size = (w, h)
        }
        return Spec(width: size.0, height: size.1, fps: fps)
    }

    /// Codec short label from a MovieFileType label such as "H.265 10bit MOV" / "ProRes 422 HQ".
    public static func codec(fromFormatLabel label: String) -> String? {
        let trimmed = label.trimmingCharacters(in: .whitespaces)
        guard !trimmed.isEmpty else { return nil }
        // Longest keys first so "ProRes RAW HQ" wins over "ProRes 422 HQ" prefixes.
        for key in baseBitrateMbps.keys.sorted(by: { $0.count > $1.count }) where trimmed.hasPrefix(key) {
            return key
        }
        return nil
    }

    public static func bitrateMbps(codec: String, width: Int, height: Int, fps: Int) -> Double? {
        guard let base = baseBitrateMbps[codec], width > 0, height > 0, fps > 0 else { return nil }
        return base * Double(width) * Double(height) / referencePixels * Double(fps) / referenceFrameRate
    }

    /// Whole seconds of recording remaining, or nil when the format / free space is unknown.
    public static func remainingSeconds(freeBytes: Int64, specLabel: String, formatLabel: String) -> Int? {
        guard freeBytes > 0, let spec = parseSpec(specLabel), let codec = codec(fromFormatLabel: formatLabel),
              let mbps = bitrateMbps(codec: codec, width: spec.width, height: spec.height, fps: spec.fps),
              mbps > 0 else { return nil }
        let seconds = Double(freeBytes) * 8.0 / (mbps * 1_000_000.0)
        guard seconds.isFinite, seconds >= 0 else { return nil }
        return Int(seconds.rounded(.down))
    }

    /// Compact Chinese duration for the storage tile: "1小时23分", "45 分", "不足 1 分".
    public static func durationText(seconds: Int?) -> String? {
        guard let seconds else { return nil }
        if seconds <= 0 { return "不足 1 分" }
        let minutes = seconds / 60
        if minutes < 1 { return "不足 1 分" }
        if minutes < 60 { return "\(minutes) 分" }
        let hours = minutes / 60
        let remain = minutes % 60
        return remain == 0 ? "\(hours) 小时" : "\(hours) 小时 \(remain) 分"
    }
}
