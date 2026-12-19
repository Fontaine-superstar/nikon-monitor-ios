import Foundation

/// PTP/USB wire data. Ported verbatim from the Java `Ptp` class; implemented independently from
/// published protocol descriptions. All integers on the wire are little-endian.
public enum Ptp {
    public enum Opcodes {
        public static let ok: UInt16 = 0x2001
        public static let busy: UInt16 = 0x2019

        public static let getInfo: UInt16 = 0x1001
        public static let open: UInt16 = 0x1002
        public static let close: UInt16 = 0x1003
        public static let getStorageIds: UInt16 = 0x1004
        public static let getStorageInfo: UInt16 = 0x1005
        /// Nikon vendor `GetVendorStorageIDs`: returns the card-present StorageIDs. The standard
        /// GetStorageIDs returns placeholder IDs in application mode that GetStorageInfo rejects
        /// (0x2008 InvalidStorageID), so this is tried first (OpenCine `usableStorageIDs`).
        public static let getVendorStorageIds: UInt16 = 0x9209
        public static let getHandles: UInt16 = 0x1007
        public static let getObjectInfo: UInt16 = 0x1008
        public static let getObject: UInt16 = 0x1009
        public static let getThumb: UInt16 = 0x100A
        public static let getPartialObject: UInt16 = 0x101B
        public static let getObjectSize: UInt16 = 0x9421
        public static let getPartialObjectEx: UInt16 = 0x9431

        public static let objectAdded: UInt16 = 0x4002
        public static let objectRemoved: UInt16 = 0x4003
        public static let devicePropChanged: UInt16 = 0x4006
        public static let objectInfoChanged: UInt16 = 0x4007

        public static let getPropDesc: UInt16 = 0x1014
        public static let getProp: UInt16 = 0x1015
        public static let setProp: UInt16 = 0x1016

        public static let liveStart: UInt16 = 0x9201
        public static let liveEnd: UInt16 = 0x9202
        public static let liveImage: UInt16 = 0x9203
        public static let liveImageEx: UInt16 = 0x9428
        public static let changeAfArea: UInt16 = 0x9205
        public static let captureCard: UInt16 = 0x9207
        /// Nikon `TerminateCapture`: ends a bulb/time exposure or a running burst (frames kept).
        public static let terminateCapture: UInt16 = 0x920C
        public static let movieStart: UInt16 = 0x920A
        public static let movieEnd: UInt16 = 0x920B

        public static let ready: UInt16 = 0x90C8
        public static let vendorProps: UInt16 = 0x90CA
        /// One Picture Control's DataSet (p1 item, p2 0 current, p3 0 photo / 1 video menu).
        public static let getPicCtrlData: UInt16 = 0x90CC
        /// Every registered Picture Control at once (p1 0xFFFFFFFF, p2 0 photo / 1 video menu).
        public static let getPicCtrlDataList: UInt16 = 0x9443
        public static let events: UInt16 = 0x90C7
        public static let applicationMode: UInt16 = 0x9435
        public static let cameraMode: UInt16 = 0x90C2
        public static let af: UInt16 = 0x90C1
        /// 4-byte extended property operations (`0x0001_Dxxx` codes).
        public static let getPropDescEx: UInt16 = 0x943A
        public static let getPropValueEx: UInt16 = 0x943B
        public static let setPropValueEx: UInt16 = 0x943C
    }

