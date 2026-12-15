import Foundation
import CoreGraphics
import Metal
import MetalKit
import simd

/// Computes the luma / RGB histogram and the waveform off the main thread.
///
/// The waveform keeps the original point-cloud representation (one sample → one point at
/// `(x, 63 - lumaBin)`) but the sampling grid is 192 × 108 (was 96 × 54), so the small tile
/// shows four times as many points; `waveformRGB` additionally carries each sample's R / G / B
/// level for the enlarged three-channel view.
public final class ScopeAnalyzer {
    public static let sampleWidth = 192
    public static let sampleHeight = 108
    public static let binCount = 64

    public struct Snapshot {
        public var histogramBins = [Int](repeating: 0, count: 64)
        public var histogramPeak = 0
        /// Per-channel 64-bin histograms (stacked RGB histogram view).
        public var redBins = [Int](repeating: 0, count: 64)
        public var greenBins = [Int](repeating: 0, count: 64)
        public var blueBins = [Int](repeating: 0, count: 64)
        /// (x, y) pairs in sample space; y is `63 - bin` so the waveform plots bottom-up.
        public var waveformPoints = [Float]()
        /// (x, r, g, b) per sample: `63 - channelBin` for red, green and blue.
        public var waveformRGB = [Float]()
        public var hasHistogram = false
        public var hasRGBHistogram = false
        public var hasWaveform = false

        public init() {}
    }

    public init() {}

    /// `pixels` is RGBA8 (or BGRA8 when `bgra`), row-major, `width * bytesPerRow` bytes per row.
    public func analyze(pixels: [UInt8], width: Int, height: Int, bytesPerRow: Int, bgra: Bool,
                        histogram: Bool, waveform: Bool) -> Snapshot? {
        guard !pixels.isEmpty, histogram || waveform else { return nil }
        var out = Snapshot()
        if histogram {
            out.histogramBins = [Int](repeating: 0, count: 64)
            out.redBins = [Int](repeating: 0, count: 64)
            out.greenBins = [Int](repeating: 0, count: 64)
            out.blueBins = [Int](repeating: 0, count: 64)
        }
        let count = ScopeAnalyzer.sampleWidth * ScopeAnalyzer.sampleHeight
        if waveform {
            out.waveformPoints.reserveCapacity(count * 2)
            out.waveformRGB.reserveCapacity(count * 4)
        }
        var peak = 0
        let sw = ScopeAnalyzer.sampleWidth, sh = ScopeAnalyzer.sampleHeight
        // Nearest-neighbour downsample; close enough for a 64-bin scope and no second render pass.
        for sy in 0..<sh {
            let y = min(height - 1, sy * height / sh)
            let row = y * bytesPerRow
            for sx in 0..<sw {
                let x = min(width - 1, sx * width / sw)
                let i = row + x * 4
                let r = Int(pixels[i + (bgra ? 2 : 0)])
                let g = Int(pixels[i + 1])
                let b = Int(pixels[i + (bgra ? 0 : 2)])
                let luma = (54 * r + 183 * g + 19 * b) >> 8
                let bin = luma >> 2
                if histogram {
                    out.histogramBins[bin] += 1
                    out.redBins[r >> 2] += 1
                    out.greenBins[g >> 2] += 1
                    out.blueBins[b >> 2] += 1
                    peak = max(peak, out.histogramBins[bin])
                }
                if waveform {
                    let fx = Float(sx)
                    out.waveformPoints.append(fx)
                    out.waveformPoints.append(Float(63 - bin))
                    out.waveformRGB.append(fx)
                    out.waveformRGB.append(Float(63 - (r >> 2)))
                    out.waveformRGB.append(Float(63 - (g >> 2)))
                    out.waveformRGB.append(Float(63 - (b >> 2)))
                }
            }
        }
        out.histogramPeak = peak
        out.hasHistogram = histogram && peak > 0
        out.hasRGBHistogram = out.hasHistogram
        out.hasWaveform = waveform
        return out
    }
}

