import Foundation
import SwiftUI
import Combine
import ImageCaptureCore

/// LUT catalogue: the 43 built-in presets (ported from MainActivity.Preset) plus the user's
/// imported `.cube` library under Application Support/monitor-luts.
enum LutCategory: String, CaseIterable, Identifiable {
    case all, portrait, film, landscape, cinema, mono
    var id: String { rawValue }
    var label: String {
        switch self {
        case .all: return "全部"; case .portrait: return "人像"; case .film: return "胶片"
        case .landscape: return "风景"; case .cinema: return "电影"; case .mono: return "黑白"
        }
    }
    /// Number of built-in presets in this category (`.all` counts everything).
    var presetCount: Int { LutPreset.all.filter { self == .all || $0.category == self }.count }
}

struct LutPreset: Identifiable, Hashable {
    let category: LutCategory
    let shortName: String
    let subtitle: String
    let swatch: Color
    let label: String
    let asset: String   // file name inside Resources/LUTs
    let id: String

    static let fujiPrefix = "builtin-fuji:"
    static let identityID = "builtin:identity"
    static let identityName = "无"

    init(_ category: LutCategory, _ shortName: String, _ subtitle: String, _ swatch: UInt32,
         _ label: String, _ name: String) {
        // The three FujifilmCameraProfiles LUTs live at the bundle root under their display names.
        self.init(category, shortName, subtitle, swatch, label, name + ".cube", LutPreset.fujiPrefix + name)
    }

    init(_ category: LutCategory, _ shortName: String, _ subtitle: String, _ swatch: UInt32,
         _ label: String, _ asset: String, _ id: String) {
        self.category = category
        self.shortName = shortName
        self.subtitle = subtitle
        self.swatch = Color(red: Double((swatch >> 16) & 0xFF) / 255, green: Double((swatch >> 8) & 0xFF) / 255,
                            blue: Double(swatch & 0xFF) / 255)
        self.label = label
        self.asset = asset
        self.id = id
    }

