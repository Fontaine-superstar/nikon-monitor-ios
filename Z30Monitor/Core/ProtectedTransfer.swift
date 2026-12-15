import Foundation

/// Tracks protection transitions within one USB playback session.
/// Ported from the Java `ProtectedTransfer`: builds an index first, then only receives objects
/// whose protection flag flips from unprotected → protected; deduplicates within the session.
public final class ProtectedTransfer {
    static let rescanMs: Int64 = 7000
    static let readsPerStep = 8

    public typealias Receiver = (Ptp.ObjectInfo) throws -> Void
    public typealias Status = (String) -> Void

    private let camera: NikonCamera
    private let receiver: Receiver
    private let status: Status
    private var observed = [UInt32: Ptp.ObjectInfo]()
    private var saved = Set<UInt32>()
    private var changes = [UInt32]()
    private var changeSet = Set<UInt32>()
    private var scan = [UInt32]()
    private var indexing = true
    private var nextScan: Int64 = 0
    private var total = 0, received = 0, failed = 0

    public init(_ camera: NikonCamera, _ receiver: @escaping Receiver, _ status: @escaping Status) {
        self.camera = camera
        self.receiver = receiver
        self.status = status
    }

    public func onEvent(_ event: UInt16, _ handle: UInt32) {
        if handle == 0 || handle == 0xFFFFFFFF {
            nextScan = 0
        } else if event == Ptp.OBJECT_REMOVED {
            observed.removeValue(forKey: handle)
            saved.remove(handle)
            if let i = changes.firstIndex(of: handle) { changes.remove(at: i) }
            changeSet.remove(handle)
        } else if !changeSet.contains(handle) {
            changeSet.insert(handle)
            changes.append(handle)
        }
    }

    public func step(now: Int64) throws {
        if scan.isEmpty && now >= nextScan {
            let handles = try camera.objectHandles()
            observed = observed.filter { handles.contains($0.key) }
            saved = saved.intersection(handles)
            scan = handles
            total = handles.count
            nextScan = now + ProtectedTransfer.rescanMs
            if indexing { status("正在建立保护索引（共 \(total) 项）…") }
        }
        // Give known changes priority after indexing, and always make forward progress on the scan.
        if !indexing && !changes.isEmpty {
            let handle = changes.removeFirst()
            changeSet.remove(handle)
            try inspect(handle)
        }
        let wasScanning = !scan.isEmpty
        for _ in 0..<ProtectedTransfer.readsPerStep where !scan.isEmpty {
            try inspect(scan.removeFirst())
        }
        if wasScanning && scan.isEmpty && nextScan != 0 { nextScan = now + ProtectedTransfer.rescanMs }
        if indexing && scan.isEmpty {
            indexing = false
            status("正在监听保护操作。在机身回放中选照片或视频，按 A（保护）键。")
        }
    }

    private func inspect(_ handle: UInt32) throws {
        guard let media = try camera.objectInfo(handle), media.mimeType != nil else {
            observed.removeValue(forKey: handle)
            saved.remove(handle)
            return
        }
        var previous = observed.updateValue(media, forKey: handle)
        if previous != nil && !ProtectedTransfer.sameObject(previous!, media) {
            previous = nil
            saved.remove(handle)
        }
        if indexing || media.protection != 1 || (previous != nil && previous!.protection == 1) || saved.contains(handle) { return }
        status("正在接收 \(media.name)…")
        do {
            try receiver(media)
            saved.insert(handle)
            received += 1
            status("已保存 \(media.name) · 已接收 \(received) · 失败 \(failed)")
        } catch {
            if camera.session.isClosed { throw error }
            failed += 1
            status("\(media.name) 保存失败 · \(ProtectedTransfer.describe(error))。取消保护后再保护可重试。")
        }
    }

    private static func describe(_ error: Error) -> String {
        if let f = error as? PtpSession.Failure { return PtpSession.message(f) }
        return (error as? LocalizedError)?.errorDescription ?? error.localizedDescription
    }

    private static func sameObject(_ a: Ptp.ObjectInfo, _ b: Ptp.ObjectInfo) -> Bool {
        a.storageId == b.storageId && a.format == b.format && a.size == b.size
            && a.name == b.name && a.capturedAt == b.capturedAt
    }
}