/// GPU display pipeline: uploads live frames, keeps the slice-padded LUT atlas as a texture and
/// runs the Metal port of the Android AGSL shader. The output is presented by `MonitorView` via
/// a `MTKView`; this class is the `MTKViewDelegate`.
public final class MonitorRenderer: NSObject, MTKViewDelegate {
    public struct Effects: Equatable {
        public var lut: CubeLut?
        public var strength: Float = 0
        public var split = false
        public var splitPos: Float = 0.5
        public var mirror = false
        public var zebra: Float = 0
        /// 0 = ↗ stripes, 1 = ↘ stripes (spec 斑马纹方向).
        public var zebraDirection: Float = 0
        public var peaking = false
        /// Peaking mark colour (spec 黑/白/红/绿/蓝) and sensitivity 0…1 (spec 强度).
        public var peakingColor = SIMD3<Float>(1.0, 0.18, 0.15)
        public var peakingStrength: Float = 0.6
        public var falseColor = false
        public init() {}

        public static func == (a: Effects, b: Effects) -> Bool {
            guard a.strength == b.strength, a.split == b.split, a.splitPos == b.splitPos, a.mirror == b.mirror,
                  a.zebra == b.zebra, a.zebraDirection == b.zebraDirection, a.peaking == b.peaking,
                  a.peakingColor == b.peakingColor, a.peakingStrength == b.peakingStrength,
                  a.falseColor == b.falseColor else { return false }
            switch (a.lut, b.lut) {
            case (nil, nil): return true
            case (let l?, let r?): return l.size == r.size && l.pixels == r.pixels
            default: return false
            }
        }
    }

    public static let device: MTLDevice? = MTLCreateSystemDefaultDevice()
    private let device: MTLDevice
    private let queue: MTLCommandQueue
    private let pipeline: MTLComputePipelineState
    private var frameTexture: MTLTexture?
    private var atlasTexture: MTLTexture?
    private var atlasPixels: [UInt32]?
    private var atlasSize = 0
    private var frameSize = CGSize.zero
    private let lock = NSLock()
    private var latestPixels: (pixels: [UInt8], width: Int, height: Int, bgra: Bool)?
    private var storedEffects = Effects()
    /// Thread-safe: set on the main thread from `updateUIView`, read on the display-link thread.
    public var effects: Effects {
        get { lock.lock(); defer { lock.unlock() }; return storedEffects }
        set { lock.lock(); storedEffects = newValue; lock.unlock() }
    }

    public var onFrameUploaded: ((CGImage) -> Void)?

    public init?(view: MTKView) {
        guard let device = MonitorRenderer.device, let q = device.makeCommandQueue() else { return nil }
        self.device = device
        queue = q
        // The .metal file is shipped as a bundle resource and compiled at launch, so the build does
        // not depend on Xcode's separately-downloaded Metal toolchain. Behaviour is identical.
        guard let url = Bundle.main.url(forResource: "MonitorEffects", withExtension: "metal"),
              let src = try? String(contentsOf: url, encoding: .utf8),
              let lib = try? device.makeLibrary(source: src, options: nil),
              let fn = lib.makeFunction(name: "monitorEffectsKernel"),
              let p = try? device.makeComputePipelineState(function: fn) else { return nil }
        pipeline = p
        super.init()
        view.device = device
        view.colorPixelFormat = .bgra8Unorm
        view.isPaused = true
        view.enableSetNeedsDisplay = false
        view.framebufferOnly = false
        view.delegate = self
    }

    // MARK: - Frame upload

    /// Decodes a JPEG on the caller's thread and schedules an upload on the next draw.
    public func enqueue(jpeg: [UInt8]) {
        guard let image = MonitorRenderer.decode(jpeg) else { return }
        enqueue(cgImage: image)
    }

    /// Uploads an already-decoded frame (the model decodes once for scopes and shares it here).
    public func enqueue(cgImage image: CGImage) {
        guard let px = MonitorRenderer.rgbaPixels(of: image) else { return }
        enqueue(pixels: px.pixels, width: px.width, height: px.height)
    }