    static let all: [LutPreset] = [
        // Log → Rec.709 technical conversion looks for matching camera tone (3)
        .init(.cinema, "N-Log", "Nikon Log 还原", 0x55C8BA, "N-Log · Log 还原", "nlog-to-rec709.cube", "builtin:nlog-rec709"),
        .init(.cinema, "Log3G10", "RWG Log 还原", 0x59B7E8, "Log3G10 · Log 还原", "log3g10-to-rec709.cube", "builtin:log3g10-rec709"),
        .init(.cinema, "S-Log3", "Sony Log 还原", 0xE7A45A, "S-Log3 · Log 还原", "slog3-to-rec709.cube", "builtin:slog3-rec709"),
        // 人像 (12)
        .init(.portrait, "柔白人像", "富士风格", 0xF5DFC9, "柔白人像 · 富士风格", "looks/soft-skin.cube", "builtin:soft-skin"),
        .init(.portrait, "清冷透白", "富士风格", 0xC8DCF4, "清冷透白 · 富士风格", "looks/cool-skin.cube", "builtin:cool-skin"),
        .init(.portrait, "蜜桃粉白", "人像显白", 0xF3B8AC, "蜜桃粉白 · 人像显白", "looks/peach-skin.cube", "builtin:peach-skin"),
        .init(.portrait, "柔暖人像", "佳能风格", 0xEEC59B, "柔暖人像 · 佳能风格", "looks/warm-portrait.cube", "builtin:warm-portrait"),
        .init(.portrait, "Portra 400", "柯达胶片", 0xE8BC89, "柯达 Portra 400 · 胶片", "film-luts/kodak_portra_400.cube", "builtin:kodak-portra-400"),
        .init(.portrait, "Portra 160", "柯达胶片", 0xE4C59F, "柯达 Portra 160 · 胶片", "film-luts/kodak_portra_160.cube", "builtin:kodak-portra-160"),
        .init(.portrait, "Portra 800", "柯达胶片", 0xEAA96C, "柯达 Portra 800 · 胶片", "film-luts/kodak_portra_800.cube", "builtin:kodak-portra-800"),
        .init(.portrait, "PRO Neg. Hi", "富士 X-Trans", 0xDDB79C, "PRO Neg. Hi · 富士 X-Trans", "film-luts/fuji_xtrans_iii_pro_neg_hi.cube", "builtin:fuji-pro-neg-hi"),
        .init(.portrait, "PRO Neg. Std", "富士风格", 0xC9B7A7, "PRO Neg. Std · 富士风格", "looks/pro-neg-std-style.cube", "builtin:pro-neg-std-style"),
        .init(.portrait, "ASTIA 柔和", "富士风格", 0xE6C1A6, "ASTIA 柔和 · 富士风格", "looks/astia-style.cube", "builtin:astia-style"),
        .init(.portrait, "Nostalgic Neg", "富士风格", 0xD8A878, "Nostalgic Neg · 富士风格", "Nostalgic Neg"),
        .init(.portrait, "日系空气感", "清新通透", 0x9BD4EA, "日系空气感 · 清新", "looks/japanese-airy.cube", "builtin:japanese-airy"),
        // 胶片 (10)
        .init(.film, "Classic Chrome", "富士 X-Trans", 0x7FA3B0, "Classic Chrome · 富士 X-Trans", "film-luts/fuji_xtrans_iii_classic_chrome.cube", "builtin:fuji-classic-chrome"),
        .init(.film, "Classic Neg", "富士风格", 0xC47A5E, "Classic Neg · 富士风格", "Classic Neg"),
        .init(.film, "富士 Pro 400H", "富士胶片", 0x8CC4B3, "富士 Pro 400H · 胶片", "film-luts/fuji_400h.cube", "builtin:fuji-400h"),
        .init(.film, "日系 400H", "Rec.709", 0x9EC7A8, "日系 400H · Rec.709 胶片", "looks/vintage_400_film.cube", "builtin:vintage-400-film"),
        .init(.film, "Superia 400", "富士胶片", 0x72B59A, "富士 Superia 400 · 胶片", "film-luts/fuji_superia_400.cube", "builtin:fuji-superia-400"),
        .init(.film, "PROVIA 标准", "富士 X-Trans", 0x8BB7D4, "PROVIA 标准 · 富士 X-Trans", "film-luts/fuji_xtrans_iii_provia.cube", "builtin:fuji-provia"),
        .init(.film, "Vista 200", "爱克发胶片", 0xE07D78, "爱克发 Vista 200 · 胶片", "film-luts/agfa_vista_200.cube", "builtin:agfa-vista-200"),
        .init(.film, "Kodachrome 64", "柯达反转片", 0xD4925A, "柯达 Kodachrome 64 · 反转片", "film-luts/kodak_kodachrome_64.cube", "builtin:kodachrome-64"),
        .init(.film, "L.ClassicNeo", "松下风格", 0xC8B090, "L.ClassicNeo · 松下风格", "looks/l-classic-neo-style.cube", "builtin:l-classic-neo-style"),
        .init(.film, "GR 负片", "理光风格", 0x9FB49D, "GR 负片 · 理光风格", "looks/gr-negative-style.cube", "builtin:gr-negative-style"),
        // 风景 (8)
        .init(.landscape, "尼康 Z 质感", "Rec.709", 0xF6C453, "尼康 Z 质感增强 · Rec.709", "looks/photo_contrast.cube", "builtin:nikon-z-contrast"),
        .init(.landscape, "清透风景", "佳能风格", 0x69BCE8, "清透风景 · 佳能风格", "looks/clear-landscape.cube", "builtin:clear-landscape"),
        .init(.landscape, "Velvia 鲜艳", "富士 X-Trans", 0x42C287, "Velvia 鲜艳 · 富士 X-Trans", "film-luts/fuji_xtrans_iii_velvia.cube", "builtin:fuji-velvia"),
        .init(.landscape, "Ektachrome", "柯达反转片", 0x5690D8, "柯达 Ektachrome 100VS · 反转片", "film-luts/kodak_ektachrome_100_vs.cube", "builtin:ektachrome-100vs"),
        .init(.landscape, "GR 正片", "理光风格", 0xDF7E4C, "GR 正片 · 理光风格", "looks/gr-positive-style.cube", "builtin:gr-positive-style"),
        .init(.landscape, "德味浓郁", "徕卡风格", 0xB8544E, "德味浓郁 · 徕卡风格", "looks/leica-classic.cube", "builtin:leica-classic"),
        .init(.landscape, "明快鲜彩", "Rec.709", 0xF08B55, "明快鲜彩 · Color Pop", "looks/color_pop.cube", "builtin:color-pop"),
        .init(.landscape, "落日暖橙", "Rec.709", 0xEF9244, "落日暖橙 · Sunset Orange", "looks/sunset_orange.cube", "builtin:sunset-orange"),
        // 电影 (8)
        .init(.cinema, "柯达 2383", "胶片印片", 0xD99A4E, "柯达 2383 · 胶片印片", "film-luts/kodak_2383_constlmap.cube", "builtin:kodak-2383"),
        .init(.cinema, "电影绿", "Rec.709", 0x3DA673, "电影绿 · Cinematic Green", "looks/emerald_film.cube", "builtin:cinematic-green"),
        .init(.cinema, "青橙电影", "Rec.709", 0x39A7B5, "青橙电影 · Teal Look", "looks/teal_punch.cube", "builtin:teal-look"),
        .init(.cinema, "蓝调夜色", "Rec.709", 0x4E8EE0, "蓝调夜色 · Night Glow", "looks/night_glow.cube", "builtin:night-glow"),
        .init(.cinema, "冷调院线", "Rec.709", 0x4F8E9B, "冷调院线 · Cool Cinema", "looks/cool_cinema.cube", "builtin:cool-cinema"),
        .init(.cinema, "复古鎏金", "Rec.709", 0xE0A948, "复古鎏金 · Golden Years", "looks/golden_years_film.cube", "builtin:golden-years"),
        .init(.cinema, "ETERNA 电影", "富士风格", 0x6E8E89, "ETERNA 电影 · 富士风格", "looks/eterna-style.cube", "builtin:eterna-style"),
        .init(.cinema, "Bleach Bypass", "富士风格", 0x9EA6AE, "Bleach Bypass · 富士风格", "Bleach Bypass"),
        // 黑白 (5)
        .init(.mono, "ACROS 黑白", "富士 X-Trans", 0xB8BEC8, "ACROS 黑白 · 富士 X-Trans", "film-luts/fuji_xtrans_iii_acros.cube", "builtin:fuji-acros"),
        .init(.mono, "ACROS + 红滤", "富士 X-Trans", 0xD4D8E0, "ACROS + 红滤镜 · 富士 X-Trans", "film-luts/fuji_xtrans_iii_acros+r.cube", "builtin:fuji-acros-r"),
        .init(.mono, "GR 高反差黑白", "理光风格", 0x8C929E, "理光高反差黑白 · GR 风格", "looks/gr-hi-contrast-bw.cube", "builtin:gr-hi-contrast-bw"),
        .init(.mono, "松下 L.Mono D", "松下风格", 0xA4ABB6, "松下 L.Mono D · 风格", "looks/l-mono-d.cube", "builtin:l-mono-d"),
        .init(.mono, "伊尔福 HP5", "经典黑白", 0xC4C9D2, "伊尔福 HP5 Plus 400 · 黑白", "film-luts/ilford_hp_5_plus_400.cube", "builtin:ilford-hp5"),
    ]

}