    public enum Props {
        public static let liveStatus: UInt16 = 0xD1A2
        public static let liveProhibit: UInt16 = 0xD1A4
        public static let movieProhibit: UInt16 = 0xD0A4
        public static let appMode: UInt16 = 0xD1F0
        /// Standard PTP FocalLength (mm).
        public static let focalLength: UInt16 = 0x5008
        /// FlashMode (Nikon values: 0x0002 off, 0x8010 front-curtain fill, 0x0001 auto, …).
        public static let flashMode: UInt16 = 0x500C
        /// Nikon WhiteBalanceColorTemperature (photo) / MovieWbColorTemp (movie) in Kelvin.
        public static let wbColorTempPhoto: UInt16 = 0xD01E
        public static let wbColorTempMovie: UInt16 = 0xD21A
        /// LiveViewSelector: the body's photo / movie lever (0 = photo, 1 = movie).
        public static let liveViewSelector: UInt16 = 0xD1A6
        /// LiveViewImageSize (1 QVGA / 2 VGA / 3 XGA) — OpenCine LiveViewStreamPreset.
        public static let liveViewImageSize: UInt16 = 0xD1AC
        /// LiveViewImageCompression (0..5 Basic/Normal/Fine × size/quality priority).
        public static let liveViewImageCompression: UInt16 = 0xD1BC
        /// MovieRecordScreenSize (8 bytes: bits 48-63 width, 32-47 height, 16-23 frame rate).
        public static let movieRecordScreenSize: UInt16 = 0xD0A0
        /// MovieFileType (codec / bit depth / container).
        public static let movieFileType: UInt16 = 0xD0AF
        /// Photo / movie white balance mode enums (0x5005 / 0xD23A).
        /// Focus mode (stills settable 0xD061, movie 0xD1FA) and AF-area (stills 0xD05D; older
        /// bodies 0x501C; movie 0xD1F8). Codes/labels follow OpenCine PTPCameraProperties.
        public static let focusMode: UInt16 = 0xD061
        public static let movieFocusMode: UInt16 = 0xD1FA
        public static let focusArea: UInt16 = 0xD05D
        public static let focusAreaLegacy: UInt16 = 0x501C
        public static let movieFocusArea: UInt16 = 0xD1F8
        public static let whiteBalance: UInt16 = 0x5005
        public static let movieWhiteBalance: UInt16 = 0xD23A
    }

    /// 4-byte extended Nikon property codes (`0x0001_Dxxx`), reached through the Ex operations
    /// (GetDevicePropValueEx 0x943B, GetDevicePropDescEx 0x943A, SetDevicePropValueEx 0x943C)
    /// rather than the 2-byte PIMA Get/SetDevicePropValue. Per-codec movie tone modes:
    /// H.265 10-bit, ProRes 422 HQ, N-RAW 12-bit, ProRes RAW HQ; values 0 = SDR, 1 = N-Log,
    /// 2 = HLG. The stills ToneMode is 0x0001D01C.
    public enum ExtendedProps {
        public static let movieProResToneMode: UInt32 = 0x0001_D000
        public static let movieH265ToneMode: UInt32 = 0x0001_D001
        public static let toneMode: UInt32 = 0x0001_D01C
        public static let movieNRawToneMode: UInt32 = 0x0001_D028
        public static let movieProResRawToneMode: UInt32 = 0x0001_D029
    }

    // Shorthands used pervasively across the port.
    public static let OK = Opcodes.ok
    public static let BUSY = Opcodes.busy
    public static let GET_INFO = Opcodes.getInfo
    public static let OPEN = Opcodes.open
    public static let CLOSE = Opcodes.close
    public static let GET_STORAGE_IDS = Opcodes.getStorageIds
    public static let GET_STORAGE_INFO = Opcodes.getStorageInfo
    public static let GET_VENDOR_STORAGE_IDS = Opcodes.getVendorStorageIds
    public static let GET_HANDLES = Opcodes.getHandles
    public static let GET_OBJECT_INFO = Opcodes.getObjectInfo
    public static let GET_OBJECT = Opcodes.getObject
    public static let GET_PARTIAL_OBJECT = Opcodes.getPartialObject
    public static let GET_OBJECT_SIZE = Opcodes.getObjectSize
    public static let GET_PARTIAL_OBJECT_EX = Opcodes.getPartialObjectEx
    public static let OBJECT_ADDED = Opcodes.objectAdded
    public static let OBJECT_REMOVED = Opcodes.objectRemoved
    public static let DEVICE_PROP_CHANGED = Opcodes.devicePropChanged
    public static let OBJECT_INFO_CHANGED = Opcodes.objectInfoChanged
    public static let GET_PROP_DESC = Opcodes.getPropDesc
    public static let GET_PROP = Opcodes.getProp
    public static let SET_PROP = Opcodes.setProp
    public static let LIVE_START = Opcodes.liveStart
    public static let LIVE_END = Opcodes.liveEnd
    public static let LIVE_IMAGE = Opcodes.liveImage
    public static let LIVE_IMAGE_EX = Opcodes.liveImageEx
    public static let CHANGE_AF_AREA = Opcodes.changeAfArea
    public static let CAPTURE_CARD = Opcodes.captureCard
    public static let TERMINATE_CAPTURE = Opcodes.terminateCapture
    public static let MOVIE_START = Opcodes.movieStart
    public static let MOVIE_END = Opcodes.movieEnd
    public static let READY = Opcodes.ready
    public static let VENDOR_PROPS = Opcodes.vendorProps
    public static let EVENTS = Opcodes.events
    public static let APPLICATION_MODE = Opcodes.applicationMode
    public static let CAMERA_MODE = Opcodes.cameraMode
    public static let AF = Opcodes.af
    public static let LIVE_STATUS = Props.liveStatus
    public static let LIVE_PROHIBIT = Props.liveProhibit
    public static let MOVIE_PROHIBIT = Props.movieProhibit
    public static let APP_MODE_PROP = Props.appMode
    public static let PROP_FOCAL_LENGTH = Props.focalLength
    public static let PROP_FLASH_MODE = Props.flashMode
    public static let PROP_WB_TEMP_PHOTO = Props.wbColorTempPhoto
    public static let PROP_WB_TEMP_MOVIE = Props.wbColorTempMovie

