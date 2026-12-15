import Foundation

/// Photo and movie properties can coexist on a Nikon body. Zero means no known property.
/// Ported from the Java `CameraReadout` enum, including every label and decoding branch.
public enum CameraReadout: CaseIterable, Hashable, Identifiable {
    case program, release, focus, afArea, adl, picture, whiteBalance, quality, videoFormat, size, crop, vr, silent
    case battery, card, shutter, aperture, iso, autoIso, ev, metering, remaining

    public static let unavailable = "—"
    static let exactPhotoShutter: UInt16 = 0xD100

    /// Stable identity for SwiftUI lists (keeps Core free of any UIKit/SwiftUI import).
    public var id: String {
        switch self {
        case .program: return "program"; case .release: return "release"; case .focus: return "focus"; case .afArea: return "afArea"
        case .adl: return "adl"; case .picture: return "picture"; case .whiteBalance: return "whiteBalance"; case .quality: return "quality"
        case .videoFormat: return "videoFormat"; case .size: return "size"; case .crop: return "crop"; case .vr: return "vr"
        case .silent: return "silent"; case .battery: return "battery"; case .card: return "card"; case .shutter: return "shutter"
        case .aperture: return "aperture"; case .iso: return "iso"; case .autoIso: return "autoIso"; case .ev: return "ev"
        case .metering: return "metering"; case .remaining: return "remaining"
        }
    }

    public static let all: [CameraReadout] = [
        .program, .release, .focus, .afArea, .adl, .picture, .whiteBalance, .quality, .videoFormat, .size, .crop,
        .vr, .silent, .battery, .card, .shutter, .aperture, .iso, .autoIso, .ev, .metering, .remaining
    ]

    public var label: String {
        switch self {
        case .program: return "模式"; case .release: return "释放"; case .focus: return "对焦"; case .afArea: return "区域"
        case .adl: return "D-Lighting"; case .picture: return "优化校准"; case .whiteBalance: return "白平衡"
        case .quality: return "画质"; case .videoFormat: return "文件格式"; case .size: return "尺寸"; case .crop: return "画幅"
        case .vr: return "防抖"; case .silent: return "静音"; case .battery: return "电量"; case .card: return "存储卡"
        case .shutter: return "快门"; case .aperture: return "光圈"; case .iso: return "ISO"; case .autoIso: return "自动 ISO"
        case .ev: return "补偿"; case .metering: return "测光"; case .remaining: return "余量"
        }
    }

    var photoCode: UInt16 {
        switch self {
        case .program: return 0x500E; case .release: return 0x5013; case .focus: return 0xD061; case .afArea: return 0x501C
        case .adl: return 0xD14E; case .picture: return 0xD200; case .whiteBalance: return 0x5005; case .quality: return 0x5004
        case .videoFormat: return 0; case .size: return 0x5003; case .crop: return 0xD030; case .vr: return 0xD138
        case .silent: return 0xD315; case .battery: return 0x5001; case .card: return 0xD0A4; case .shutter: return 0x500D
        case .aperture: return 0x5007; case .iso: return 0x500F; case .autoIso: return 0xD054; case .ev: return 0x5010
        case .metering: return 0x500B; case .remaining: return 0xD1F1
        }
    }

    var movieCode: UInt16 {
        switch self {
        case .program: return 0x500E; case .release: return 0; case .focus: return 0xD1FA; case .afArea: return 0xD1F8
        case .adl: return 0xD23B; case .picture: return 0xD237; case .whiteBalance: return 0xD23A; case .quality: return 0
        case .videoFormat: return 0xD0AF; case .size: return 0; case .crop: return 0xD20F; case .vr: return 0xD1F9
        case .silent: return 0; case .battery: return 0x5001; case .card: return 0xD0A4; case .shutter: return 0xD1A8
        case .aperture: return 0xD1A9; case .iso: return 0xD1AA; case .autoIso: return 0xD0AD; case .ev: return 0xD1AB
        case .metering: return 0xD1AF; case .remaining: return 0
        }
    }

    var bytes: Int {
        switch self {
        case .program: return 2; case .release: return 2; case .focus: return 1; case .afArea: return 2; case .adl: return 1
        case .picture: return 2; case .whiteBalance: return 2; case .quality: return 1; case .videoFormat: return 1; case .size: return 0
        case .crop: return 1; case .vr: return 1; case .silent: return 1; case .battery: return 1; case .card: return 4
        case .shutter: return 4; case .aperture: return 2; case .iso: return 2; case .autoIso: return 1; case .ev: return 2
        case .metering: return 2; case .remaining: return 4
        }
    }

    public func code(movie: Bool) -> UInt16 { movie ? movieCode : photoCode }

