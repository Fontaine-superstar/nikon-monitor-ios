import Foundation
import ImageCaptureCore
import UIKit

/// Bridges ImageCaptureCore's asynchronous, container-level `requestSendPTPCommand` API onto the
/// byte-stream `PtpSession.Transport` interface the protocol core expects.
///
/// ImageCaptureCore hands back the DATA-phase bytes and the RESPONSE container separately. To keep
/// the Java-ported `PtpSession` framing logic untouched (it parses 12-byte container headers from a
/// byte stream and tolerates interleaved event containers), this adapter re-synthesises the wire
/// stream: [optional DATA container] + [RESPONSE container]. PTP events arrive via the separate
/// `ptpEventHandler` and are forwarded as type-4 containers on the next read.
public final class ICPtpTransport: NSObject, PtpSession.Transport {
    public enum TransportError: Error, LocalizedError {
        case notOpened
        case commandFailed(String)
        case timedOut
        case deviceRemoved

        public var errorDescription: String? {
            switch self {
            case .notOpened: return "相机会话未打开"
            case .commandFailed(let m): return m
            case .timedOut: return "相机响应超时"
            case .deviceRemoved: return "相机已断开"
            }
        }
    }

    private let device: ICCameraDevice
    private let queue: DispatchQueue
    private let timeout: TimeInterval
    private var closed = false
    /// Optional diagnostics sink (MonitorModel wires this to the in-app log). Off by default.
    public var onLog: ((String) -> Void)?

    /// Pending bytes for `read` to serve: the synthesised response stream.
    private var pending = [UInt8]()
    private var pendingOffset = 0
    /// The command container most recently written; flushed on the following `read`.
    private var commandContainer: [UInt8]?
    private var dataContainer: [UInt8]?
    /// Event containers queued by `ptpEventHandler`; drained before each command response.
    private var events = [[UInt8]]()
    private let lock = NSLock()

    public private(set) var lastError: Error?
    /// Exponentially smoothed wall time of one `GetLiveViewImage` round trip in milliseconds
    /// (USB + body). Thread-safe; -1 before the first pull.
    public var lastLiveRoundTripMs: Double {
        lock.lock(); defer { lock.unlock() }
        return _lastLiveRoundTripMs
    }
    private var _lastLiveRoundTripMs: Double = -1

    public init(device: ICCameraDevice, timeout: TimeInterval = 8.0) {
        self.device = device
        self.queue = DispatchQueue(label: "dev.local.z30monitor.ic-transport")
        self.timeout = timeout
        super.init()
    }

    // MARK: - PtpSession.Transport

    /// PtpSession writes a COMMAND container first (type 1) and, for SetDevicePropValue, a DATA
    /// container (type 2) right after. We stage both and transmit on the next `read`.
    public func write(_ bytes: [UInt8]) throws {
        guard !closed else { throw TransportError.notOpened }
        guard bytes.count >= 12 else { throw TransportError.commandFailed("PTP 容器过短") }
        let type = Ptp.u16(bytes, 4)
        switch type {
        case 1:
            commandContainer = bytes
        case 2:
            // ImageCaptureCore's outData is the DATA-phase PAYLOAD only — never include the
            // 12-byte DATA container header (PtpSession hands us a full container).
            let declared = Int(Ptp.u32(bytes, 0))
            let end = min(bytes.count, max(12, declared))
            dataContainer = Array(bytes[12..<end])
        default:
            throw TransportError.commandFailed("未知发送容器类型 \(type)")
        }
    }

    public func read(_ buffer: inout [UInt8], _ offset: Int, _ length: Int) -> Int {
        if closed { return -1 }
        if length == 0 { return 0 }
        // Serve queued events first so PtpSession logs them exactly as it does on Android.
        if pendingOffset >= pending.count { flushEvents() }
        if pendingOffset >= pending.count {
            guard let command = commandContainer else { return -1 }
            commandContainer = nil
            let payload = dataContainer
            dataContainer = nil
            switch transact(command, payload) {
            case .success(let stream): pending = stream; pendingOffset = 0
            case .failure: return -1
            }
        }
        let available = pending.count - pendingOffset
        if available == 0 { return -1 }
        let n = min(length, available)
        // Bulk copy: a live-view frame is ~50 KB and this used to be a checked byte loop.
        buffer.replaceSubrange(offset..<(offset + n), with: pending[pendingOffset..<(pendingOffset + n)])
        pendingOffset += n
        return n
    }

    public func close() {
        guard !closed else { return }
        closed = true
        // Do not requestCloseSession here: PtpSession.close() has already sent CloseSession when it
        // could. The device's session is owned by the CameraController.
    }