    public static let maxContainer = 16 * 1024 * 1024

    // MARK: - Byte helpers

    /// Wraps raw bytes in a little-endian cursor. The Java version returns a ByteBuffer; here the
    /// `Cursor` struct owns the byte array so no shared mutable position state can leak.
    public static func le(_ data: [UInt8]) -> Cursor { Cursor(data) }

    public static func hex(_ v: UInt16) -> String { String(format: "0x%04X", v) }
    public static func hex(_ v: UInt32) -> String { String(format: "0x%04X", v) }

    public static func container(type: UInt16, code: UInt16, transaction: UInt32, payload: [UInt8]) -> [UInt8] {
        var out = [UInt8]()
        out.reserveCapacity(12 + payload.count)
        appendUInt32(&out, UInt32(12 + payload.count))
        appendUInt16(&out, type)
        appendUInt16(&out, code)
        appendUInt32(&out, transaction)
        out.append(contentsOf: payload)
        return out
    }

    public static func ints(_ values: [UInt32]) -> [UInt8] {
        var out = [UInt8]()
        out.reserveCapacity(values.count * 4)
        for v in values { appendUInt32(&out, v) }
        return out
    }

    public static func ints(_ values: Int...) -> [UInt8] {
        ints(values.map { UInt32(truncatingIfNeeded: $0) })
    }

    public static func shorts(_ values: [UInt16]) -> [UInt8] {
        var out = [UInt8]()
        out.reserveCapacity(values.count * 2)
        for v in values { appendUInt16(&out, v) }
        return out
    }

    public static func appendUInt16(_ out: inout [UInt8], _ v: UInt16) {
        out.append(UInt8(truncatingIfNeeded: v))
        out.append(UInt8(truncatingIfNeeded: v >> 8))
    }

    public static func appendUInt32(_ out: inout [UInt8], _ v: UInt32) {
        out.append(UInt8(truncatingIfNeeded: v))
        out.append(UInt8(truncatingIfNeeded: v >> 8))
        out.append(UInt8(truncatingIfNeeded: v >> 16))
        out.append(UInt8(truncatingIfNeeded: v >> 24))
    }

    /// Reads a little-endian UInt16 at `offset` without bounds traps.
    public static func u16(_ data: [UInt8], _ offset: Int) -> UInt16 {
        guard offset >= 0, offset + 1 < data.count else { return 0 }
        return UInt16(data[offset]) | (UInt16(data[offset + 1]) << 8)
    }

    /// Reads a little-endian UInt32 at `offset` without bounds traps.
    public static func u32(_ data: [UInt8], _ offset: Int) -> UInt32 {
        guard offset >= 0, offset + 3 < data.count else { return 0 }
        return UInt32(data[offset]) | (UInt32(data[offset + 1]) << 8)
            | (UInt32(data[offset + 2]) << 16) | (UInt32(data[offset + 3]) << 24)
    }

