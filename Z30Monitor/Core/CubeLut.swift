import Foundation

/// A .cube 3D table stored as an RGB image tiled by blue slice.
/// Ported from the Java `CubeLut`. Pixel layout is `0xAARRGGBB` with red fastest, tiled into
/// `columns = ceil(sqrt(size))` slices per row — identical to the Android atlas so the Metal shader
/// can use the same `locate()` math as the original AGSL shader.
public struct CubeLut {
    public let size: Int
    public let columns: Int
    public let minimum: [Float]
    public let maximum: [Float]
    /// ARGB pixels laid out as an atlas of width `size * columns`.
    public let pixels: [UInt32]

    public init(size: Int, columns: Int, minimum: [Float], maximum: [Float], pixels: [UInt32]) {
        self.size = size
        self.columns = columns
        self.minimum = minimum
        self.maximum = maximum
        self.pixels = pixels
    }

    public var atlasWidth: Int { size * columns }
    public var atlasHeight: Int { size * ((size + columns - 1) / columns) }
    public var paddedStride: Int { size + 2 }
    public var paddedWidth: Int { paddedStride * columns }
    public var paddedHeight: Int { paddedStride * ((size + columns - 1) / columns) }
    public var rows: Int { (size + columns - 1) / columns }

    public static func identity(_ size: Int) -> CubeLut {
        precondition(size >= 2 && size <= 65, "支持 2 到 65 点的 3D LUT")
        let columns = Int((Double(size).squareRoot()).rounded(.up))
        let rows = (size + columns - 1) / columns
        var pixels = [UInt32](repeating: 0, count: size * size * columns * rows)
        let scale = Float(size - 1)
        for b in 0..<size {
            let blue = UInt32(CubeLut.channel(Float(b) / scale))
            let baseCol = (b % columns) * size
            let baseRow = (b / columns) * size
            for g in 0..<size {
                let green = UInt32(CubeLut.channel(Float(g) / scale)) << 8
                let rowOffset = (baseRow + g) * size * columns + baseCol
                for r in 0..<size {
                    pixels[rowOffset + r] = 0xFF000000 | (UInt32(CubeLut.channel(Float(r) / scale)) << 16) | green | blue
                }
            }
        }
        return CubeLut(size: size, columns: columns, minimum: [0, 0, 0], maximum: [1, 1, 1], pixels: pixels)
    }

    public func texel(_ r: Int, _ g: Int, _ b: Int) -> UInt32 {
        pixels[(b / columns * size + g) * size * columns + b % columns * size + r]
    }

    /// Builds a slice-padded 2D atlas with a 1-texel clamped border per blue slice to prevent bilinear bleeding.
    public func paddedPixels() -> [UInt32] {
        let stride = paddedStride
        let width = paddedWidth
        let rows = self.rows
        var padded = [UInt32](repeating: 0xFF000000, count: width * stride * rows)
        for b in 0..<size {
            let baseCol = (b % columns) * stride
            let baseRow = (b / columns) * stride
            for py in 0..<stride {
                let g = max(0, min(size - 1, py - 1))
                let outRow = (baseRow + py) * width + baseCol
                let inRow = (b / columns * size + g) * size * columns + (b % columns) * size
                padded[outRow] = pixels[inRow]
                for i in 0..<size { padded[outRow + 1 + i] = pixels[inRow + i] }
                padded[outRow + size + 1] = pixels[inRow + size - 1]
            }
        }
        return padded
    }

    /// Evaluates trilinear 3D LUT grading in sRGB [0..255] space on CPU (used when saving graded frames).
    public func applyArgb(_ argb: UInt32, strength: Float) -> UInt32 {
        let mix = CubeLut.clamp01(strength)
        if mix <= 0 { return argb }
        var single = [argb]
        applyToPixels(&single, mix)
        return single[0]
    }

