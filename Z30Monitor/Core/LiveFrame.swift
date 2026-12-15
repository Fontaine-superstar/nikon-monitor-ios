import Foundation

/// One monitoring JPEG and the optional big-endian Nikon display information preceding it.
/// Ported from the Java `LiveFrame`. The reusable variant keeps a slice into the receive buffer
/// (no copy); the parsed variant copies the JPEG out.
public struct LiveFrame {
    public let jpeg: [UInt8]?
    public let rawBuffer: [UInt8]
    public let jpegOffset: Int
    public let jpegLength: Int
    public let headerLength: Int

    private init(jpeg: [UInt8]?, rawBuffer: [UInt8], jpegOffset: Int, jpegLength: Int, headerLength: Int) {
        self.jpeg = jpeg
        self.rawBuffer = rawBuffer
        self.jpegOffset = jpegOffset
        self.jpegLength = jpegLength
        self.headerLength = headerLength
    }

    public static func parse(_ payload: [UInt8]) throws -> LiveFrame {
        let start = try Ptp.jpegOffset(payload, payload.count)
        var end = payload.count - 2
        while end > start + 2 {
            if payload[end] == 0xFF && payload[end + 1] == 0xD9 {
                let copy = Array(payload[start..<(end + 2)])
                return LiveFrame(jpeg: copy, rawBuffer: payload, jpegOffset: start, jpegLength: copy.count, headerLength: start)
            }
            end -= 1
        }
        throw PtpError.noJpegInPreview
    }

    /// Parses JPEG slice bounds in-place without copying the frame buffer.
    public static func parseReusable(_ buffer: [UInt8], _ length: Int) throws -> LiveFrame {
        let start = try Ptp.jpegOffset(buffer, length)
        var end = length - 2
        while end > start + 2 {
            if buffer[end] == 0xFF && buffer[end + 1] == 0xD9 {
                return LiveFrame(jpeg: nil, rawBuffer: buffer, jpegOffset: start, jpegLength: end + 2 - start, headerLength: start)
            }
            end -= 1
        }
        throw PtpError.noJpegInPreview
    }

    /// The backing buffer to decode from (JPEG copy when present, otherwise the raw receive buffer).
    public var buffer: [UInt8] { jpeg ?? rawBuffer }
    public var offset: Int { jpeg != nil ? 0 : jpegOffset }
    public var length: Int { jpeg?.count ?? jpegLength }

    public func focusGeometry(jpegWidth: Int, jpegHeight: Int) -> Focus? {
        LiveFrame.focusGeometry(header: Array(rawBuffer.prefix(min(headerLength, rawBuffer.count))),
                                jpegLength: jpegLength, jpegWidth: jpegWidth, jpegHeight: jpegHeight)
    }

    /// Same as the instance method, but off a copied header. The reusable frame buffer is refilled
    /// by the next `GetLiveViewImage` while a frame is still being decoded, so the decode path must
    /// never keep a reference to `rawBuffer` — it hands over this copy instead.
    public static func focusGeometry(header: [UInt8], jpegLength: Int, jpegWidth: Int, jpegHeight: Int) -> Focus? {
        LiveFrame.focusGeometry(header, headerLength: header.count, jpegLength: jpegLength,
                                jpegWidth: jpegWidth, jpegHeight: jpegHeight)
    }