/// Unified "Obsidian Glass & Nikon Amber Gold" design tokens (ported from MonitorUi.java).
enum MonitorUI {
    static let voidBlack = Color(hex: 0x07080A)
    static let bg = Color(hex: 0x0E1014)
    static let surface = Color(hex: 0x171A21)
    static let surfaceElevated = Color(hex: 0x1E222B)
    static let glass = Color(hex: 0x101218).opacity(0.75)
    static let glassStrong = Color(hex: 0x12151C).opacity(0.95)
    static let borderSubtle = Color.white.opacity(0.15)
    static let borderStrong = Color.white.opacity(0.24)
    static let divider = Color.white.opacity(0.12)
    static let text = Color(hex: 0xF5F6F8)
    static let secondaryText = Color(hex: 0x9BA1AE)
    static let mutedText = Color(hex: 0x6E7482)
    static let gold = Color(hex: 0xF6D273)
    static let goldTint = Color(hex: 0xF6D273).opacity(0.16)
    static let goldBorder = Color(hex: 0xF6D273).opacity(0.8)
    static let goldInk = Color(hex: 0x121418)
    static let cyan = Color(hex: 0x7CE2F7)
    static let cyanTint = Color(hex: 0x7CE2F7).opacity(0.16)
    static let cyanBorder = Color(hex: 0x7CE2F7).opacity(0.6)
    static let live = Color(hex: 0x5CE19A)
    static let warning = Color(hex: 0xFFB84D)
    static let red = Color(hex: 0xFF5252)
    static let redTint = Color(hex: 0x3B1116).opacity(0.8)
}