    public func applyToPixels(_ argbPixels: inout [UInt32], _ strength: Float) {
        let mix = CubeLut.clamp01(strength)
        if mix <= 0 || argbPixels.isEmpty { return }
        let scale = Float(size - 1)
        let minR = minimum[0], minG = minimum[1], minB = minimum[2]
        let invSpanR = 1 / (maximum[0] - minR)
        let invSpanG = 1 / (maximum[1] - minG)
        let invSpanB = 1 / (maximum[2] - minB)
        let atlasW = size * columns
        let maxIdx = size - 1
        for i in 0..<argbPixels.count {
            let pixel = argbPixels[i]
            let a = pixel & 0xFF000000
            let ir = Int((pixel >> 16) & 255)
            let ig = Int((pixel >> 8) & 255)
            let ib = Int(pixel & 255)
            let vr = CubeLut.clamp01((Float(ir) / 255 - minR) * invSpanR) * scale
            let vg = CubeLut.clamp01((Float(ig) / 255 - minG) * invSpanG) * scale
            let vb = CubeLut.clamp01((Float(ib) / 255 - minB) * invSpanB) * scale
            let r0 = Int(vr), g0 = Int(vg), b0 = Int(vb)
            let r1 = min(r0 + 1, maxIdx), g1 = min(g0 + 1, maxIdx), b1 = min(b0 + 1, maxIdx)
            let fr = vr - Float(r0), fg = vg - Float(g0), fb = vb - Float(b0)

            let s0 = (b0 / columns * size) * atlasW + (b0 % columns) * size
            let s1 = (b1 / columns * size) * atlasW + (b1 % columns) * size
            let c000 = pixels[s0 + g0 * atlasW + r0], c100 = pixels[s0 + g0 * atlasW + r1]
            let c010 = pixels[s0 + g1 * atlasW + r0], c110 = pixels[s0 + g1 * atlasW + r1]
            let c001 = pixels[s1 + g0 * atlasW + r0], c101 = pixels[s1 + g0 * atlasW + r1]
            let c011 = pixels[s1 + g1 * atlasW + r0], c111 = pixels[s1 + g1 * atlasW + r1]

            let outR = CubeLut.trilinear((c000 >> 16) & 255, (c100 >> 16) & 255, (c010 >> 16) & 255, (c110 >> 16) & 255,
                                         (c001 >> 16) & 255, (c101 >> 16) & 255, (c011 >> 16) & 255, (c111 >> 16) & 255, fr, fg, fb)
            let outG = CubeLut.trilinear((c000 >> 8) & 255, (c100 >> 8) & 255, (c010 >> 8) & 255, (c110 >> 8) & 255,
                                         (c001 >> 8) & 255, (c101 >> 8) & 255, (c011 >> 8) & 255, (c111 >> 8) & 255, fr, fg, fb)
            let outB = CubeLut.trilinear(c000 & 255, c100 & 255, c010 & 255, c110 & 255,
                                         c001 & 255, c101 & 255, c011 & 255, c111 & 255, fr, fg, fb)

            let rr = CubeLut.clampByte(Float(ir) + (outR - Float(ir)) * mix)
            let gg = CubeLut.clampByte(Float(ig) + (outG - Float(ig)) * mix)
            let bb = CubeLut.clampByte(Float(ib) + (outB - Float(ib)) * mix)
            argbPixels[i] = a | (UInt32(rr) << 16) | (UInt32(gg) << 8) | UInt32(bb)
        }
    }

    /// Convenience for CoreGraphics pixel buffers (RGBA8, 4 bytes per pixel). Grade is applied in place.
    public func applyToRGBA8(_ rgba: inout [UInt8], strength: Float) {
        guard rgba.count % 4 == 0, strength > 0 else { return }
        var argb = [UInt32](repeating: 0, count: rgba.count / 4)
        for i in 0..<argb.count {
            let o = i * 4
            argb[i] = 0xFF00_0000 | (UInt32(rgba[o]) << 16) | (UInt32(rgba[o + 1]) << 8) | UInt32(rgba[o + 2])
        }
        applyToPixels(&argb, strength)
        for i in 0..<argb.count {
            let o = i * 4
            rgba[o] = UInt8((argb[i] >> 16) & 0xFF)
            rgba[o + 1] = UInt8((argb[i] >> 8) & 0xFF)
            rgba[o + 2] = UInt8(argb[i] & 0xFF)
        }
    }

    private static func trilinear(_ c000: UInt32, _ c100: UInt32, _ c010: UInt32, _ c110: UInt32,
                                  _ c001: UInt32, _ c101: UInt32, _ c011: UInt32, _ c111: UInt32,
                                  _ fr: Float, _ fg: Float, _ fb: Float) -> Float {
        func f(_ v: UInt32) -> Float { Float(v) }
        let c00 = f(c000) + (f(c100) - f(c000)) * fr
        let c10 = f(c010) + (f(c110) - f(c010)) * fr
        let c01 = f(c001) + (f(c101) - f(c001)) * fr
        let c11 = f(c011) + (f(c111) - f(c011)) * fr
        let c0 = c00 + (c10 - c00) * fg
        let c1 = c01 + (c11 - c01) * fg
        return c0 + (c1 - c0) * fb
    }

