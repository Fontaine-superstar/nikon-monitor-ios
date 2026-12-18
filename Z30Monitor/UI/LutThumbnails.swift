import Foundation
import SwiftUI
import CoreGraphics
import ImageIO

/// Renders small LUT-mapped previews of the standby photo for the horizontal preset picker.
///
/// Each built-in preset is applied at full strength to a downscaled copy of `monitor_standby.jpg`.
/// Work runs on a utility queue; results are published on main as they finish and cached both in
/// memory and on disk (`Caches/LUTThumbs`) so the carousel fills progressively on first use and
/// appears instantly on later launches.
final class LutThumbnailStore: ObservableObject {
    static let shared = LutThumbnailStore()
    /// Key used for the untouched "原画（关闭）" card.
    static let originalKey = "original"

    /// preset id (or `originalKey`) → mapped preview image.
    @Published private(set) var thumbs: [String: CGImage] = [:]

    private let queue = DispatchQueue(label: "dev.local.z30monitor.lutthumbs", qos: .utility)
    private let lock = NSLock()
    private var started = false
    private let cacheDir: URL
    /// Longest edge of the rendered preview; 300 px keeps a 132×88 pt card crisp on 3× screens.
    private let maxPixel = 300
    /// Bump when the preview image or rendering changes to invalidate the disk cache.
    private let cacheVersion = "v1"

    private init() {
        cacheDir = FileManager.default.urls(for: .cachesDirectory, in: .userDomainMask)[0]
            .appendingPathComponent("LUTThumbs", isDirectory: true)
        try? FileManager.default.createDirectory(at: cacheDir, withIntermediateDirectories: true)
    }

    /// Kicks off background generation for the original photo and every built-in preset.
    func warmUp() {
        lock.lock()
        let already = started
        started = true
        lock.unlock()
        if already { return }
        queue.async { [weak self] in self?.generateAll() }
    }

    private func publish(_ id: String, _ image: CGImage) {
        DispatchQueue.main.async { self.thumbs[id] = image }
    }

    // MARK: - Generation (utility queue)

    private func generateAll() {
        guard let base = LutThumbnailStore.baseImage(maxPixel: maxPixel),
              let basePixels = LutThumbnailStore.rgba(of: base) else { return }
        // 原画 and「无」(the mathematical identity LUT) use the untouched base image.
        publish(LutThumbnailStore.originalKey, base)
        publish(LutPreset.identityID, base)

        for preset in LutPreset.all {
            autoreleasepool {
                if let cached = loadCached(preset.id) {
                    publish(preset.id, cached)
                    return
                }
                guard let lut = loadLut(preset.asset) else { return }
                var mapped = basePixels
                lut.applyToRGBA8(&mapped, strength: 1)
                guard let img = LutThumbnailStore.image(from: mapped, width: base.width, height: base.height) else { return }
                saveCached(img, id: preset.id)
                publish(preset.id, img)
            }
        }
    }

    private func loadLut(_ asset: String) -> CubeLut? {
        let name = (asset as NSString).lastPathComponent
        let base = (name as NSString).deletingPathExtension
        let ext = (name as NSString).pathExtension
        guard let url = Bundle.main.url(forResource: base, withExtension: ext),
              let text = try? String(contentsOf: url, encoding: .utf8) else { return nil }
        return try? CubeLut.read(text)
    }

    // MARK: - Disk cache

    private func cacheURL(_ id: String) -> URL {
        let safe = id.replacingOccurrences(of: ":", with: "_").replacingOccurrences(of: "/", with: "_")
        return cacheDir.appendingPathComponent("\(cacheVersion)-\(safe).jpg")
    }

    private func loadCached(_ id: String) -> CGImage? {
        let url = cacheURL(id)
        guard let src = CGImageSourceCreateWithURL(url as CFURL, nil) else { return nil }
        return CGImageSourceCreateImageAtIndex(src, 0, nil)
    }

    private func saveCached(_ image: CGImage, id: String) {
        let url = cacheURL(id)
        guard let dest = CGImageDestinationCreateWithURL(url as CFURL, "public.jpeg" as CFString, 1, nil) else { return }
        CGImageDestinationAddImage(dest, image, [kCGImageDestinationLossyCompressionQuality: 0.85] as CFDictionary)
        CGImageDestinationFinalize(dest)
    }

    // MARK: - Image helpers (pure CoreGraphics, safe off-main)

    private static func baseImage(maxPixel: Int) -> CGImage? {
        guard let url = Bundle.main.url(forResource: "monitor_standby", withExtension: "jpg"),
              let src = CGImageSourceCreateWithURL(url as CFURL, nil) else { return nil }
        let opts: [CFString: Any] = [
            kCGImageSourceCreateThumbnailFromImageAlways: true,
            kCGImageSourceThumbnailMaxPixelSize: maxPixel,
            kCGImageSourceCreateThumbnailWithTransform: true,
        ]
        return CGImageSourceCreateThumbnailAtIndex(src, 0, opts as CFDictionary)
    }

    private static func rgba(of image: CGImage) -> [UInt8]? {
        let w = image.width, h = image.height
        var pixels = [UInt8](repeating: 0, count: w * h * 4)
        guard let ctx = CGContext(data: &pixels, width: w, height: h, bitsPerComponent: 8, bytesPerRow: w * 4,
                                  space: CGColorSpace(name: CGColorSpace.sRGB)!,
                                  bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue) else { return nil }
        ctx.interpolationQuality = .high
        ctx.draw(image, in: CGRect(x: 0, y: 0, width: w, height: h))
        return pixels
    }

    private static func image(from pixels: [UInt8], width: Int, height: Int) -> CGImage? {
        var px = pixels
        guard let ctx = CGContext(data: &px, width: width, height: height, bitsPerComponent: 8, bytesPerRow: width * 4,
                                  space: CGColorSpace(name: CGColorSpace.sRGB)!,
                                  bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue) else { return nil }
        return ctx.makeImage()
    }
}