extension Color {
    init(hex: UInt32) {
        self.init(red: Double((hex >> 16) & 0xFF) / 255, green: Double((hex >> 8) & 0xFF) / 255, blue: Double(hex & 0xFF) / 255)
    }
}

/// Ring-buffer diagnostic log: capped in memory, timestamped, no images.
///
/// Every line is also appended to `fileURL` inside the app's Documents directory. Combined with
/// `UIFileSharingEnabled` + `LSSupportsOpeningDocumentsInPlace` in Info.plist, the files are
/// visible in the Files app under: 我的 iPhone → Nikon Monitor → Nikon Monitor 日志.log
///
/// The files on disk are bounded in TOTAL, not only per file: `fileURL` plus up to
/// `maxArchives` rotated files (`Nikon Monitor 日志.1.log` … `.N.log`) never exceed
/// `totalBytesLimit` (2 MB). When the current file reaches its share (`fileSizeLimit`), the
/// oldest archive is deleted, the rest shift up by one, the current file becomes `.1.log`,
/// and a fresh current file starts. So the log can never occupy more than ~2 MB on the phone.
final class DiagnosticLog {
    private var lines = [String]()
    private let cap = 400
    private let lock = NSLock()
    private let formatter: DateFormatter = {
        let f = DateFormatter(); f.dateFormat = "MM-dd HH:mm:ss.SSS"; f.locale = Locale(identifier: "en_US_POSIX"); return f
    }()

    /// Persisted log file (Documents directory).
    let fileURL: URL
    /// Hard ceiling for the current file and for all archives together.
    static let totalBytesLimit = 2 * 1024 * 1024
    static let archiveCount = 4
    private var maxFileBytes: Int { DiagnosticLog.totalBytesLimit / (DiagnosticLog.archiveCount + 1) }
    private var handle: FileHandle?
    private var fileBytes = 0

    init(directory: URL? = nil) {
        let docs = directory ?? FileManager.default.urls(for: .documentDirectory, in: .userDomainMask)[0]
        fileURL = docs.appendingPathComponent("Nikon Monitor 日志.log")
        openFile()
    }

    private func archiveURL(_ index: Int) -> URL {
        let dir = fileURL.deletingLastPathComponent()
        return dir.appendingPathComponent("Nikon Monitor 日志.\(index).log")
    }

    private func openFile() {
        let fm = FileManager.default
        if !fm.fileExists(atPath: fileURL.path) {
            fm.createFile(atPath: fileURL.path, contents: Data(), attributes: nil)
        }
        let attrs = try? fm.attributesOfItem(atPath: fileURL.path)
        fileBytes = (attrs?[.size] as? NSNumber)?.intValue ?? 0
        handle = try? FileHandle(forWritingTo: fileURL)
        _ = try? handle?.seekToEnd()
    }

    /// Rotates: drop the oldest archive, shift the others (.N-1 → .N), current → .1, new current.
    /// Keeps the total bounded (archiveCount archives of <= fileSizeLimit plus the current file).
    private func rollover() {
        try? handle?.close()
        handle = nil
        let fm = FileManager.default
        try? fm.removeItem(at: archiveURL(DiagnosticLog.archiveCount))
        if DiagnosticLog.archiveCount > 1 {
            for i in stride(from: DiagnosticLog.archiveCount - 1, through: 1, by: -1) {
                let from = archiveURL(i), to = archiveURL(i + 1)
                if fm.fileExists(atPath: from.path) {
                    try? fm.removeItem(at: to)
                    try? fm.moveItem(at: from, to: to)
                }
            }
        }
        try? fm.removeItem(at: archiveURL(1))
        try? fm.moveItem(at: fileURL, to: archiveURL(1))
        fm.createFile(atPath: fileURL.path, contents: Data(), attributes: nil)
        fileBytes = 0
        openFile()
        // Also enforce the hard total ceiling in case files from older builds were larger.
        trimArchivesIfNeeded()
    }