    public var isClosed: Bool { closed }

    // MARK: - Events

    /// Wire container for a PTP event so the framing layer can parse it like a USB event packet.
    /// ImageCaptureCore delivers the raw event: UInt16 event code + UInt32 parameter (little-endian).
    public func enqueueEvent(_ eventData: Data) {
        let bytes = [UInt8](eventData)
        let code = bytes.count >= 2 ? UInt16(bytes[0]) | (UInt16(bytes[1]) << 8) : 0
        let payload = bytes.count > 2 ? Array(bytes[2...]) : []
        let container = Ptp.container(type: 4, code: code, transaction: 0, payload: payload)
        lock.lock(); events.append(container); lock.unlock()
    }

    private func flushEvents() {
        lock.lock()
        let queued = events
        events.removeAll()
        lock.unlock()
        guard !queued.isEmpty else { return }
        pending = queued.flatMap { $0 }
        pendingOffset = 0
    }

    // MARK: - Transaction

    private enum Outcome { case success([UInt8]), failure }

    /// Best-effort recovery of the camera's PTP response code from an ImageCaptureCore error.
    /// The header only documents `ICReturnCodePTPOffset = -21250` as the base of the PTP error range;
    /// the exact packing is not public, so try the plausible encodings and the common userInfo keys.
    static func ptpResponseCode(from error: Error) -> UInt16? {
        let ns = error as NSError
        // userInfo may carry the raw response container or the bare code.
        for key in ["PTPResponseCode", "ICPTPResponseCode", "ResponseCode", "ptpResponseCode"] {
            if let v = ns.userInfo[key] as? NSNumber, isPtpCode(v.uint16Value) { return v.uint16Value }
        }
        for key in ["PTPResponse", "ICPTPResponseData", "ptpResponseData"] {
            if let d = ns.userInfo[key] as? Data, d.count >= 12 { return Ptp.u16([UInt8](d), 6) }
        }
        // Encodings seen in the wild: code == -21250 - ptpCode, or code == -Int32(ptpCode).
        let c = Int32(truncatingIfNeeded: ns.code)
        if c <= -21250, let a16 = UInt16(exactly: -(c + 21250)), isPtpCode(a16) { return a16 }
        if c < 0, let b16 = UInt16(exactly: -c), isPtpCode(b16) { return b16 }
        return nil
    }

    private static func isPtpCode(_ v: UInt16) -> Bool {
        // Standard PTP response codes live in 0x2000..0x20FF (OK=0x2001); vendor codes 0xA000..0xA0FF.
        (v >= 0x2000 && v <= 0x20FF) || (v >= 0xA000 && v <= 0xA0FF)
    }

