import Foundation

/// The stored names of a body's custom (and, on Zf and Z5IIC, Imaging Cloud) Picture Control
/// slots, so the picker reads "MY LOOK" instead of "C3".
///
/// Reused from OpenCineNikon `NikonPictureControlNames` (erik-sutton95/OpenCine, the Nikon SDK
/// behind OpenZCine). The core keeps its numbered labels ("C3", "云2") as the identity a write
/// encodes; this value turns them into the names a person recognises for display.
///
/// The names come from `GetPicCtrlDataList` (0x9443, every item in one call) or, on bodies
/// without it, `GetPicCtrlData` (0x90CC, one slot at a time). Each PictureControl DataSet
/// starts with BasePictureControl (2 bytes; 0 for an unused custom slot) and RegistrationName
/// (20 bytes, ASCII, NUL-terminated) (Nikon MTP spec, ZR).
public struct NikonPictureControlNames: Equatable, Sendable {
    /// Stored name by `PicCtrlItem`, custom (201 to 209) and cloud (301 to 309) items only.
    public let names: [UInt16: String]

    public init(names: [UInt16: String] = [:]) {
        self.names = names.filter { Self.isNamedSlot($0.key) && !$0.value.isEmpty }
    }

    /// Items whose stored name replaces the numbered label: the custom and cloud bands.
    public static func isNamedSlot(_ item: UInt16) -> Bool {
        (201...209).contains(item) || (301...309).contains(item)
    }

    /// The custom slots a per-item `GetPicCtrlData` fallback reads.
    public static let customItems: [UInt16] = Array(201...209)

    // MARK: - Parsing

    /// Parses a `GetPicCtrlDataList` (0x9443) reply: a UINT32 element count, then per element
    /// a UINT16 size, the UINT16 `PicCtrlItem`, and the default and current DataSets (36 bytes
    /// each, 614 with a custom curve). The current DataSet's name wins. Nil when the reply is
    /// cut short or an element's size fits neither DataSet length.
    public static func parseList(_ data: Data) -> NikonPictureControlNames? {
        let bytes = [UInt8](data)
        guard bytes.count >= 4 else { return nil }
        let count = Int(readUInt32(bytes, 0))
        var offset = 4
        var names: [UInt16: String] = [:]
        for _ in 0..<count {
            guard offset + 4 <= bytes.count else { return nil }
            let size = Int(readUInt16(bytes, offset))
            // The spec does not say whether Element Size counts its own two bytes; accept both.
            let dataSetBytes: Int
            let elementLength: Int
            if let length = dataSetLength(pairBytes: size - 4) {
                (dataSetBytes, elementLength) = (length, size)
            } else if let length = dataSetLength(pairBytes: size - 2) {
                (dataSetBytes, elementLength) = (length, size + 2)
            } else {
                return nil
            }
            guard offset + elementLength <= bytes.count else { return nil }
            let item = readUInt16(bytes, offset + 2)
            let current = offset + 4 + dataSetBytes
            if isNamedSlot(item), current + dataSetBytes <= bytes.count,
               let name = registrationName(Array(bytes[current..<(current + dataSetBytes)])) {
                names[item] = name
            }
            offset += elementLength
        }
        return NikonPictureControlNames(names: names)
    }

    /// The RegistrationName of one PictureControl DataSet (`GetPicCtrlData` 0x90CC data), or nil
    /// for an unused slot (BasePictureControl 0), a short DataSet or an empty name.
    public static func registrationName(inDataSet data: Data) -> String? {
        registrationName([UInt8](data))
    }

    private static func registrationName(_ dataSet: [UInt8]) -> String? {
        guard dataSet.count >= 22, readUInt16(dataSet, 0) != 0 else { return nil }
        let field = dataSet[2..<22].prefix { $0 != 0 }
        let printable = field.map { (0x20...0x7E).contains($0) ? Character(Unicode.Scalar($0)) : "?" }
        let name = String(printable).trimmingCharacters(in: .whitespaces)
        return name.isEmpty ? nil : name
    }