    /// Sums all log files (current + archives) and deletes the oldest archives until the total
    /// fits under `totalBytesLimit`.
    private func trimArchivesIfNeeded() {
        let fm = FileManager.default
        func size(_ u: URL) -> Int {
            ((try? fm.attributesOfItem(atPath: u.path))?[.size] as? NSNumber)?.intValue ?? 0
        }
        var total = size(fileURL)
        var sizes = [Int](repeating: 0, count: DiagnosticLog.archiveCount + 1)
        for i in 1...DiagnosticLog.archiveCount { sizes[i] = size(archiveURL(i)); total += sizes[i] }
        if total <= DiagnosticLog.totalBytesLimit { return }
        // Delete from the oldest archive upwards until under the ceiling.
        for i in stride(from: DiagnosticLog.archiveCount, through: 1, by: -1) where total > DiagnosticLog.totalBytesLimit {
            if sizes[i] > 0 {
                try? fm.removeItem(at: archiveURL(i))
                total -= sizes[i]
                sizes[i] = 0
            }
        }
    }

    private func appendToFile(_ text: String) {
        guard let data = text.data(using: .utf8) else { return }
        if fileBytes > 0, fileBytes + data.count > maxFileBytes { rollover() }
        if handle == nil { openFile() }
        guard let current = handle else { return }
        do {
            try current.write(contentsOf: data)
            fileBytes += data.count
        } catch {
            // The file may have been moved/renamed from the Files app; reopen once.
            try? current.close()
            handle = nil
            openFile()
            if let reopened = handle, (try? reopened.write(contentsOf: data)) != nil { fileBytes += data.count }
        }
    }

    func add(_ text: String) {
        lock.lock(); defer { lock.unlock() }
        let line = "\(formatter.string(from: Date())) \(text)"
        lines.append(line)
        if lines.count > cap { lines.removeFirst(lines.count - cap) }
        appendToFile(line + "\n")
    }

    var text: String {
        lock.lock(); defer { lock.unlock() }
        return lines.joined(separator: "\n")
    }
}

/// Validated, private copies of imported LUTs. Source documents stay untouched (ported from LutLibrary).
final class LutLibrary {
    static let maxBytes = 16 * 1024 * 1024
    let directory: URL

    init() {
        let support = FileManager.default.urls(for: .applicationSupportDirectory, in: .userDomainMask)[0]
        directory = support.appendingPathComponent("monitor-luts", isDirectory: true)
        try? FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
    }

    struct Entry: Identifiable, Hashable {
        let file: URL?
        let name: String
        let id: String
        let lut: CubeLut
        static func == (a: Entry, b: Entry) -> Bool { a.id == b.id && a.name == b.name && a.lut.pixels == b.lut.pixels }
        func hash(into hasher: inout Hasher) { hasher.combine(id) }
    }

    func entries() -> [Entry] {
        let files = (try? FileManager.default.contentsOfDirectory(at: directory, includingPropertiesForKeys: nil)) ?? []
        return files.filter { $0.pathExtension == "cube" }
            .sorted { $0.lastPathComponent.localizedCaseInsensitiveCompare($1.lastPathComponent) == .orderedAscending }
            .compactMap { url in
                guard let text = try? String(contentsOf: url, encoding: .utf8), let lut = try? CubeLut.read(text) else { return nil }
                let name = url.deletingPathExtension().lastPathComponent.split(separator: "_", maxSplits: 1).last.map(String.init) ?? url.lastPathComponent
                return Entry(file: url, name: name, id: url.lastPathComponent, lut: lut)
            }
    }

    func read(_ entry: Entry) -> CubeLut? {
        guard let url = entry.file, let text = try? String(contentsOf: url, encoding: .utf8) else { return nil }
        return try? CubeLut.read(text)
    }

    func importFile(at url: URL) throws -> Entry {
        let accessed = url.startAccessingSecurityScopedResource()
        defer { if accessed { url.stopAccessingSecurityScopedResource() } }
        let data = try Data(contentsOf: url)
        if data.count > LutLibrary.maxBytes { throw CubeLut.LutError.tooLarge }
        guard let text = String(data: data, encoding: .utf8) else { throw CubeLut.LutError.invalidLine }
        let lut = try CubeLut.read(text)
        var name = url.deletingPathExtension().lastPathComponent
        for bad in ["/", "\\", ":"] { name = name.replacingOccurrences(of: bad, with: "_") }
        name = String(name.prefix(42))
        if name.isEmpty { name = "未命名 LUT" }
        let target = directory.appendingPathComponent("\(UUID().uuidString)_\(name).cube")
        try data.write(to: target, options: .atomic)
        return Entry(file: target, name: name, id: target.lastPathComponent, lut: lut)
    }
}