    private static func focusGeometry(_ data: [UInt8], headerLength: Int, jpegLength: Int,
                                      jpegWidth: Int, jpegHeight: Int) -> Focus? {
        guard headerLength <= data.count, !data.isEmpty else { return nil }
        func u16(_ o: Int) -> Int {
            guard o >= 0, o + 1 < headerLength else { return 0 }
            return (Int(data[o]) << 8) | Int(data[o + 1])
        }
        func i32(_ o: Int) -> Int32 {
            guard o >= 0, o + 3 < headerLength else { return 0 }
            return Int32(bitPattern: UInt32(data[o]) << 24 | UInt32(data[o + 1]) << 16
                | UInt32(data[o + 2]) << 8 | UInt32(data[o + 3]))
        }
        var base = 0
        while base <= 12 && base + 56 <= headerLength {
            let version = u16(base)
            if (version == 1 || version == 2)
                && i32(base + 8) == Int32(headerLength - base)
                && i32(base + 12) == Int32(jpegLength)
                && u16(base + 28) == jpegWidth && u16(base + 30) == jpegHeight {
                let hasBox = base + 44 < headerLength && (Int(data[base + 44]) & 0xFF) > 0
                return geometry(data, headerLength: headerLength, base + 16, base + 20, base + 24, base + 48, hasBox,
                                base + 42 < headerLength && data[base + 42] == 2)
            }
            // The legacy header identifies its length and contains the encoded image dimensions.
            if i32(base) == Int32(headerLength - base - 8)
                && u16(base + 8) == jpegWidth && u16(base + 10) == jpegHeight
                && (u16(base + 12) > jpegWidth || u16(base + 14) > jpegHeight) {
                return geometry(data, headerLength: headerLength, base + 12, base + 16, base + 20, base + 24, true, false)
            }
            base += 2
        }
        return nil
    }

    private static func geometry(_ data: [UInt8], headerLength: Int, _ whole: Int, _ extent: Int, _ center: Int, _ box: Int,
                          _ hasBox: Bool, _ focused: Bool) -> Focus? {
        func u16(_ o: Int) -> Int {
            guard o >= 0, o + 1 < headerLength else { return 0 }
            return (Int(data[o]) << 8) | Int(data[o + 1])
        }
        let width = u16(whole), height = u16(whole + 2)
        let viewWidth = u16(extent), viewHeight = u16(extent + 2)
        let centerX = u16(center), centerY = u16(center + 2)
        let left = Double(centerX) - Double(viewWidth) / 2.0
        let top = Double(centerY) - Double(viewHeight) / 2.0
        if width < 32 || height < 32 || width > 16384 || height > 16384
            || viewWidth < 32 || viewHeight < 32 || left < -0.5 || top < -0.5
            || left + Double(viewWidth) > Double(width) + 0.5 || top + Double(viewHeight) > Double(height) + 0.5 {
            return nil
        }
        let afWidth = hasBox ? u16(box) : 0, afHeight = hasBox ? u16(box + 2) : 0
        let afX = hasBox ? u16(box + 4) : 0, afY = hasBox ? u16(box + 6) : 0
        if afWidth <= 0 || afWidth > width / 2 || afHeight <= 0 || afHeight > height / 2
            || afX <= 0 || afX >= width || afY <= 0 || afY >= height { return nil }
        return Focus(width: width, height: height, viewWidth: viewWidth, viewHeight: viewHeight,
                     boxWidth: afWidth, boxHeight: afHeight, boxX: afX, boxY: afY, left: left, top: top, focused: focused)
    }

    /// Sensor-frame geometry reported in the Nikon live-view header; used to map taps to AF coordinates.
    public struct Focus {
        public let width: Int, height: Int, viewWidth: Int, viewHeight: Int
        public let boxWidth: Int, boxHeight: Int, boxX: Int, boxY: Int
        public let left: Double, top: Double
        public let focused: Bool

        public func cameraX(_ normalized: Float) -> Int { Focus.coordinate(left, viewWidth, width, boxWidth, normalized) }
        public func cameraY(_ normalized: Float) -> Int { Focus.coordinate(top, viewHeight, height, boxHeight, normalized) }

        private static func coordinate(_ start: Double, _ extent: Int, _ size: Int, _ box: Int, _ normalized: Float) -> Int {
            let half = box / 2
            let raw = Int((start + Double(extent) * Double(normalized)).rounded())
            return max(half + 1, min(size - half - 1, raw))
        }
    }
}
