import CoreImage
import Foundation
import CoreGraphics
import Metal
import MetalKit
import simd

/// Computes the luma / RGB histogram and the waveform off the main thread.
///
/// Modelled on OpenZCine's `ScopeSampler` (OpenCineMedia): the walk is over the
/// **full-resolution** frame pixels, every channel is kept at its full 8-bit code value
/// (256 bins, no 64-level quantisation) and the horizontal position of a trace is the real pixel
/// column. The waveform is then accumulated as a per-(column, level) density and rasterised
/// straight into the two pictures the views draw:
///
/// * `waveformImage` — the small card's original raster (192 × 64), in its original #80F5D0
///   additive look. The density is folded into that raster by summing, so every sample still
///   contributes; only the output picture has the size the card always had.
/// * `waveformRGBImage` — three additive channel traces (OpenZCine overlay R/G/B palette) at
///   the enlarged view's own drawing size, so no display-time minification aliases the trace.
public final class ScopeAnalyzer {
    /// 8-bit code levels: luma, R, G and B each have their own 256-bin histogram.
    public static let binCount = 256
    /// Small waveform picture: the card's raster size before this change (192 × 64).
    public static let smallWidth = 192
    public static let smallHeight = 64
    /// Enlarged RGB waveform picture: the enlarged view draws 364 pt wide × 156 pt high; the
    /// raster uses the frame's own column count (one column per frame column, capped) so the
    /// trace has no gaps when it is drawn at the view's size.
    public static let rgbMaxWidth = 1092
    public static let rgbHeight = 156

    public struct Snapshot {
        /// 256-bin luma histogram.
        public var histogramBins = [Int](repeating: 0, count: ScopeAnalyzer.binCount)
        public var histogramPeak = 0
        /// Per-channel 256-bin histograms (RGB histogram views).
        public var redBins = [Int](repeating: 0, count: ScopeAnalyzer.binCount)
        public var greenBins = [Int](repeating: 0, count: ScopeAnalyzer.binCount)
        public var blueBins = [Int](repeating: 0, count: ScopeAnalyzer.binCount)
        public var hasHistogram = false
        public var hasRGBHistogram = false
        public var hasWaveform = false
        /// Small tile waveform picture, transparent RGBA trace: only the lit trace pixels
        /// contribute, so no dark rectangle is laid over the glass / picture.
        public var waveformImage: CGImage?
        /// Enlarged three-channel waveform picture, transparent RGBA trace (opaque colour on
        /// covered pixels, alpha 0 everywhere else).
        public var waveformRGBImage: CGImage?

        public init() {}
    }

    public init() {}