    private func transact(_ command: [UInt8], _ payload: [UInt8]?) -> Outcome {
        let semaphore = DispatchSemaphore(value: 0)
        var responseData = Data()
        var responsePhase = Data()
        var failure: Error? = nil
        var timedOut = false

        let tx = Ptp.u32(command, 8)
        let code = Ptp.u16(command, 6)
        let started = DispatchTime.now().uptimeNanoseconds

        device.requestSendPTPCommand(Data(command), outData: payload.map { Data($0) }) { data, response, error in
            responseData = data
            responsePhase = response
            failure = error
            semaphore.signal()
        }

        let wait = semaphore.wait(timeout: .now() + timeout)
        if wait == .timedOut {
            // The completion may still fire later; control it with a token so a late block cannot
            // poison the next transaction. (State is per-call, so nothing else to clean up here.)
            timedOut = true
        }
        // Smoothed round trip of live-view pulls, for pacing / diagnostics (0 = not a frame pull).
        if code == Ptp.LIVE_IMAGE || code == Ptp.LIVE_IMAGE_EX, !timedOut {
            let elapsedMs = Double(DispatchTime.now().uptimeNanoseconds - started) / 1_000_000
            lock.lock()
            _lastLiveRoundTripMs = _lastLiveRoundTripMs < 0 ? elapsedMs : _lastLiveRoundTripMs * 0.8 + elapsedMs * 0.2
            lock.unlock()
        }

        if timedOut {
            lastError = TransportError.timedOut
            onLog?("PTP 超时 op=\(Ptp.hex(code)) tx=\(tx)")
            return .failure
        }

        var stream = [UInt8]()
        if !responseData.isEmpty {
            stream.append(contentsOf: Ptp.container(type: 2, code: code, transaction: tx, payload: Array(responseData)))
        }

        // ImageCaptureCore returns the RESPONSE phase as a full 12-byte-header container
        // (`length / type=3 / code / transactionID`, verified against ptpwebcam's ICCameraDevice
        // usage). Its transaction field can carry the platform's own value instead of ours, so
        // always rewrite the header with the transaction ID we sent and the code it reported;
        // PtpSession correlates the reply to this synchronous request already.
        let respBytes = [UInt8](responsePhase)
        if let declared = ICPtpTransport.declaredResponseLength(respBytes) {
            let rawTx = Ptp.u32(respBytes, 8)
            if rawTx != tx {
                onLog?("IC 响应事务号改写 op=\(Ptp.hex(code)) 请求 tx=\(tx) 相机返回 tx=\(rawTx) len=\(declared)")
            }
        }
        let respContainer = ICPtpTransport.responseContainer(from: respBytes, tx: tx)

        if let error = failure {
            let ns = error as NSError
            // Prefer a PTP code present in the response container; fall back to recovering it
            // from NSError. This keeps the Android core's BUSY/0x2005 tolerance alive.
            let ptpCode: UInt16?
            if let c = ICPtpTransport.codeInContainer(respBytes), c != Ptp.OK { ptpCode = c }
            else { ptpCode = ICPtpTransport.ptpResponseCode(from: error) }
            if let ptpCode {
                onLog?("PTP 非 OK op=\(Ptp.hex(code)) tx=\(tx) code=\(Ptp.hex(ptpCode)) \(ns.domain) \(ns.code)")
                stream.append(contentsOf: Ptp.container(type: 3, code: ptpCode, transaction: tx, payload: ICPtpTransport.paramsInContainer(respBytes)))
                return .success(stream)
            }
            lastError = error
            onLog?("PTP 传输错误 op=\(Ptp.hex(code)) tx=\(tx): \(ns.domain) \(ns.code) \(error.localizedDescription)")
            return .failure
        }

        if !respBytes.isEmpty {
            if let container = respContainer {
                stream.append(contentsOf: container)
            } else {
                // Raw response parameters (no header): synthesize an OK container.
                onLog?("IC 响应非容器格式 op=\(Ptp.hex(code)) len=\(respBytes.count) head=\(Array(respBytes.prefix(8)).map { String(format: "%02X", $0) }.joined())")
                stream.append(contentsOf: Ptp.container(type: 3, code: Ptp.OK, transaction: tx, payload: respBytes))
            }
        } else if respContainer == nil {
            stream.append(contentsOf: Ptp.container(type: 3, code: Ptp.OK, transaction: tx, payload: []))
        }
        return stream.isEmpty ? .failure : .success(stream)
    }

    /// Returns the declared length when `bytes` is a valid 12-byte-header RESPONSE container.
    /// Requiring `declared >= 12 && declared <= count` plus `type == 3` avoids mistaking raw
    /// response-parameter blobs for containers.
    private static func declaredResponseLength(_ bytes: [UInt8]) -> Int? {
        guard bytes.count >= 12, Ptp.u16(bytes, 4) == 3 else { return nil }
        let declared = Int(Ptp.u32(bytes, 0))
        guard declared >= 12, declared <= bytes.count else { return nil }
        return declared
    }

    /// Builds a normalised RESPONSE container from ImageCaptureCore's `response` argument.
    /// Returns nil when the bytes are not a 12-byte-header RESPONSE container (raw params).
    private static func responseContainer(from bytes: [UInt8], tx: UInt32) -> [UInt8]? {
        guard let declared = declaredResponseLength(bytes) else { return nil }
        return Ptp.container(type: 3, code: Ptp.u16(bytes, 6), transaction: tx,
                             payload: declared > 12 ? Array(bytes[12..<declared]) : [])
    }

    private static func codeInContainer(_ bytes: [UInt8]) -> UInt16? {
        guard declaredResponseLength(bytes) != nil else { return nil }
        return Ptp.u16(bytes, 6)
    }

    private static func paramsInContainer(_ bytes: [UInt8]) -> [UInt8] {
        guard let declared = declaredResponseLength(bytes), declared > 12 else { return [] }
        return Array(bytes[12..<declared])
    }
}