    /// Hands over RGBA8 pixels that the model has already produced for the scope pass, so the
    /// frame is rasterised once per live frame instead of twice (model + renderer). Thread-safe.
    public func enqueue(pixels: [UInt8], width: Int, height: Int) {
        lock.lock()
        latestPixels = (pixels, width, height, false)
        lock.unlock()
    }

    private static func decode(_ jpeg: [UInt8]) -> CGImage? {
        guard let src = CGImageSourceCreateWithData(Data(jpeg) as CFData, nil),
              let image = CGImageSourceCreateImageAtIndex(src, 0, nil) else { return nil }
        // Guard against absurd dimensions the same way the Android code did (12 MP cap).
        if image.width <= 0 || image.height <= 0 || image.width * image.height > 12_000_000 { return nil }
        return image
    }

    private static func rgbaPixels(of image: CGImage) -> (pixels: [UInt8], width: Int, height: Int, bgra: Bool)? {
        let w = image.width, h = image.height
        var pixels = [UInt8](repeating: 0, count: w * h * 4)
        guard let ctx = CGContext(data: &pixels, width: w, height: h, bitsPerComponent: 8, bytesPerRow: w * 4,
                                  space: CGColorSpace(name: CGColorSpace.sRGB)!,
                                  bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue) else { return nil }
        ctx.interpolationQuality = .none
        ctx.draw(image, in: CGRect(x: 0, y: 0, width: w, height: h))
        return (pixels, w, h, false)
    }

    // MARK: - LUT atlas

    private func rebuildAtlas(_ lut: CubeLut) {
        let w = lut.paddedWidth, h = lut.paddedHeight
        let desc = MTLTextureDescriptor.texture2DDescriptor(pixelFormat: .rgba8Unorm, width: w, height: h, mipmapped: false)
        desc.usage = [.shaderRead]
        guard let tex = device.makeTexture(descriptor: desc) else { return }
        let argb = lut.paddedPixels()
        var rgba = [UInt8](repeating: 0, count: argb.count * 4)
        for (i, p) in argb.enumerated() {
            rgba[i * 4] = UInt8((p >> 16) & 0xFF)
            rgba[i * 4 + 1] = UInt8((p >> 8) & 0xFF)
            rgba[i * 4 + 2] = UInt8(p & 0xFF)
            rgba[i * 4 + 3] = 255
        }
        tex.replace(region: MTLRegionMake2D(0, 0, w, h), mipmapLevel: 0, withBytes: rgba, bytesPerRow: w * 4)
        atlasTexture = tex
        atlasPixels = lut.pixels
        atlasSize = lut.size
    }

    // MARK: - MTKViewDelegate

    public func mtkView(_ view: MTKView, drawableSizeWillChange size: CGSize) {}

    public func draw(in view: MTKView) {
        lock.lock()
        let pending = latestPixels
        latestPixels = nil
        let fx = storedEffects
        lock.unlock()

        if let p = pending { uploadFrame(p) }
        // CubeLut is a struct: compare its pixel payload (not a bridged array identity) so the
        // atlas texture is rebuilt only when the selected LUT actually changes.
        if let lut = fx.lut {
            if atlasPixels != lut.pixels || atlasTexture == nil { rebuildAtlas(lut) }
        } else {
            atlasPixels = nil
            atlasTexture = nil
        }

        guard let frame = frameTexture, let drawable = view.currentDrawable,
              let cmd = queue.makeCommandBuffer(), let enc = cmd.makeComputeCommandEncoder(),
              let atlas = atlasTexture ?? makeEmptyAtlas() else { return }

        let out = drawable.texture
        let n = fx.lut != nil ? max(1, atlasSize) : 1
        enc.setComputePipelineState(pipeline)
        enc.setTexture(frame, index: 0)
        enc.setTexture(atlas, index: 1)
        enc.setTexture(out, index: 2)
        var u = Uniforms(size: Float(n),
                         stride: Float(n + 2),
                         columns: Float(fx.lut?.columns ?? 1),
                         lutStrength: fx.lut == nil ? 0 : fx.strength,
                         splitMode: fx.split ? (fx.mirror ? -1 : 1) : 0,
                         splitPos: fx.splitPos,
                         frameWidth: Float(frame.width),
                         zebra: fx.zebra,
                         zebraDirection: fx.zebraDirection,
                         peaking: fx.peaking ? 1 : 0,
                         peakingStrength: fx.peakingStrength,
                         falseColor: fx.falseColor ? 1 : 0,
                         peakingColor: fx.peakingColor,
                         domainMin: SIMD3(fx.lut?.minimum ?? [0, 0, 0]),
                         domainMax: SIMD3(fx.lut?.maximum ?? [1, 1, 1]))
        enc.setBytes(&u, length: MemoryLayout<Uniforms>.stride, index: 0)
        // One kernel handles effects AND aspect-fit letterboxing for every frame path.
        let tw = max(1, pipeline.threadExecutionWidth)
        let th = max(1, min(tw, pipeline.maxTotalThreadsPerThreadgroup / tw))
        let gw = (out.width + tw - 1) / tw, gh = (out.height + th - 1) / th
        enc.dispatchThreadgroups(MTLSize(width: gw, height: gh, depth: 1),
                                 threadsPerThreadgroup: MTLSize(width: tw, height: th, depth: 1))
        enc.endEncoding()
        cmd.present(drawable)
        cmd.commit()
    }