    /// `pixels` is RGBA8 (or BGRA8 when `bgra`), row-major, `width * bytesPerRow` bytes per row.
    public func analyze(pixels: [UInt8], width: Int, height: Int, bytesPerRow: Int, bgra: Bool,
                        histogram: Bool, waveform: Bool) -> Snapshot? {
        guard !pixels.isEmpty, width > 0, height > 0, histogram || waveform else { return nil }
        var out = Snapshot()
        let sw = ScopeAnalyzer.smallWidth, sh = ScopeAnalyzer.smallHeight
        let rw = min(width, ScopeAnalyzer.rgbMaxWidth), rh = ScopeAnalyzer.rgbHeight
        var small = [UInt16]()
        var rgbR = [UInt16](), rgbG = [UInt16](), rgbB = [UInt16]()
        if waveform {
            small = [UInt16](repeating: 0, count: sw * sh)
            rgbR = [UInt16](repeating: 0, count: rw * rh)
            rgbG = rgbR; rgbB = rgbR
        }
        var peak = 0

        pixels.withUnsafeBufferPointer { buf in
            let p = buf.baseAddress!
            let rOffset = bgra ? 2 : 0
            let bOffset = bgra ? 0 : 2
            for y in 0..<height {
                let row = y * bytesPerRow
                for x in 0..<width {
                    let i = row + x * 4
                    let r = Int(p[i + rOffset])
                    let g = Int(p[i + 1])
                    let b = Int(p[i + bOffset])
                    // Rec.709 luma in 8-bit code value, rounded so white lands on 255.
                    let luma = (54 * r + 183 * g + 19 * b + 128) >> 8
                    if histogram {
                        out.histogramBins[luma] += 1
                        out.redBins[r] += 1
                        out.greenBins[g] += 1
                        out.blueBins[b] += 1
                        if out.histogramBins[luma] > peak { peak = out.histogramBins[luma] }
                    }
                    if waveform {
                        // Small tile: one column per 192-grid column, one row per 64-grid level.
                        let sc = x * sw / width
                        let sl = (255 - luma) * sh / 256
                        small[sl * sw + sc] &+= 1
                        // Enlarged RGB: display-resolution raster, 256 code levels down the rows
                        // (row 0 = code 255, the top of the plot).
                        let rc = x * rw / width
                        rgbR[(255 - r) * rh / 256 * rw + rc] &+= 1
                        rgbG[(255 - g) * rh / 256 * rw + rc] &+= 1
                        rgbB[(255 - b) * rh / 256 * rw + rc] &+= 1
                    }
                }
            }
        }
        out.histogramPeak = peak
        out.hasHistogram = histogram && peak > 0
        out.hasRGBHistogram = out.hasHistogram
        out.hasWaveform = waveform
        if waveform {
            // Additive coverage: one sample paints `single` of the colour; overlapping samples
            // accumulate 1 − (1 − single)^n. The small tile folds more samples per cell, so its
            // per-sample weight is lower and it saturates the same way.
            // The full-resolution frame has far more samples than the old 192 × 108 grid;
            // scale each sample's weight by that ratio so a folded cell reaches the same
            // #80F5D0 coverage the dot cloud showed. With scale normalising the count, one
            // old-grid-equivalent sample paints ~0.75 of the tint, i.e. a solid trace core.
            let densityScale = Double(sw * 108) / Double(max(1, width * height))
            out.waveformImage = ScopeAnalyzer.coverageImage(width: sw, height: sh, maps: [small],
                                                           singles: [0.75], colors: [(0x80, 0xF5, 0xD0)],
                                                           scale: densityScale)
            out.waveformRGBImage = ScopeAnalyzer.coverageImage(width: rw, height: rh,
                                                              maps: [rgbR, rgbG, rgbB],
                                                              singles: [0.50, 0.50, 0.50],
                                                              colors: [(255, 64, 54), (70, 240, 110), (72, 148, 255)])
        }
        return out
    }