    public static func i32(_ data: [UInt8], _ offset: Int) -> Int32 { Int32(bitPattern: u32(data, offset)) }

    // MARK: - Scalar property values

    public static func scalarWidth(_ type: UInt16) throws -> Int {
        switch type {
        case 1, 2: return 1
        case 3, 4: return 2
        case 5, 6: return 4
        case 7, 8: return 8
        default: throw PtpError.unsupportedPropertyType(type)
        }
    }

    public static func scalar(_ c: inout Cursor, _ type: UInt16) throws -> Int64 {
        let n = try scalarWidth(type)
        try c.need(n)
        if n == 1 { return type == 1 ? Int64(Int8(bitPattern: c.u8raw())) : Int64(c.u8raw()) }
        if n == 2 { return type == 3 ? Int64(Int16(bitPattern: c.u16raw())) : Int64(c.u16raw()) }
        if n == 4 { return type == 5 ? Int64(c.i32raw()) : Int64(c.u32raw()) }
        return c.i64raw()
    }

    public static func scalarBytes(_ type: UInt16, _ value: Int64) throws -> [UInt8] {
        let width = try scalarWidth(type)
        var out = [UInt8]()
        for i in 0..<width { out.append(UInt8(truncatingIfNeeded: value >> (8 * i))) }
        return out
    }

    // MARK: - Cursor

    /// Bounds-checked little-endian reader. Mirrors the Java `Ptp.Cursor` exactly, including the
    /// strictness of every length check (these guards are what keeps a malformed camera from
    /// crashing the app or allocating unbounded memory).
    public struct Cursor {
        public let bytes: [UInt8]
        public private(set) var position: Int
        private let end: Int

        public init(_ data: [UInt8]) { self.init(data, 0, data.count) }
        public init(_ data: [UInt8], _ start: Int, _ length: Int) {
            bytes = data
            position = start
            end = min(data.count, max(start, start + length))
        }

        public var remaining: Int { end - position }
        public var hasRemaining: Bool { position < end }

        public mutating func need(_ n: Int) throws {
            if n < 0 || remaining < n { throw PtpError.incompleteData }
        }
        /// Java: `cursor.b.position(52)` — absolute seek used by ObjectInfo.
        public mutating func seek(_ absolute: Int) throws {
            guard absolute >= 0, absolute <= end else { throw PtpError.incompleteData }
            position = absolute
        }

        mutating func u8raw() -> UInt8 { defer { position += 1 }; return bytes[position] }
        mutating func u16raw() -> UInt16 {
            defer { position += 2 }
            return UInt16(bytes[position]) | (UInt16(bytes[position + 1]) << 8)
        }
        mutating func u32raw() -> UInt32 {
            defer { position += 4 }
            return UInt32(bytes[position]) | (UInt32(bytes[position + 1]) << 8)
                | (UInt32(bytes[position + 2]) << 16) | (UInt32(bytes[position + 3]) << 24)
        }
        mutating func i32raw() -> Int32 { Int32(bitPattern: u32raw()) }
        mutating func i64raw() -> Int64 {
            defer { position += 8 }
            var v: UInt64 = 0
            for i in 0..<8 { v |= UInt64(bytes[position + i]) << (8 * i) }
            return Int64(bitPattern: v)
        }

        public mutating func u8() throws -> Int {
            try need(1); return Int(u8raw())
        }
        public mutating func u16() throws -> Int {
            try need(2); return Int(u16raw())
        }
        public mutating func u32() throws -> UInt32 {
            try need(4); return u32raw()
        }
        /// Java returns `long`; keep an Int64 variant for call sites that need sign-free semantics.
        public mutating func u32l() throws -> Int64 { Int64(try u32()) }