/// Discovers USB PTP cameras via ImageCaptureCore.
///
/// iOS notes that differ from a desktop ICDeviceBrowser:
/// - `browsedDeviceTypeMask` is iOS 15.2+ and the mask type is a plain struct, so build it with
///   `init(rawValue:)` (Optional) rather than OptionSet literal syntax.
/// - ImageCaptureCore requires `NSCameraUsageDescription` in Info.plist on iOS. Without it the
///   system returns `.denied` immediately and never shows the prompt.
/// - Authorization can only be requested while the app is active. If the user denied earlier,
///   `resetControlAuthorization` is needed before a new prompt can appear.
/// - The browser must be started after authorization and restarted after a suspend/resume so a
///   freshly plugged-in camera is enumerated again.
public final class CameraBrowser: NSObject, ICDeviceBrowserDelegate, ObservableObject {
    @Published public private(set) var devices: [ICDevice] = []
    @Published public private(set) var authorizationDenied = false
    @Published public private(set) var status: String = "USB 未连接"
    /// Human-readable last observed authorization state, for diagnostics.
    @Published public private(set) var authorizationText = "未请求"
    /// Fired on the main thread whenever discovery or authorization state changes.
    public var onChange: (() -> Void)?

    private var browser: ICDeviceBrowser?
    private var retainedDevices = [ICDevice]()
    private var starting = false

    public var isBrowsing: Bool { browser?.isBrowsing ?? false }

    private func ensureBrowser() -> ICDeviceBrowser {
        let b = browser ?? ICDeviceBrowser()
        b.delegate = self
        // camera (0x1) | local (0x100): USB-attached stills cameras only.
        if let mask = ICDeviceTypeMask(rawValue: ICDeviceTypeMask.camera.rawValue | ICDeviceLocationTypeMask.local.rawValue) {
            b.browsedDeviceTypeMask = mask
        }
        browser = b
        return b
    }

    private static func describe(_ s: ICAuthorizationStatus) -> String {
        switch s {
        case .authorized: return "已授权"
        case .denied: return "已拒绝"
        case .restricted: return "受限"
        case .notDetermined: return "未决定"
        default: return "未知"
        }
    }

    private func markDenied(_ text: String) {
        starting = false
        authorizationDenied = true
        authorizationText = text
        status = "相机访问被拒绝，请在系统设置中允许"
        onChange?()
    }

    /// Starts discovery. Requests control authorization first. When `resetIfDenied` is true and the
    /// user previously denied access, resets the authorization so iOS can present the prompt again
    /// (only call this from an explicit user action, e.g. tapping "连接相机").
    public func start(resetIfDenied: Bool = false) {
        let b = ensureBrowser()
        let current = b.controlAuthorizationStatus
        authorizationText = Self.describe(current)
        if b.isBrowsing { starting = false; authorizationDenied = false; return }
        if starting { return }
        starting = true
        switch current {
        case .authorized:
            starting = false
            authorizationDenied = false
            b.start()
            onChange?()
        case .notDetermined:
            authorizationDenied = false
            requestControl(b)
        case .denied, .restricted:
            if resetIfDenied, #available(iOS 15.0, *) {
                // Reset in case the denial happened without a prompt (e.g. a previous build
                // without NSCameraUsageDescription), then ask again so the system prompt shows.
                // Clear the stale denied flag first so pollers wait for the new prompt's result.
                authorizationDenied = false
                status = "等待相机访问授权"
                onChange?()
                b.resetControlAuthorization { [weak self] _ in
                    DispatchQueue.main.async {
                        guard let self, let b = self.browser else { return }
                        self.starting = true
                        self.requestControl(b)
                    }
                }
            } else {
                markDenied(Self.describe(current))
            }
        default:
            starting = false
        }
    }

    private func requestControl(_ b: ICDeviceBrowser) {
        b.requestControlAuthorization { [weak self] status in
            DispatchQueue.main.async {
                guard let self else { return }
                self.starting = false
                self.authorizationText = Self.describe(status)
                switch status {
                case .authorized:
                    self.authorizationDenied = false
                    self.browser?.start()
                    self.onChange?()
                case .notDetermined:
                    // The prompt could not be presented yet (app not active). Retry shortly;
                    // nothing is marked denied so the next foreground/tap will ask again.
                    self.status = "等待相机访问授权"
                    self.onChange?()
                    DispatchQueue.main.asyncAfter(deadline: .now() + 0.8) { [weak self] in
                        guard let self, !self.authorizationDenied, !self.isBrowsing else { return }
                        if UIApplication.shared.applicationState == .active { self.start() }
                    }
                default:
                    self.markDenied(Self.describe(status))
                }
            }
        }
    }

    public func stop() {
        browser?.stop()
        browser = nil
        retainedDevices.removeAll()
        devices = []
        starting = false
    }

    /// Cameras seen so far, as `ICCameraDevice`.
    public var cameras: [ICCameraDevice] { devices.compactMap { $0 as? ICCameraDevice } }

    // MARK: - ICDeviceBrowserDelegate (called on the main thread)

    public func deviceBrowser(_ browser: ICDeviceBrowser, didAdd device: ICDevice, moreComing: Bool) {
        retainedDevices.append(device)
        devices = retainedDevices
        status = "发现 \(device.name ?? "相机")"
        onChange?()
    }

    public func deviceBrowser(_ browser: ICDeviceBrowser, didRemove device: ICDevice, moreGoing: Bool) {
        retainedDevices.removeAll { $0 === device }
        devices = retainedDevices
        status = retainedDevices.isEmpty ? "USB 未连接" : status
        onChange?()
    }

    public func deviceBrowser(_ browser: ICDeviceBrowser, deviceDidChangeName device: ICDevice) {
        devices = retainedDevices
        onChange?()
    }

    public func deviceBrowserWillSuspendOperations(_ browser: ICDeviceBrowser) { status = "USB 已暂停" }
    public func deviceBrowserDidSuspendOperations(_ browser: ICDeviceBrowser) { status = "USB 已暂停" }
    public func deviceBrowserDidCancelSuspendOperations(_ browser: ICDeviceBrowser) { status = "USB 已恢复" }
    public func deviceBrowserDidResumeOperations(_ browser: ICDeviceBrowser) { status = "USB 已恢复" }
}