    /// Paints count maps in `[map][row * width + column]` (row 0 is the top of the picture) into
    /// a transparent-premultiplied RGBA trace image: each map contributes its colour with
    /// coverage `1 − (1 − single)^n`, and overlapping R/G/B samples add. Untouched pixels keep
    /// alpha 0, so the trace composites over the native glass and live picture with no black
    /// rectangle. Views draw it normally (not with a black backing image).
    private static func coverageImage(width: Int, height: Int, maps: [[UInt16]], singles: [Double],
                                      colors: [(Int, Int, Int)], scale: Double = 1) -> CGImage? {
        let count = width * height
        guard count > 0, maps.count == colors.count else { return nil }
        var out = [UInt8](repeating: 0, count: count * 4)
        // Precompute coverage per sample count; a count above the table is already opaque.
        let limit = 256
        var tables = [[Double]]()
        for single in singles {
            var t = [Double](repeating: 1, count: limit)
            t[0] = 0
            for n in 1..<limit { t[n] = 1 - pow(1 - single, Double(n) * scale) }
            tables.append(t)
        }
        for m in 0..<maps.count {
            let table = tables[m]
            let color = colors[m]
            let map = maps[m]
            for i in 0..<count {
                let n = Int(map[i])
                if n == 0 { continue }
                let a = table[min(n, limit - 1)]
                let o = i * 4
                // Additive coverage with a transparent base. Premultiplied RGBA: the colour
                // carries `a` in its alpha, and alpha accumulates 1 − (1 − a_old)(1 − a).
                // Premultiplied RGBA, "over" accumulation for the coverage alpha, and the
                // reference's additive colour (R/G/B accumulate so their overlap mixes toward
                // cyan / yellow / white). Each channel is clamped to the final alpha because
                // valid premultiplied RGBA requires component ≤ alpha.
                let oldA = Double(out[o + 3]) / 255
                let newA = oldA + a - oldA * a
                let alphaByte = min(255, newA * 255 + 0.5)
                out[o] = UInt8(min(Double(alphaByte), Double(out[o]) + Double(color.0) * a + 0.5))
                out[o + 1] = UInt8(min(Double(alphaByte), Double(out[o + 1]) + Double(color.1) * a + 0.5))
                out[o + 2] = UInt8(min(Double(alphaByte), Double(out[o + 2]) + Double(color.2) * a + 0.5))
                out[o + 3] = UInt8(alphaByte)
            }
        }
        guard let space = CGColorSpace(name: CGColorSpace.sRGB),
              let provider = CGDataProvider(data: Data(out) as CFData),
              let image = CGImage(width: width, height: height, bitsPerComponent: 8, bitsPerPixel: 32,
                                  bytesPerRow: width * 4, space: space,
                                  bitmapInfo: CGBitmapInfo(rawValue: CGImageAlphaInfo.premultipliedLast.rawValue),
                                  provider: provider, decode: nil, shouldInterpolate: true,
                                  intent: .defaultIntent) else { return nil }
        return image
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
        /// iPad monitor canvas: 1 = scale the frame to FILL the preview area (crop the long
        /// edge — no letterbox bands), 0 = aspect-fit with black bars (iPhone). Photo export
        /// always uses 0.
        public var aspectFill = false
        public init() {}

        public static func == (a: Effects, b: Effects) -> Bool {
            guard a.strength == b.strength, a.split == b.split, a.splitPos == b.splitPos, a.mirror == b.mirror,
                  a.zebra == b.zebra, a.zebraDirection == b.zebraDirection, a.peaking == b.peaking,
                  a.peakingColor == b.peakingColor, a.peakingStrength == b.peakingStrength,
                  a.falseColor == b.falseColor, a.aspectFill == b.aspectFill else { return false }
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
    /// Peaking detector passes (frame resolution): separable re-blur, then Roberts ratio mask.
    private let blurHPipeline: MTLComputePipelineState
    private let blurVPipeline: MTLComputePipelineState
    private var frameTexture: MTLTexture?
    /// Peaking detector textures: the horizontal blur plane and the final mask.
    private var blurHTex: MTLTexture?
    private var peakMaskTex: MTLTexture?
    private var peakMaskSize = CGSize.zero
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
              let p = try? device.makeComputePipelineState(function: fn),
              let bh = lib.makeFunction(name: "peakingBlurH"),
              let bv = lib.makeFunction(name: "peakingBlurV"),
              let ph = try? device.makeComputePipelineState(function: bh),
              let pv = try? device.makeComputePipelineState(function: bv) else { return nil }
        pipeline = p
        blurHPipeline = ph
        blurVPipeline = pv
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

    // MARK: - Focus peaking (OpenZCine detector)

    /// Frame-resolution one-channel textures used by the peaking detector: the horizontal blur
    /// plane and the final mask (allocated together for the current frame size).
    private func peakingMask(for frame: MTLTexture) -> MTLTexture {
        if let m = peakMaskTex, peakMaskSize.width == CGFloat(frame.width), peakMaskSize.height == CGFloat(frame.height) {
            return m
        }
        func make() -> MTLTexture? {
            let desc = MTLTextureDescriptor.texture2DDescriptor(pixelFormat: .r16Float, width: frame.width, height: frame.height, mipmapped: false)
            desc.usage = [.shaderRead, .shaderWrite]
            desc.storageMode = .private
            return device.makeTexture(descriptor: desc)
        }
        guard let h = make(), let mask = make() else { return peakMaskTex ?? frame }
        blurHTex = h
        peakMaskTex = mask
        peakMaskSize = CGSize(width: frame.width, height: frame.height)
        return mask
    }

    /// Runs the three detector passes: luma + horizontal blur (from the frame), then the
    /// vertical blur and squared-Roberts ratio into the mask.
    private func runPeaking(frame: MTLTexture, mask: MTLTexture, strength: Float) {
        guard let hTex = blurHTex,
              let cmd = queue.makeCommandBuffer() else { return }
        // Sensitivity 0…1 maps to OpenCineMonitorPeakingSensitivityScale: Low (50 %) 2.30/0.00522,
        // Med (85 %) 2.10/0.00174, High (100 %) 1.90/0.00058. Linear between anchors, geometric
        // step in the gate, matching the calibration.
        let pct = Double(max(0, min(1, strength))) * 100
        let ratio: Float
        let gate: Float
        if pct >= 85 {
            let t = (pct - 85) / 15
            ratio = Float(2.10 + (1.90 - 2.10) * t)
            gate = Float(0.00174 * pow(0.00058 / 0.00174, t))
        } else if pct >= 50 {
            let t = (pct - 50) / 35
            ratio = Float(2.30 + (2.10 - 2.30) * t)
            gate = Float(0.00522 * pow(0.00174 / 0.00522, t))
        } else {
            let t = pct / 50
            ratio = Float(2.59 + (2.30 - 2.59) * t)
            gate = Float(0.025 * pow(0.00522 / 0.025, t))
        }
        var params = PeakingParams(ratioThreshold: ratio, noiseGate: gate)
        let tw = 16, th = 16
        func groups(_ w: Int, _ h: Int) -> MTLSize {
            MTLSize(width: (w + tw - 1) / tw, height: (h + th - 1) / th, depth: 1)
        }
        let threads = MTLSize(width: tw, height: th, depth: 1)
        if let e = cmd.makeComputeCommandEncoder() {
            e.setComputePipelineState(blurHPipeline)
            e.setTexture(frame, index: 0)
            e.setTexture(hTex, index: 1)
            e.dispatchThreadgroups(groups(frame.width, frame.height), threadsPerThreadgroup: threads)
            e.endEncoding()
        }
        if let e = cmd.makeComputeCommandEncoder() {
            e.setComputePipelineState(blurVPipeline)
            e.setTexture(hTex, index: 0)
            e.setTexture(frame, index: 1)
            e.setTexture(mask, index: 2)
            e.setBytes(&params, length: MemoryLayout<PeakingParams>.stride, index: 0)
            e.dispatchThreadgroups(groups(frame.width, frame.height), threadsPerThreadgroup: threads)
            e.endEncoding()
        }
        cmd.commit()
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
        // Peaking mask: computed from the frame at its own resolution before the composite, so
        // the detector works on real frame pixels (as OpenZCine does) rather than on
        // bilinear-upsampled drawable pixels.
        if fx.peaking {
            runPeaking(frame: frame, mask: peakingMask(for: frame), strength: fx.peakingStrength)
        }
        enc.setComputePipelineState(pipeline)
        enc.setTexture(frame, index: 0)
        enc.setTexture(atlas, index: 1)
        enc.setTexture(out, index: 2)
        enc.setTexture(peakingMask(for: frame), index: 3)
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
                         domainMax: SIMD3(fx.lut?.maximum ?? [1, 1, 1]),
                         aspectFill: fx.aspectFill ? 1 : 0)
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

/// Swift mirror of `PeakingParams` in MonitorEffects.metal.
struct PeakingParams {
    var ratioThreshold: Float
    var noiseGate: Float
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
    var aspectFill: Float
}

/// Full-resolution photo grading. It uses the SAME compute kernel and padded 3-D atlas as the
/// live preview, with one crucial difference: the output texture is the decoded photo's exact
/// size (no screen/letterbox scaling), and all optional overlays stay off. A preview screenshot
/// must never masquerade as the processed RAW; only decoded sensor pixels enter this function.
extension MonitorRenderer {
    static func render(cgImage image: CGImage, lut: CubeLut, strength: Float) -> CGImage? {
        guard let device = MonitorRenderer.device, let queue = device.makeCommandQueue(),
              let bundle = Bundle.main.url(forResource: "MonitorEffects", withExtension: "metal"),
              let source = try? String(contentsOf: bundle, encoding: .utf8),
              let library = try? device.makeLibrary(source: source, options: nil),
              let fn = library.makeFunction(name: "monitorEffectsKernel"),
              let pipeline = try? device.makeComputePipelineState(function: fn)
        else { return nil }
        let w = image.width, h = image.height
        guard w > 0, h > 0, w <= 20000, h <= 20000, w * h <= 200_000_000,
              let pixels = cgImage(sRGB: image, width: w, height: h) else { return nil }
        let frameDesc = MTLTextureDescriptor.texture2DDescriptor(pixelFormat: .rgba8Unorm, width: w, height: h, mipmapped: false)
        frameDesc.usage = [.shaderRead]
        guard let frame = device.makeTexture(descriptor: frameDesc),
              let padded = makePhotoAtlas(device: device, lut: lut),
              let result = device.makeTexture(descriptor: frameDesc) else { return nil }
        pixels.withUnsafeBytes { raw in
            guard let base = raw.baseAddress else { return }
            frame.replace(region: MTLRegionMake2D(0, 0, w, h), mipmapLevel: 0,
                          withBytes: base, bytesPerRow: w * 4)
        }
        guard let cmd = queue.makeCommandBuffer(), let encoder = cmd.makeComputeCommandEncoder(),
              let peak = device.makeTexture(descriptor: {
                  let d = MTLTextureDescriptor.texture2DDescriptor(pixelFormat: .r16Float, width: 1, height: 1, mipmapped: false)
                  d.usage = [.shaderRead]
                  return d
              }()) else { return nil }
        encoder.setComputePipelineState(pipeline)
        encoder.setTexture(frame, index: 0)
        encoder.setTexture(padded, index: 1)
        encoder.setTexture(result, index: 2)
        encoder.setTexture(peak, index: 3)
        var u = Uniforms(size: Float(lut.size), stride: Float(lut.paddedStride),
                         columns: Float(lut.columns), lutStrength: min(1, max(0, strength)),
                         splitMode: 0, splitPos: 0, frameWidth: Float(w), zebra: 0, zebraDirection: 0,
                         peaking: 0, peakingStrength: 0, falseColor: 0,
                         peakingColor: SIMD3<Float>(1, 0.18, 0.15),
                         domainMin: SIMD3(lut.minimum), domainMax: SIMD3(lut.maximum),
                         aspectFill: 0) // full-size photo export: never crop
        encoder.setBytes(&u, length: MemoryLayout<Uniforms>.stride, index: 0)
        let tw = max(1, pipeline.threadExecutionWidth)
        let th = max(1, min(tw, pipeline.maxTotalThreadsPerThreadgroup / tw))
        encoder.dispatchThreadgroups(MTLSize(width: (w + tw - 1) / tw, height: (h + th - 1) / th, depth: 1),
                                      threadsPerThreadgroup: MTLSize(width: tw, height: th, depth: 1))
        encoder.endEncoding()
        cmd.commit()
        cmd.waitUntilCompleted()
        guard cmd.status == .completed else { return nil }
        var out = [UInt8](repeating: 0, count: w * h * 4)
        result.getBytes(&out, bytesPerRow: w * 4, from: MTLRegionMake2D(0, 0, w, h), mipmapLevel: 0)
        guard let provider = CGDataProvider(data: Data(out) as CFData) else { return nil }
        return CGImage(width: w, height: h, bitsPerComponent: 8, bitsPerPixel: 32,
                       bytesPerRow: w * 4, space: CGColorSpace(name: CGColorSpace.sRGB)!,
                       bitmapInfo: CGBitmapInfo(rawValue: CGImageAlphaInfo.noneSkipLast.rawValue),
                       provider: provider, decode: nil, shouldInterpolate: false, intent: .defaultIntent)
    }

    private static func cgImage(sRGB image: CGImage, width w: Int, height h: Int) -> [UInt8]? {
        var px = [UInt8](repeating: 0, count: w * h * 4)
        guard let ctx = CGContext(data: &px, width: w, height: h, bitsPerComponent: 8, bytesPerRow: w * 4,
                                  space: CGColorSpace(name: CGColorSpace.sRGB)!,
                                  bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue) else { return nil }
        ctx.interpolationQuality = .none
        ctx.draw(image, in: CGRect(x: 0, y: 0, width: w, height: h))
        return px
    }

    private static func makePhotoAtlas(device: MTLDevice, lut: CubeLut) -> MTLTexture? {
        let w = lut.paddedWidth, h = lut.paddedHeight
        let desc = MTLTextureDescriptor.texture2DDescriptor(pixelFormat: .rgba8Unorm, width: w, height: h, mipmapped: false)
        desc.usage = [.shaderRead]
        guard let tex = device.makeTexture(descriptor: desc) else { return nil }
        let argb = lut.paddedPixels()
        var rgba = [UInt8](repeating: 255, count: argb.count * 4)
        for (i, p) in argb.enumerated() {
            rgba[i * 4] = UInt8((p >> 16) & 0xFF)
            rgba[i * 4 + 1] = UInt8((p >> 8) & 0xFF)
            rgba[i * 4 + 2] = UInt8(p & 0xFF)
        }
        tex.replace(region: MTLRegionMake2D(0, 0, w, h), mipmapLevel: 0, withBytes: rgba, bytesPerRow: w * 4)
        return tex
    }
}