    private var emptyAtlas: MTLTexture?

    private func makeEmptyAtlas() -> MTLTexture? {
        if let e = emptyAtlas { return e }
        let desc = MTLTextureDescriptor.texture2DDescriptor(pixelFormat: .rgba8Unorm, width: 1, height: 1, mipmapped: false)
        desc.usage = [.shaderRead]
        let t = device.makeTexture(descriptor: desc)
        var px: [UInt8] = [0, 0, 0, 255]
        t?.replace(region: MTLRegionMake2D(0, 0, 1, 1), mipmapLevel: 0, withBytes: &px, bytesPerRow: 4)
        emptyAtlas = t
        return t
    }

    private func uploadFrame(_ p: (pixels: [UInt8], width: Int, height: Int, bgra: Bool)) {
        if frameTexture == nil || frameSize.width != CGFloat(p.width) || frameSize.height != CGFloat(p.height) {
            let desc = MTLTextureDescriptor.texture2DDescriptor(pixelFormat: .rgba8Unorm, width: p.width, height: p.height, mipmapped: false)
            desc.usage = [.shaderRead]
            desc.storageMode = .shared
            guard let tex = device.makeTexture(descriptor: desc) else { return }
            frameTexture = tex
            frameSize = CGSize(width: p.width, height: p.height)
        }
        guard let tex = frameTexture else { return }
        // `p.pixels` is a unique, immutable copy owned by this call: bind it directly instead of
        // copying the whole frame into a mutable local first.
        p.pixels.withUnsafeBytes { raw in
            guard let base = raw.baseAddress else { return }
            tex.replace(region: MTLRegionMake2D(0, 0, p.width, p.height), mipmapLevel: 0,
                        withBytes: base, bytesPerRow: p.width * 4)
        }
    }

    // MARK: - Scopes

    /// Runs the CPU scope pass on the most recently uploaded frame (caller supplies the pixels to
    /// avoid holding a second copy in the renderer).
    public func scopes(from pixels: [UInt8], width: Int, height: Int, histogram: Bool, waveform: Bool) -> ScopeAnalyzer.Snapshot? {
        ScopeAnalyzer().analyze(pixels: pixels, width: width, height: height, bytesPerRow: width * 4, bgra: false,
                                histogram: histogram, waveform: waveform)
    }
}

/// Swift mirror of the `Uniforms` struct in MonitorEffects.metal (keep field order in sync).
struct Uniforms {
    var size: Float
    var stride: Float
    var columns: Float
    var lutStrength: Float
    var splitMode: Float
    var splitPos: Float
    var frameWidth: Float
    var zebra: Float
    var zebraDirection: Float
    var peaking: Float
    var peakingStrength: Float
    var falseColor: Float
    var peakingColor: SIMD3<Float>
    var domainMin: SIMD3<Float>
    var domainMax: SIMD3<Float>
}