    public func decode(movie: Bool, _ data: [UInt8]) -> String {
        if self == .picture {
            if data.count != 1 && data.count != 2 { return CameraReadout.unavailable }
        } else {
            let expected = (self == .iso && movie) ? 4 : bytes
            if data.isEmpty || (expected != 0 && data.count != expected) { return CameraReadout.unavailable }
        }
        if self == .size {
            var c = Ptp.Cursor(data)
            guard let size = try? c.string() else { return CameraReadout.unavailable }
            return size.range(of: #"^[0-9]{2,5}\s*[xX×]\s*[0-9]{2,5}$"#, options: .regularExpression) != nil
                ? size.replacingOccurrences(of: #"\s*[xX×]\s*"#, with: "×", options: .regularExpression)
                : CameraReadout.unavailable
        }
        var value: Int64 = 0
        for i in 0..<data.count { value |= Int64(data[i]) << (8 * i) }
        return display(value, movie: movie)
    }

    func decodeProperty(_ property: UInt16, movie: Bool, _ data: [UInt8]) -> String {
        if self == .shutter && property == CameraReadout.exactPhotoShutter {
            return data.count == 4 ? CameraReadout.shutterRatio(Int64(Int32(bitPattern: Ptp.u32(data, 0)))) : CameraReadout.unavailable
        }
        return decode(movie: movie, data)
    }

    public func display(_ value: Int64, movie: Bool) -> String {
        let number = Int32(truncatingIfNeeded: value)
        switch self {
        case .program:
            if number >= 1 && number <= 4 { return CameraReadout.choice(number, 1, "M", "P", "A", "S") }
            if number == 0x8010 { return "AUTO" }
            return CameraReadout.choice(number, 0x8050, "U1", "U2", "U3")
        case .release:
            return CameraReadout.releaseModeLabel(value)
        case .focus: return CameraReadout.focusModeLabel(value, movie: movie)
        case .afArea: return CameraReadout.focusAreaLabel(value, movie: movie)
        case .adl: return CameraReadout.choice(number, 0, "自动", "关", "低", "标准", "高", "极高")
        case .picture:
            if number >= 201 && number <= 209 { return "C\(number - 200)" }
            if number >= 101 && number <= 120 {
                return CameraReadout.choice(number, 101, "梦幻", "清晨", "流行", "星期日", "低沉", "戏剧", "静寂", "漂白",
                                            "忧郁", "纯净", "牛仔布", "玩具", "棕褐", "蓝色", "红色", "粉色", "木炭", "石墨", "双色", "碳素")
            }
            if movie && number == 100 { return "同拍照" }
            return CameraReadout.choice(number, 1, "标准", "自然", "鲜艳", "单色", "人像", "风景", "平面", "自动")
        case .whiteBalance:
            // Nikon WB mode codes (OpenCine `wbModeNames`): 0x0002 Auto, 0x0004 Sunny,
            // 0x0005 Fluorescent, 0x0006 Incandescent, 0x0007 Flash, 0x8010 Cloudy,
            // 0x8011 Shade, 0x8012 Color temp, 0x8013 Preset, 0x8015 Same as photo,
            // 0x8016 Natural auto.
            switch number {
            case 0x0002: return "自动"
            case 0x0004: return "晴天"
            case 0x0005: return "荧光灯"
            case 0x0006: return "白炽灯"
            case 0x0007: return "闪光灯"
            case 0x8010: return "阴天"
            case 0x8011: return "阴影"
            case 0x8012: return "色温"
            case 0x8013: return "预设"
            case 0x8015: return "同拍照"
            case 0x8016: return "自然自动"
            default: return CameraReadout.unavailable
            }
        case .quality: return CameraReadout.choice(number, 0, "JPEG 基本", "JPEG 基本★", "JPEG 标准", "JPEG 标准★",
                                                  "JPEG 精细", "JPEG 精细★", "TIFF", "RAW", "RAW+JPEG 基本", "RAW+JPEG 基本★",
                                                  "RAW+JPEG 标准", "RAW+JPEG 标准★", "RAW+JPEG 精细", "RAW+JPEG 精细★")
        case .videoFormat:
            // MovieFileType (0xD0AF) packs [unused:u8][codec:u8][bit depth:u8][container:u8]:
            // 0x0001_0A00 = H.265, 10-bit, MOV. Photo mode has no code (0).
            if movie { return CameraReadout.movieFileTypeLabel(value) }
            return CameraReadout.unavailable
        case .crop: return CameraReadout.choice(number, 1, "DX", "1:1", "16:9")
        case .vr: return CameraReadout.choice(number, 0, "关", "标准", "运动")
        case .silent, .autoIso: return CameraReadout.choice(number, 0, "关", "开")
        case .battery: return (value <= 100 && value >= 0) ? "\(value)%" : CameraReadout.unavailable
        case .card:
            if value & 1 != 0 { return "无卡" }
            if value & 2 != 0 { return "卡错误" }
            if value & 4 != 0 { return "未格式化" }
            if value & 8 != 0 { return "卡已满" }
            if value & (1 << 11) != 0 { return "写保护" }
            return ""
        case .shutter:
            if value == 0xFFFFFFFF { return "B 门" }
            if value == 0xFFFFFFFD { return "T 门" }
            if movie { return CameraReadout.shutterRatio(value) }
            if value <= 0 || value > 90_000_000 { return CameraReadout.unavailable }
            return value >= 10000 ? CameraReadout.format(Double(value) / 10000.0) + "″" : "1/" + String(Int((10000.0 / Double(value)).rounded()))
        case .aperture: return (value >= 50 && value <= 12800) ? "f/" + CameraReadout.format(Double(value) / 100.0) : CameraReadout.unavailable
        case .iso:
            if !movie && value == 0xFFFF { return "自动" }
            return (value >= 25 && value <= 65534) ? String(value) : CameraReadout.unavailable
        case .ev:
            let stops = Double(Int16(truncatingIfNeeded: value)) / 1000.0
            return abs(stops) <= 10 ? String(format: "%+.1f EV", stops) : CameraReadout.unavailable
        case .metering:
            if number == 0x8010 { return "亮部重点" }
            return CameraReadout.choice(number, 2, "中央重点", "矩阵", "点测光")
        case .remaining: return (value >= 0 && value <= 999999) ? "\(value) 张" : CameraReadout.unavailable
        // `.size` is a PTP string and is decoded in `decode(movie:_:)`; it has no numeric display.
        case .size: return CameraReadout.unavailable
        }
    }

    /// AF-area mode raw value → Chinese menu label. Tables follow OpenCine `movieFocusArea` /
    /// `stillFocusArea`: the movie map (0x501C / `MovieFocusMeteringMode` 0xD1F8) plus the
    /// stills-only dynamic / 3D-tracking / pinpoint areas.
    public static func focusAreaLabel(_ value: Int64, movie: Bool) -> String {
        switch UInt16(truncatingIfNeeded: value) {
        case 0x8010: return "单点"
        case 0x8011: return "自动区域"
        case 0x0002: return "动态区域"
        case 0x8012: return "3D 跟踪"
        case 0x8013: return "动态区域 S"
        case 0x8014: return "动态区域 L"
        case 0x8017: return "微点"
        case 0x8018: return "宽区域 S"
        case 0x8019: return "宽区域 L"
        case 0x801A: return "宽区域 L（人）"
        case 0x801B: return "宽区域 L（动物）"
        case 0x801E: return "宽区域 C1"
        case 0x801F: return "宽区域 C2"
        case 0x8020: return "自动区域（人）"
        case 0x8021: return "自动区域（动物）"
        case 0x8033: return "对象跟踪"
        default: return CameraReadout.unavailable
        }
    }

    /// Focus-mode raw value → label (OpenCine `movieFocusMode` / `stillFocusModeD061`).
    /// Photo 0xD061: 0 AF-S · 1 AF-C · 2 AF-A · 4 MF · 5 (legacy AF-A). Movie 0xD1FA: 0 AF-S ·
    /// 1 AF-C · 2 AF-F · 3 / 4 MF.
    public static func focusModeLabel(_ value: Int64, movie: Bool) -> String {
        switch (UInt8(truncatingIfNeeded: value), movie) {
        case (0, _): return "AF-S"
        case (1, _): return "AF-C"
        case (2, true): return "AF-F"
        case (2, false): return "AF-A"
        case (5, false): return "AF-A"
        case (3, true), (4, _): return "MF"
        default: return CameraReadout.unavailable
        }
    }

    /// Release / drive mode (`StillCaptureMode` 0x5013) raw value → Chinese menu label.
    /// Values follow OpenCine `StillDriveMode` (Z-lineup union): 0x0001 Single · 0x8010 CL ·
    /// 0x0002 CH · 0x8019 CH+ · 0x8011 self-timer · 0x8100 quick dial · 0x810F/0x811E/0x813C/0x8178
    /// high-speed frame C15/C30/C60/C120. Unknown values fall back to a generic label instead of
    /// exposing the raw property address in the picker.
    public static func releaseModeLabel(_ value: Int64) -> String {
        switch UInt16(truncatingIfNeeded: value) {
        case 0x0001: return "单张"
        case 0x0002: return "高速连拍"
        case 0x8010: return "低速连拍"
        case 0x8019: return "高速连拍+"
        case 0x8011: return "自拍"
        case 0x8100: return "快速设置"
        case 0x810F: return "高速连拍 C15"
        case 0x811E: return "高速连拍 C30"
        case 0x813C: return "高速连拍 C60"
        case 0x8178: return "高速连拍 C120"
        default: return "其他释放模式"
        }
    }

    /// Picker order requested for the drive drum: 单张, 低速连拍, 高速连拍, 高速连拍+,
    /// C15, C30, any higher C modes, then 自拍 last (quick-dial position before self-timer).
    public static func releaseSortRank(_ value: Int64) -> Int {
        let raw = UInt16(truncatingIfNeeded: value)
        switch raw {
        case 0x0001: return 0           // 单张
        case 0x8010: return 1           // 低速连拍
        case 0x0002: return 2           // 高速连拍
        case 0x8019: return 3           // 高速连拍+
        case 0x810F: return 4           // C15
        case 0x811E: return 5           // C30
        case 0x813C: return 6           // C60
        case 0x8178: return 7           // C120
        case 0x8100: return 98          // 快速设置
        case 0x8011: return 99          // 自拍
        default:
            if raw >= 0x8100 && raw <= 0x81FF { return 10 + Int(raw & 0xFF) / 4 } // other/higher C modes
            return 50
        }
    }

    /// Sorts the body's advertised release values into the requested picker order while keeping
    /// duplicates/unknown values reachable (stable for equal ranks).
    public static func sortedReleaseValues(_ values: [Int64]) -> [Int64] {
        values.enumerated().sorted { a, b in
            let ra = releaseSortRank(a.element), rb = releaseSortRank(b.element)
            return ra == rb ? a.offset < b.offset : ra < rb
        }.map { $0.element }
    }

    /// True for drive modes that keep firing while the shutter is held (OpenCine
    /// `StillDriveMode.isContinuous`): CH, CL, CH+, and high-speed frame capture C15…C120.
    public static func isContinuousRelease(_ value: Int64?) -> Bool {
        guard let value else { return false }
        switch UInt16(truncatingIfNeeded: value) {
        case 0x0002, 0x8010, 0x8019, 0x810F, 0x811E, 0x813C, 0x8178: return true
        default: return false
        }
    }

    /// Decodes Nikon MovieFileType (0xD0AF) into a compact label such as "H.265 10bit MOV",
    /// "H.264 8bit MP4" or "N-RAW 12bit NEV". Unknown codec bytes fall back to a hex byte so a
    /// newer format is still visible instead of "—".
    public static func movieFileTypeLabel(_ value: Int64) -> String {
        let v = UInt32(truncatingIfNeeded: value)
        let codec = UInt8((v >> 16) & 0xFF)
        let depth = UInt8((v >> 8) & 0xFF)
        let container = UInt8(v & 0xFF)
        let codecName: String
        switch codec {
        case 0x00: codecName = "H.264"
        case 0x01: codecName = "H.265"
        case 0x02: codecName = "N-RAW"
        case 0x10: codecName = "ProRes 422 HQ"
        case 0x11: codecName = "ProRes RAW HQ"
        case 0x31: codecName = "R3D NE"
        default: codecName = String(format: "0x%02X", codec)
        }
        let containerName: String
        switch container {
        case 0: containerName = "MOV"
        case 1: containerName = "MP4"
        case 2: containerName = "NEV"
        case 3: containerName = "R3D"
        default: containerName = ""
        }
        var parts = [codecName]
        if depth > 0 && depth <= 64 { parts.append("\(depth)bit") }
        if !containerName.isEmpty { parts.append(containerName) }
        return parts.joined(separator: " ")
    }

    /// Codec byte of a MovieFileType value (0 H.264, 1 H.265, 2 N-RAW, 0x10/0x11 ProRes, 0x31 R3D).
    public static func movieCodecByte(_ value: Int64) -> UInt8 {
        UInt8((UInt32(truncatingIfNeeded: value) >> 16) & 0xFF)
    }

    public static func movieBitDepth(_ value: Int64) -> UInt8 {
        UInt8((UInt32(truncatingIfNeeded: value) >> 8) & 0xFF)
    }

    static func shutterRatio(_ value: Int64) -> String {
        if value == 0xFFFFFFFF { return "B 门" }
        if value == 0xFFFFFFFD { return "T 门" }
        if value >= 0xFFFFFFFD { return CameraReadout.unavailable }
        let numerator = UInt64(bitPattern: value) >> 16
        let denominator = UInt64(bitPattern: value) & 0xFFFF
        if numerator == 0 || denominator == 0 { return CameraReadout.unavailable }
        return numerator >= denominator
            ? format(Double(numerator) / Double(denominator)) + "″"
            : "\(numerator)/\(denominator)"
    }

    private static func choice(_ value: Int32, _ first: Int32, _ names: String...) -> String {
        let index = Int(value - first)
        return index >= 0 && index < names.count ? names[index] : CameraReadout.unavailable
    }

    private static func format(_ value: Double) -> String {
        if value == value.rounded() { return String(Int64(value)) }
        return String(format: "%.2f", value).replacingOccurrences(of: "0$", with: "", options: .regularExpression)
    }
}