        /// PTP Unicode (UTF-16LE, null-terminated, 1-byte char count incl. terminator).
        public mutating func string() throws -> String {
            let n = try u8()
            try need(n * 2)
            if n == 0 { return "" }
            var raw = [UInt8](repeating: 0, count: n * 2)
            for i in 0..<raw.count { raw[i] = bytes[position + i] }
            position += raw.count
            if raw[raw.count - 1] != 0 || raw[raw.count - 2] != 0 { throw PtpError.stringMissingTerminator }
            raw.removeLast(2)
            var units = [UInt16]()
            units.reserveCapacity(raw.count / 2)
            var i = 0
            while i + 1 < raw.count { units.append(UInt16(raw[i]) | (UInt16(raw[i + 1]) << 8)); i += 2 }
            return String(decoding: units, as: UTF16.self)
        }

        /// A length-prefixed array of 16-bit codes (operation/property/event/format capability lists).
        public mutating func codes() throws -> Set<UInt16> {
            let n = try u32()
            if n > 65535 { throw PtpError.capabilityListTooLong }
            try need(Int(n) * 2)
            var result = Set<UInt16>()
            result.reserveCapacity(Int(n))
            for _ in 0..<n { result.insert(UInt16(truncatingIfNeeded: try u16())) }
            return result
        }

        public mutating func handles() throws -> [UInt32] {
            let count = try u32()
            if Int(count) > remaining / 4 || Int(count) * 4 != remaining {
                throw PtpError.handleListLength
            }
            var result = [UInt32]()
            for _ in 0..<count { result.append(try u32()) }
            return result
        }
    }

    // MARK: - ObjectInfo

    public struct ObjectInfo: Equatable {
        public let handle: UInt32
        public let storageId: UInt32
        public let size: UInt32
        public let format: UInt16
        public let protection: UInt16
        public let name: String
        public let capturedAt: String

        public init(handle: UInt32, _ data: [UInt8]) throws {
            self.handle = handle
            var c = Cursor(data)
            storageId = try c.u32()
            format = UInt16(truncatingIfNeeded: try c.u16())
            protection = UInt16(truncatingIfNeeded: try c.u16())
            size = try c.u32()
            try c.need(40)
            try c.seek(52)
            name = try c.string()
            capturedAt = try c.string()
        }

        /// Returns a MIME type only for media the app knows how to save; `nil` otherwise.
        public var mimeType: String? {
            if format == 0x3001 || size == 0 || name.contains("/") || name.contains("\\") || name.contains("\0") {
                return nil
            }
            let lower = name.lowercased()
            if lower.hasSuffix(".jpg") || lower.hasSuffix(".jpeg") { return "image/jpeg" }
            if lower.hasSuffix(".heif") || lower.hasSuffix(".heic") { return "image/heif" }
            if lower.hasSuffix(".nef") || lower.hasSuffix(".nrw") { return "image/x-nikon-nef" }
            if lower.hasSuffix(".mp4") { return "video/mp4" }
            if lower.hasSuffix(".mov") { return "video/quicktime" }
            return nil
        }

        public var isVideo: Bool { mimeType?.hasPrefix("video/") ?? false }
    }

    // MARK: - DeviceInfo

    public struct DeviceInfo {
        public let manufacturer: String
        public let model: String
        public let version: String
        public let operations: Set<UInt16>
        public let properties: Set<UInt16>

        public init(_ data: [UInt8]) throws {
            var c = Cursor(data)
            _ = try c.u16(); _ = try c.u32(); _ = try c.u16(); _ = try c.string(); _ = try c.u16()
            operations = try c.codes()
            _ = try c.codes()
            properties = try c.codes()
            _ = try c.codes()
            _ = try c.codes()
            manufacturer = try c.string()
            model = try c.string()
            version = try c.string()
            _ = try c.string()
        }
    }

    // MARK: - Property

    public struct Property {
        public let code: UInt16
        public let type: UInt16
        public let writable: Bool
        public let value: Int64
        public let choices: [Int64]
        public let range: Bool
        public let min: Int64, max: Int64, step: Int64