    private static func dataSetLength(pairBytes: Int) -> Int? {
        switch pairBytes {
        case 72: 36
        case 1228: 614
        default: nil
        }
    }

    private static func readUInt16(_ bytes: [UInt8], _ at: Int) -> UInt16 {
        UInt16(bytes[at]) | UInt16(bytes[at + 1]) << 8
    }

    private static func readUInt32(_ bytes: [UInt8], _ at: Int) -> UInt32 {
        (0..<4).reduce(UInt32(0)) { $0 | UInt32(bytes[at + $1]) << ($1 * 8) }
    }

    // MARK: - Labels

    /// The numbered label our `CameraReadout` uses for a slot item.
    public static func slotLabel(for item: UInt16) -> String {
        if (201...209).contains(item) { return "C\(item - 200)" }
        if (301...309).contains(item) { return "云\(item - 300)" }
        if item == 100 { return "同拍照" }
        return CameraReadout.picture.display(Int64(item), movie: false)
    }

    /// The label a person sees for a core label: a named slot's stored name, else `label`
    /// unchanged. Nil stays nil.
    public func display(_ label: String?) -> String? {
        guard let label else { return nil }
        guard let item = Self.item(forLabel: label), let shown = displayLabels[item] else {
            return label
        }
        return shown
    }

    /// `display` for every entry of an option list, in order.
    public func display(_ labels: [String]) -> [String] {
        labels.map { display($0) ?? $0 }
    }

    /// The core label a write encodes for a label `display` produced. Labels that name no slot
    /// come back unchanged, so numbered and built-in labels still write.
    public func numbered(_ label: String) -> String {
        guard let item = displayLabels.first(where: { $0.value == label })?.key else { return label }
        return Self.slotLabel(for: item)
    }

    /// Display label per named item. A name that matches another entry case-insensitively, or
    /// another slot's name, keeps its numbered label beside it: "MY LOOK (C3)".
    private var displayLabels: [UInt16: String] {
        let taken = Set(Self.reservedLabels)
        var counts: [String: Int] = [:]
        for name in names.values { counts[name.lowercased(), default: 0] += 1 }
        var shown: [UInt16: String] = [:]
        for (item, name) in names {
            let key = name.lowercased()
            let numbered = Self.slotLabel(for: item)
            shown[item] = taken.contains(key) || counts[key, default: 0] > 1
                ? "\(name) (\(numbered))" : name
        }
        return shown
    }

    /// Every built-in, creative and numbered label, lowercased.
    private static let reservedLabels: [String] = {
        let items: [UInt16] = Array(1...8) + Array(101...120) + Array(201...209) + Array(301...309)
        return items.map { slotLabel(for: $0).lowercased() } + ["同拍照"]
    }()

    /// Maps one of our `CameraReadout.picture` labels back to its item code.
    static func item(forLabel label: String) -> UInt16? {
        if label.hasPrefix("C"), let n = UInt16(label.dropFirst()), (1...9).contains(n) {
            return 200 + n
        }
        if label.hasPrefix("云"), let n = UInt16(label.dropFirst()), (1...9).contains(n) {
            return 300 + n
        }
        if label == "同拍照" { return 100 }
        // Built-in and creative Picture Controls.
        let standard: [String: UInt16] = [
            "标准": 1, "自然": 2, "鲜艳": 3, "单色": 4, "人像": 5, "风景": 6, "平面": 7, "自动": 8,
        ]
        if let item = standard[label] { return item }
        let creative: [String] = [
            "梦幻", "清晨", "流行", "星期日", "低沉", "戏剧", "静寂", "漂白",
            "忧郁", "纯净", "牛仔布", "玩具", "棕褐", "蓝色", "红色", "粉色", "木炭", "石墨", "双色", "碳素",
        ]
        if let index = creative.firstIndex(of: label) { return UInt16(101 + index) }
        return nil
    }
}
