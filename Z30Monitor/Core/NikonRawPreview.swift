import Foundation

/// The byte range of one JPEG preview embedded in a TIFF-structured Nikon RAW file (NEF/NRW).
struct NikonEmbeddedPreviewRange: Equatable, Sendable {
    let offset: UInt32
    let length: UInt32
    /// EXIF orientation of the RAW (IFD0 tag 0x0112, 1...8), when recorded.
    let orientation: UInt16?
}

/// Ported from OpenCine `NikonRawPreviewLocator` (OpenCineNikon, MIT). Finds the largest JPEG
/// preview in the first bytes of a NEF/NRW without a RAW demosaicer. The camera stores an
/// old-style JPEG in `JPEGInterchangeFormat` / `...Length` (0x0201 / 0x0202), or a single-strip
/// JPEG image (Compression 6/7); sensor CFA/LinearRaw planes are skipped. Bounds-checked,
/// little- and big-endian TIFF, IFD chain plus SubIFDs, bounded directory and entry counts.
enum NikonRawPreviewLocator {
    /// First bytes of the RAW needed to find the directories/previews.
    static let defaultHeadLength: UInt32 = 1024 * 1024
    /// Upper limit for a preview worth transferring inside the preview UI.
    static let maximumPreviewLength: UInt32 = 16 * 1024 * 1024

    static func largestPreview(inHead head: [UInt8], objectSize: UInt32? = nil) -> NikonEmbeddedPreviewRange? {
        guard let reader = TIFFReader(head) else { return nil }
        let dirs = reader.directories()
        var best: NikonEmbeddedPreviewRange?
        for dir in dirs {
            guard let candidate = dir.jpegRange, isUsable(candidate, head: head, objectSize: objectSize) else { continue }
            if best.map({ candidate.length > $0.length }) ?? true { best = candidate }
        }
        guard let best else { return nil }
        let orientation = dirs.first?.orientation.flatMap { (1...8).contains($0) ? $0 : nil }
        return NikonEmbeddedPreviewRange(offset: best.offset, length: best.length,
                                          orientation: orientation.map { UInt16($0) })
    }

    private static func isUsable(_ range: NikonEmbeddedPreviewRange, head: [UInt8],
                                 objectSize: UInt32?) -> Bool {
        guard range.offset > 0, range.length >= 4, range.length <= maximumPreviewLength else { return false }
        if let objectSize {
            guard UInt64(range.offset) + UInt64(range.length) <= UInt64(objectSize) else { return false }
        }
        let start = Int(range.offset)
        if start + 1 < head.count, head[start] != 0xFF || head[start + 1] != 0xD8 { return false }
        return true
    }
}

struct TIFFDirectory {
    var jpegOffset: UInt32?
    var jpegLength: UInt32?
    var compression: UInt32?
    var photometric: UInt32?
    var bitsPerSample: UInt32?
    var stripOffset: UInt32?
    var stripLength: UInt32?
    var orientation: UInt32?

    /// CFA (32803) and LinearRaw (34892) hold sensor data, not viewable pictures.
    private static let sensorPhotometrics: Set<UInt32> = [32803, 34892]

    var jpegRange: NikonEmbeddedPreviewRange? {
        if let jpegOffset, let jpegLength {
            return NikonEmbeddedPreviewRange(offset: jpegOffset, length: jpegLength, orientation: nil)
        }
        guard let compression, compression == 6 || compression == 7,
              let stripOffset, let stripLength, !Self.sensorPhotometrics.contains(photometric ?? 0),
              (bitsPerSample ?? 8) <= 8 else { return nil }
        return NikonEmbeddedPreviewRange(offset: stripOffset, length: stripLength, orientation: nil)
    }
}

/// A bounds-checked TIFF reader over a byte prefix. Follows IFD0's next chain and SubIFDs, with
/// fixed caps so damaged input cannot loop or allocate unbounded memory.
struct TIFFReader {
    private let bytes: [UInt8]
    private let littleEndian: Bool
    private let firstDirectory: UInt32

    init?(_ bytes: [UInt8]) {
        guard bytes.count >= 8 else { return nil }
        switch (bytes[0], bytes[1]) {
        case (0x49, 0x49): littleEndian = true
        case (0x4D, 0x4D): littleEndian = false
        default: return nil
        }
        self.bytes = bytes
        // Validate the TIFF magic and first IFD offset directly from `bytes`; instance methods
        // cannot be used until every stored property (including firstDirectory) is initialized.
        let magic: UInt16 = littleEndian
            ? UInt16(bytes[2]) | UInt16(bytes[3]) << 8
            : UInt16(bytes[2]) << 8 | UInt16(bytes[3])
        guard magic == 42 else { return nil }
        let fourth = bytes[4..<8].map(UInt32.init)
        let first: UInt32 = littleEndian
            ? fourth[0] | fourth[1] << 8 | fourth[2] << 16 | fourth[3] << 24
            : fourth[0] << 24 | fourth[1] << 16 | fourth[2] << 8 | fourth[3]
        firstDirectory = first
    }