        public init(_ data: [UInt8]) throws {
            var c = Cursor(data)
            code = UInt16(truncatingIfNeeded: try c.u16())
            type = UInt16(truncatingIfNeeded: try c.u16())
            writable = (try c.u8()) == 1
            _ = try Ptp.scalar(&c, type)
            value = try Ptp.scalar(&c, type)
            let form = try c.u8()
            range = form == 1
            if range {
                min = try Ptp.scalar(&c, type)
                max = try Ptp.scalar(&c, type)
                step = try Ptp.scalar(&c, type)
                choices = []
            } else {
                min = 0; max = 0; step = 0
                if form == 2 {
                    let n = try c.u16()
                    if n > 2048 { throw PtpError.tooManyChoices }
                    var list = [Int64]()
                    for _ in 0..<n { list.append(try Ptp.scalar(&c, type)) }
                    choices = list
                } else if form == 0 {
                    choices = []
                } else {
                    throw PtpError.unknownPropertyForm
                }
            }
        }

        public func accepts(_ v: Int64) -> Bool {
            if !writable { return false }
            if !choices.isEmpty { return choices.contains(v) }
            return range && v >= min && v <= max && (step <= 0 || (v - min) % step == 0)
        }

        public func selectableValues() -> [Int64] {
            if !choices.isEmpty { return choices }
            if !range || step <= 0 || min > max { return [] }
            let intervals: Int64
            let (diff, overflow1) = max.subtractingReportingOverflow(min)
            if overflow1 { return [] }
            let (q, overflow2) = diff.dividedReportingOverflow(by: step)
            if overflow2 { return [] }
            intervals = q
            if intervals >= 250 { return [] }
            var values = [Int64]()
            values.reserveCapacity(Int(intervals) + 1)
            for i in 0...intervals { values.append(min + i * step) }
            return values
        }
    }

    /// Descriptor for a 4-byte extended Nikon property (`0x0001_Dxxx`, GetDevicePropDescEx
    /// 0x943A). Same value/data-phase layout as standard PTP after the 32-bit property code;
    /// this parser mirrors OpenCine `NikonCapabilityScan.parse(data:code:extended:)` and also
    /// accepts a 16-bit code when the body answers that way. Media sensitivity (0x0001D070) is
    /// one such property. The returned ordinary Property carries the decoded value/enums.
    public struct ExtendedProperty {
        public let property: Property?
        public let code: UInt32
        public let type: UInt16
        public let writable: Bool
        public let value: Int64
        public let choices: [Int64]
        public let range: Bool

        public init(_ data: [UInt8], code expected: UInt32) throws {
            // Try a 4-byte code first, then a 2-byte code if the camera answered the PIMA
            // layout. Only accept replies naming the property we asked for.
            var result: Property? = nil
            var foundCode: UInt32 = expected
            var foundType: UInt16 = 0
            var foundWritable = false
            var foundValue: Int64 = 0
            var foundChoices: [Int64] = []
            var foundRange = false
            let widths: [Int] = expected > 0xFFFF ? [4, 2] : [2, 4]
            for width in widths {
                var c = Cursor(data)
                do {
                    let reported: UInt32 = width == 4 ? try c.u32() : UInt32(try c.u16())
                    guard reported == expected else { continue }
                    let type = UInt16(try c.u16())
                    let getSet = try c.u8()
                    guard getSet <= 1 else { continue }
                    _ = try Ptp.scalar(&c, type) // default
                    let value = try Ptp.scalar(&c, type)
                    let form = try c.u8()
                    var choices: [Int64] = []
                    var range = false
                    var minV: Int64 = 0, maxV: Int64 = 0, step: Int64 = 0
                    if form == 1 {
                        range = true
                        minV = try Ptp.scalar(&c, type); maxV = try Ptp.scalar(&c, type); step = try Ptp.scalar(&c, type)
                    } else if form == 2 {
                        let n = Int(try c.u16())
                        guard n <= 2048 else { throw PtpError.tooManyChoices }
                        for _ in 0..<n { choices.append(try Ptp.scalar(&c, type)) }
                    } else if form != 0 { throw PtpError.unknownPropertyForm }
                    guard c.remaining == 0 else { continue }
                    // Build a normal Property from reconstructed descriptor bytes (16-bit code).
                    var bytes = [UInt8]()
                    Ptp.appendUInt16(&bytes, UInt16(truncatingIfNeeded: expected))
                    Ptp.appendUInt16(&bytes, type)
                    bytes.append(UInt8(getSet))
                    bytes += try Ptp.scalarBytes(type, value) // default placeholder
                    bytes += try Ptp.scalarBytes(type, value)
                    bytes.append(UInt8(form))
                    if range {
                        bytes += try Ptp.scalarBytes(type, minV)
                        bytes += try Ptp.scalarBytes(type, maxV)
                        bytes += try Ptp.scalarBytes(type, step)
                    } else if form == 2 {
                        Ptp.appendUInt16(&bytes, UInt16(choices.count))
                        for v in choices { bytes += try Ptp.scalarBytes(type, v) }
                    }
                    guard let built = try? Property(bytes), built.code == UInt16(truncatingIfNeeded: expected) else { continue }
                    result = built
                    foundCode = reported; foundType = type; foundWritable = getSet == 1
                    foundValue = value; foundChoices = choices; foundRange = range
                    break
                } catch { continue }
            }
            guard let result else { throw PtpError.unknownPropertyForm }
            self.property = result; self.code = foundCode; self.type = foundType
            self.writable = foundWritable; self.value = foundValue; self.choices = foundChoices; self.range = foundRange
            _ = result
        }
        public init(code: UInt32, type: UInt16, writable: Bool, value: Int64, choices: [Int64] = [], range: Bool = false) {
            self.code = code; self.type = type; self.writable = writable; self.value = value
            self.choices = choices; self.range = range; self.property = nil
        }
    }

