import Foundation

public enum PhotoCaptureError: Error, LocalizedError, Equatable {
    case busy
    case notConnected
    case notPhotoMode
    case captureSetupFailed
    case qualityUnavailable
    case singleDriveUnavailable
    case releaseTimedOut
    case noNewRaw
    case rawTransferInvalid
    case rawDecodeFailed
    case lutFailed
    case exportFailed
    case photosDenied
    case photoSaveFailed
    public var errorDescription: String? {
        switch self {
        case .busy: return "上一项相机操作尚未完成"
        case .notConnected: return "相机未连接"
        case .notPhotoMode: return "当前为视频模式"
        case .captureSetupFailed: return "无法准备单张 RAW 拍摄"
        case .qualityUnavailable: return "机身当前不允许切换 RAW 画质"
        case .singleDriveUnavailable: return "机身当前不允许切换单张拍摄"
        case .releaseTimedOut: return "等待相机完成快门超时"
        case .noNewRaw: return "未发现新拍摄的 RAW 文件"
        case .rawTransferInvalid: return "RAW 文件下载不完整"
        case .rawDecodeFailed: return "这台 iPhone 无法解码该 RAW"
        case .lutFailed: return "当前 LUT 处理失败"
        case .exportFailed: return "JPEG 编码失败"
        case .photosDenied: return "无法保存到相册，请允许添加照片权限"
        case .photoSaveFailed: return "无法保存 JPEG 到相册，请检查照片写入权限"
        }
    }
}

/// One tap = one RAW exposure, not a continuous release. A saved RAW is never exported as a
/// disguised preview JPEG: a real decoded NEF is required before LUT grading.
public enum PhotoExportPolicy {
    /// Output name: original camera stem plus an explicit LUT suffix, extension always .jpg.
    /// The camera's RAW remains on its card under the original name; photos are added, not replaced.
    public static func exportName(rawName: String) -> String {
        let base = (rawName as NSString).deletingPathExtension
        let clean = base.replacingOccurrences(of: "/", with: "_").replacingOccurrences(of: "\\", with: "_")
        return (clean.isEmpty ? "Nikon" : clean) + "_LUT.jpg"
    }
    /// Trigger only when a complete RAW descriptor is present and is a real Nikon raw suffix.
    public static func isRawObject(_ info: Ptp.ObjectInfo) -> Bool {
        let lower = info.name.lowercased()
        return !info.isVideo && info.size > 0 && (lower.hasSuffix(".nef") || lower.hasSuffix(".nrw"))
    }
    /// New object handles, not already present before the release. Keeps card order newest-first.
    public static func newObjects(before: Set<UInt32>, after: [UInt32]) -> [UInt32] {
        after.reversed().filter { !before.contains($0) }
    }
    /// A new object may be announced slightly before its size/mime data is committed. Callers
    /// retry descriptor reads until the file is stable, then require the complete byte count.
    public static func transferIsComplete(expected: Int64, received: Int) -> Bool {
        expected > 0 && Int64(received) == expected
    }
    /// StillCaptureMode 0x5013 Single. A remote capture in CH/CH+ may produce multiple frames
    /// or latch; one-tap export therefore requires a body-advertised writable Single mode.
    public static func singleRelease(descriptor: Ptp.Property) -> Int64? {
        guard descriptor.writable, descriptor.selectableValues().contains(1) else { return nil }
        return 1
    }
    /// RAW-only CompressionSetting 0x5004 is 7 (OpenCine compressionSetting, raw → label).
    /// RAW+JPEG is not sufficient because the JPEG might not be the camera-requested RAW.
    public static func rawQuality(descriptor: Ptp.Property) -> Int64? {
        guard descriptor.writable, descriptor.selectableValues().contains(7) else { return nil }
        return 7
    }
    /// Monitor split is a comparison overlay, not a permanent photo crop: a photo is graded
    /// across the whole frame at the chosen strength. “无” / strength 0 exports ungraded.
    public static func appliesLut(entryID: String?, strength: Int, enabled: Bool = true) -> Bool {
        guard enabled, strength > 0, let entryID else { return false }
        return entryID != "builtin:identity"
    }
}

/// Working status for the photo shutter. On-screen rendering is driven by this state only, so
/// the filmstrip/touch UI remains responsive and a failed stage always tells the operator which
/// one failed. "RAW is on the card; JPEG was not saved" is intentionally a failure, not a false save.
public enum PhotoExportStage: Equatable {
    case idle, preparing, releasing, waitingFile, downloading(retries: Int), decoding, applyingLut, saving, saved, failed(String)
    public var active: Bool {
        switch self { case .preparing, .releasing, .waitingFile, .downloading, .decoding, .applyingLut, .saving: return true; default: return false }
    }
    public var title: String {
        switch self {
        case .idle: return ""
        case .preparing: return "正在切换 RAW 质量"
        case .releasing: return "正在拍摄 RAW"
        case .waitingFile: return "等待 RAW 写入存储卡"
        case .downloading(let retries): return retries == 0 ? "正在下载 RAW" : "正在下载 RAW · 重试 \(retries)"
        case .decoding: return "正在解码 RAW"
        case .applyingLut: return "正在应用当前 LUT"
        case .saving: return "正在导出 JPEG 并保存"
        case .saved: return "JPEG 已保存到相册"
        case .failed(let reason): return reason
        }
    }
}