    func directories() -> [TIFFDirectory] {
        var pending: [UInt32] = [firstDirectory]
        var visited = Set<UInt32>()
        var result: [TIFFDirectory] = []
        while !pending.isEmpty, visited.count < 32 {
            let offset = pending.removeFirst()
            guard offset >= 8, visited.insert(offset).inserted,
                  let parsed = directory(at: Int(offset)) else { continue }
            result.append(parsed.directory)
            pending.append(contentsOf: parsed.children.prefix(8))
        }
        return result
    }

    private func directory(at offset: Int) -> (directory: TIFFDirectory, children: [UInt32])? {
        guard let count = uint16(at: offset), count > 0, Int(count) <= 1024,
              offset + 2 + Int(count) * 12 <= bytes.count else { return nil }
        var d = TIFFDirectory()
        var children: [UInt32] = []
        for index in 0..<Int(count) {
            let entry = offset + 2 + index * 12
            guard let tag = uint16(at: entry), let type = uint16(at: entry + 2),
                  let valueCount = uint32(at: entry + 4) else { continue }
            let field = entry + 8
            switch tag {
            case 0x0102: d.bitsPerSample = firstValue(type, valueCount, field)
            case 0x0103: d.compression = scalar(type, valueCount, field)
            case 0x0106: d.photometric = scalar(type, valueCount, field)
            case 0x0111: d.stripOffset = scalar(type, valueCount, field)
            case 0x0112: d.orientation = scalar(type, valueCount, field)
            case 0x0117: d.stripLength = scalar(type, valueCount, field)
            case 0x0201: d.jpegOffset = scalar(type, valueCount, field)
            case 0x0202: d.jpegLength = scalar(type, valueCount, field)
            case 0x014A: children += offsets(type, valueCount, field)
            default: break
            }
        }
        if let next = uint32(at: offset + 2 + Int(count) * 12), next != 0 { children.append(next) }
        return (d, children)
    }

    private func scalar(_ type: UInt16, _ count: UInt32, _ field: Int) -> UInt32? {
        guard count == 1 else { return nil }
        return firstValue(type, count, field)
    }

    private func firstValue(_ type: UInt16, _ count: UInt32, _ field: Int) -> UInt32? {
        guard count >= 1 else { return nil }
        switch type {
        case 3:
            if count <= 2 { return uint16(at: field).map(UInt32.init) }
            return uint32(at: field).flatMap { uint16(at: Int($0)) }.map(UInt32.init)
        case 4, 13:
            if count == 1 { return uint32(at: field) }
            return uint32(at: field).flatMap { uint32(at: Int($0)) }
        default: return nil
        }
    }

    private func offsets(_ type: UInt16, _ count: UInt32, _ field: Int) -> [UInt32] {
        guard type == 4 || type == 13, count >= 1 else { return [] }
        let limited = min(Int(count), 8)
        if count == 1 { return uint32(at: field).map { [$0] } ?? [] }
        guard let base = uint32(at: field) else { return [] }
        return (0..<limited).compactMap { uint32(at: Int(base) + $0 * 4) }
    }

    private func uint16(at offset: Int) -> UInt16? {
        guard offset >= 0, offset + 2 <= bytes.count else { return nil }
        return littleEndian
            ? UInt16(bytes[offset]) | UInt16(bytes[offset + 1]) << 8
            : UInt16(bytes[offset]) << 8 | UInt16(bytes[offset + 1])
    }

    private func uint32(at offset: Int) -> UInt32? {
        guard offset >= 0, offset + 4 <= bytes.count else { return nil }
        let slice = bytes[offset..<(offset + 4)]
        return littleEndian
            ? UInt32(slice[slice.startIndex]) | UInt32(slice[slice.startIndex + 1]) << 8
                | UInt32(slice[slice.startIndex + 2]) << 16 | UInt32(slice[slice.startIndex + 3]) << 24
            : UInt32(slice[slice.startIndex]) << 24 | UInt32(slice[slice.startIndex + 1]) << 16
                | UInt32(slice[slice.startIndex + 2]) << 8 | UInt32(slice[slice.startIndex + 3])
    }
}

/// Reads only the needed byte ranges of a camera media item through the existing chunked
/// `NikonCamera.copyMedia` transfer. No whole-RAW download is needed to find the preview.
enum NikonRawPreviewReader {
    enum Failure: Error { case tooShort, missingPreview }

    /// Reads the head, locates the largest embedded JPEG, then transfers just that range.
    /// `range` mirrors `copyMedia`'s output closure: it appends bytes from the offset.
    static func fetchPreview(head: [UInt8], fileSize: UInt32,
                             readRange: (UInt32, UInt32, @escaping ([UInt8]) -> Void) throws -> Void)
        -> ([UInt8], UInt16?)? {
        guard let r = NikonRawPreviewLocator.largestPreview(inHead: head, objectSize: fileSize) else { return nil }
        var jpeg = [UInt8]()
        jpeg.reserveCapacity(Int(r.length))
        do {
            try readRange(r.offset, r.length) { jpeg.append(contentsOf: $0) }
        } catch { return nil }
        guard jpeg.count >= 4, jpeg[0] == 0xFF, jpeg[1] == 0xD8 else { return nil }
        return (jpeg, r.orientation)
    }
}