    // MARK: - JPEG

    public static func jpeg(_ payload: [UInt8]) throws -> [UInt8] { try LiveFrame.parse(payload).jpeg ?? [] }

    static func jpegOffset(_ payload: [UInt8]) throws -> Int { try jpegOffset(payload, payload.count) }

    static func jpegOffset(_ payload: [UInt8], _ length: Int) throws -> Int {
        var i = 0
        while i + 3 < length && i < 65536 {
            if payload[i] == 0xFF && payload[i + 1] == 0xD8 && payload[i + 2] == 0xFF { return i }
            i += 1
        }
        throw PtpError.noJpegInPreview
    }

    public static func responseMessage(_ code: UInt16) -> String {
        switch code {
        case 0x2005: return "相机不支持此操作"
        case 0x200A: return "相机不支持此属性"
        case 0x2009: return "相机没有此文件"
        case 0x2007: return "数据传输不完整"
        case 0x2008: return "无效的存储卡（存储 ID 被机身拒绝）"
        case 0x200D: return "存储卡写保护"
        case 0x200E: return "存储空间不足"
        case 0x200F: return "相机拒绝访问（当前模式或设置不允许）"
        case 0x2019: return "相机忙，请稍后再试"
        case 0x201B: return "属性值格式不被接受"
        case 0x201C: return "机身不接受此参数值（当前色调／模式可能不允许）"
        case 0x201D: return "参数不受支持"
        case 0x201E: return "会话已打开"
        case 0x201F: return "传输已取消"
        case 0xA003: return "相机处于远程控制模式"
        case 0xA004: return "相机当前状态不允许，请检查拍照／视频拨杆和机身提示"
        case 0xA00B: return "相机尚未进入实时取景"
        case 0xA00C: return "相机取景无法放大"
        default: return "相机拒绝操作"
        }
    }
}

// MARK: - Errors

public enum PtpError: Error, LocalizedError, Equatable {
    case incompleteData                     // 相机数据不完整
    case stringMissingTerminator            // PTP 字符串缺少终止符
    case capabilityListTooLong               // 相机能力列表过长
    case handleListLength                    // 存储卡文件索引长度异常
    case unsupportedPropertyType(UInt16)
    case tooManyChoices
    case unknownPropertyForm
    case noJpegInPreview

    public var errorDescription: String? {
        switch self {
        case .incompleteData: return "相机数据不完整"
        case .stringMissingTerminator: return "PTP 字符串缺少终止符"
        case .capabilityListTooLong: return "相机能力列表过长"
        case .handleListLength: return "存储卡文件索引长度异常"
        case .unsupportedPropertyType(let t): return "不支持的属性类型 \(Ptp.hex(t))"
        case .tooManyChoices: return "属性选项过多"
        case .unknownPropertyForm: return "未知属性选项格式"
        case .noJpegInPreview: return "预览数据没有完整 JPEG 图像"
        }
    }
}