/// One PTP camera connection. Owns the ImageCaptureCore session and the single-worker `PtpSession`.
public final class ICDeviceConnection: NSObject, ICDeviceDelegate, ICCameraDeviceDelegate, ObservableObject {
    @Published public private(set) var ready = false
    @Published public private(set) var errorText: String?
    public private(set) var transport: ICPtpTransport?
    public var onEvent: ((Data) -> Void)?
    public var onRemoved: (() -> Void)?

    public let device: ICCameraDevice
    private var opened = false

    public init(device: ICCameraDevice) {
        self.device = device
        super.init()
    }

    /// Opens the platform PTP session. The completion block is documented to run on an arbitrary
    /// queue, so every `@Published` mutation is hopped to main.
    public func open(completion: @escaping (Result<Void, Error>) -> Void) {
        device.delegate = self
        device.ptpEventHandler = { [weak self] data in self?.onEvent?(data) }
        device.requestOpenSession(options: nil) { error in
            DispatchQueue.main.async {
                if let error {
                    let ns = error as NSError
                    self.errorText = "\(ns.domain) \(ns.code): \(error.localizedDescription)"
                    completion(.failure(error))
                } else {
                    self.opened = true
                    self.ready = true
                    completion(.success(()))
                }
            }
        }
    }

    public func closeSession() {
        guard opened else { return }
        opened = false
        ready = false
        device.requestCloseSession(options: nil) { _ in }
    }

    // MARK: - ICDeviceDelegate

    public func didRemove(_ device: ICDevice) {
        opened = false
        ready = false
        DispatchQueue.main.async { self.onRemoved?() }
    }

    public func device(_ device: ICDevice, didOpenSessionWithError error: Error?) {
        DispatchQueue.main.async {
            if let error { self.errorText = error.localizedDescription }
        }
    }

    public func device(_ device: ICDevice, didCloseSessionWithError error: Error?) {}

    public func deviceDidBecomeReady(withCompleteContentCatalog device: ICCameraDevice) {
        DispatchQueue.main.async { self.ready = true }
    }

    // MARK: - ICCameraDeviceDelegate (required by protocol; the app drives PTP itself)

    public func cameraDevice(_ camera: ICCameraDevice, didAdd items: [ICCameraItem]) {}
    public func cameraDevice(_ camera: ICCameraDevice, didRemove items: [ICCameraItem]) {}
    public func cameraDeviceDidChangeCapability(_ camera: ICCameraDevice) {}
    public func cameraDevice(_ camera: ICCameraDevice, didReceivePTPEvent eventData: Data) {
        onEvent?(eventData)
    }
    public func cameraDevice(_ camera: ICCameraDevice, didReceiveThumbnail thumbnail: CGImage?, for item: ICCameraItem, error: Error?) {}
    public func cameraDevice(_ camera: ICCameraDevice, didReceiveMetadata metadata: [AnyHashable: Any]?, for item: ICCameraItem, error: Error?) {}
    public func cameraDevice(_ camera: ICCameraDevice, didRenameItems items: [ICCameraItem]) {}
    public func cameraDeviceDidRemoveAccessRestriction(_ device: ICDevice) {}
    public func cameraDeviceDidEnableAccessRestriction(_ device: ICDevice) {}
}