    private static func clamp01(_ v: Float) -> Float { max(0, min(1, v)) }
    private static func clampByte(_ v: Float) -> Int { max(0, min(255, Int(v.rounded()))) }

    public enum LutError: Error, LocalizedError {
        case invalidSize, tooLarge, invalidInputRange, invalidLine, notEnoughSamples, oneDimensional, invalidNumber

        public var errorDescription: String? {
            switch self {
            case .invalidSize: return "支持 2 到 65 点的 3D LUT"
            case .tooLarge: return "LUT 文件超过 16 MB"
            case .invalidInputRange: return "LUT 输入范围无效"
            case .invalidLine: return "LUT 数据行无效或数量过多"
            case .notEnoughSamples: return "LUT 采样点不足"
            case .oneDimensional: return "请选择 3D .cube 文件"
            case .invalidNumber: return "LUT 中存在无效数字"
            }
        }
    }

    /// Parses `.cube` text. Accepts TITLE / DOMAIN_MIN / DOMAIN_MAX / LUT_3D_INPUT_RANGE / LUT_3D_SIZE.
    public static func read(_ text: String) throws -> CubeLut {
        var minimum = [Float](repeating: 0, count: 3)
        var maximum = [Float](repeating: 1, count: 3)
        var size = 0, columns = 0, count = 0
        var pixels: [UInt32]? = nil
        // Some .cube exports mix CRLF and bare-CR terminators; splitting on `isNewline` treats
        // "\n", "\r\n" and "\r" alike so such files load instead of failing with notEnoughSamples.
        for rawLine in text.split(omittingEmptySubsequences: false, whereSeparator: { $0.isNewline }) {
            var line = String(rawLine)
            if let comment = line.firstIndex(of: "#") { line = String(line[..<comment]) }
            line = line.replacingOccurrences(of: "\u{FEFF}", with: "").trimmingCharacters(in: .whitespaces)
            if line.isEmpty { continue }
            let fields = line.split(whereSeparator: { $0 == " " || $0 == "\t" }).map(String.init)
            switch fields[0] {
            case "TITLE": break
            case "LUT_3D_SIZE":
                if pixels != nil || fields.count != 2 { throw LutError.invalidLine }
                guard let s = Int(fields[1]) else { throw LutError.invalidNumber }
                if s < 2 || s > 65 { throw LutError.invalidSize }
                size = s
                columns = Int((Double(size).squareRoot()).rounded(.up))
                pixels = [UInt32](repeating: 0, count: size * size * columns * ((size + columns - 1) / columns))
            case "DOMAIN_MIN": minimum = try vector(fields, 1)
            case "DOMAIN_MAX": maximum = try vector(fields, 1)
            case "LUT_3D_INPUT_RANGE":
                if fields.count != 3 { throw LutError.invalidInputRange }
                let low = try number(fields[1]), high = try number(fields[2])
                minimum = [low, low, low]
                maximum = [high, high, high]
            case "LUT_1D_SIZE": throw LutError.oneDimensional
            default:
                if pixels == nil || count >= size * size * size || fields.count != 3 { throw LutError.invalidLine }
                let r = count % size
                let g = (count / size) % size
                let b = count / (size * size)
                pixels![(b / columns * size + g) * size * columns + b % columns * size + r] = 0xFF000000
                    | (UInt32(channel(try number(fields[0]))) << 16)
                    | (UInt32(channel(try number(fields[1]))) << 8)
                    | UInt32(channel(try number(fields[2])))
                count += 1
            }
        }
        if pixels == nil || count != size * size * size { throw LutError.notEnoughSamples }
        for i in 0..<3 {
            if minimum[i] >= maximum[i] || !(maximum[i] - minimum[i]).isFinite { throw LutError.invalidInputRange }
        }
        return CubeLut(size: size, columns: columns, minimum: minimum, maximum: maximum, pixels: pixels!)
    }

    private static func vector(_ fields: [String], _ start: Int) throws -> [Float] {
        if fields.count != start + 3 { throw LutError.invalidInputRange }
        return [try number(fields[start]), try number(fields[start + 1]), try number(fields[start + 2])]
    }

    private static func number(_ value: String) throws -> Float {
        guard let result = Float(value), result.isFinite else { throw LutError.invalidNumber }
        return result
    }

    private static func channel(_ value: Float) -> Int { Int((max(0, min(1, value)) * 255).rounded()) }
}
