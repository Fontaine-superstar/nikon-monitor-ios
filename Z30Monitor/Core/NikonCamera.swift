import Foundation

/// Nikon operations are capability-gated. No camera-format or firmware operations.
/// Ported from the Java `NikonCamera`. The safety invariants are preserved verbatim:
/// disconnects never send EndLiveView / EndMovie / mode changes; capture is never retried.
public final class NikonCamera {
    public enum Recording: Equatable { case unknown, startAccepted, recording, stopAccepted, stopped }

    public let session: PtpSession
    public let info: Ptp.DeviceInfo
    public private(set) var properties: Set<UInt16>
    private let log: PtpSession.Logger
    private var applicationModeChanged = false
    private var readySupported: Bool
    private var eventsSupported: Bool
    private var controlMode = false
    private var bodyModeRequested = false
    private var originalAppMode: Int64?
    private var extendedLive: Bool
    public private(set) var recording = Recording.unknown
    public private(set) var liveRequested = false

    /// Test-only seam mirroring the Java fields that were publicly assignable
    /// (`camera.liveRequested = true; camera.recording = RECORDING`). Not used by the app.
    public func _setStateForTesting(liveRequested: Bool? = nil, recording: Recording? = nil) {
        if let liveRequested { self.liveRequested = liveRequested }
        if let recording { self.recording = recording }
    }

    public init(_ session: PtpSession, _ log: @escaping PtpSession.Logger) throws {
        self.session = session
        self.log = log
        let deviceInfo = try session.open()
        guard deviceInfo.manufacturer.lowercased().contains("nikon") else {
            throw PtpSession.Failure.io("此版本仅支持尼康 PTP 相机")
        }
        info = deviceInfo
        var props = deviceInfo.properties
        let ready = deviceInfo.operations.contains(Ptp.READY)
        let events = deviceInfo.operations.contains(Ptp.EVENTS)
        let ext = deviceInfo.operations.contains(Ptp.LIVE_IMAGE_EX)
        if deviceInfo.operations.contains(Ptp.VENDOR_PROPS) {
            let r = try session.call(Ptp.VENDOR_PROPS)
            if r.code == Ptp.OK {
                var cursor = Ptp.Cursor(r.data)
                props.formUnion(try cursor.codes())
            }
        }
        properties = props
        readySupported = ready
        eventsSupported = events
        extendedLive = ext
        log("相机 \(deviceInfo.manufacturer) \(deviceInfo.model) / \(deviceInfo.version)")
        log("Operations=\(deviceInfo.operations.map { Ptp.hex($0) }.sorted()); Properties=\(props.map { Ptp.hex($0) }.sorted())")
    }

    public func supports(_ code: UInt16) -> Bool { info.operations.contains(code) }

    private func require(_ code: UInt16) throws {
        if !supports(code) { throw PtpSession.Failure.io("机身未声明支持 \(Ptp.hex(code))，请导出诊断信息") }
    }

    public func propertyValue(_ code: UInt16) throws -> Int64? {
        if !properties.contains(code) { return nil }
        let r = try session.call(Ptp.GET_PROP, [UInt32(code)])
        if r.code != Ptp.OK { log("属性 \(Ptp.hex(code)) 不可读取"); return nil }
        if r.data.isEmpty || r.data.count > 8 { return nil }
        var value: Int64 = 0
        for i in 0..<r.data.count { value |= Int64(r.data[i]) << (8 * i) }
        return value
    }

    /// Reads a property without requiring it to appear in the body's advertised property list.
    /// Several Nikon bodies accept GET_PROP for live-view / movie properties (0xD0xx, 0xD1xx,
    /// 0xD2xx) even when GetDeviceInfo + GetVendorPropCodes never list them; gating on the
    /// advertised set is what previously made the photo / movie lever and the movie readouts
    /// invisible on the Z5II. Returns nil on any refusal or transport error.
    public func rawPropertyValue(_ code: UInt16) -> Int64? {
        guard code != 0 else { return nil }
        guard let r = try? session.call(Ptp.GET_PROP, [UInt32(code)]), r.code == Ptp.OK else { return nil }
        guard !r.data.isEmpty, r.data.count <= 8 else { return nil }
        var value: Int64 = 0
        for i in 0..<r.data.count { value |= Int64(r.data[i]) << (8 * i) }
        return value
    }

    private func writeByteProperty(_ code: UInt16, _ value: Int64) throws {
        let p = try describe(code)
        if !p.accepts(value) { throw PtpSession.Failure.io("机身当前不允许设置 \(Ptp.hex(code))") }
        _ = try session.send(Ptp.SET_PROP, try Ptp.scalarBytes(p.type, value), [UInt32(code)]).requireOk()
    }

    // MARK: - Live view

    public func startLive(remoteControl: Bool) throws {
        if !extendedLive { try require(Ptp.LIVE_IMAGE) }
        try require(Ptp.LIVE_START)
        // A video-mode lever changes the handshake: the camera needs remote control mode for
        // LiveView even though initial app-mode and photo playback prefer PC mode. Probe the lever
        // before CAMERA_MODE [0], so opening while in video never requests stills mode. Unknown
        // signals keep the existing path; an explicit remote control request wins.
        var useRemote = remoteControl
        if !remoteControl && (properties.contains(Ptp.Props.liveViewSelector) || properties.contains(Ptp.MOVIE_PROHIBIT)) {
            // Also check on a manual retry after a previous remote start: `controlMode` being
            // true must not make us fall back into CAMERA_MODE[0] while the lever is at movie.
            // Mode probes are optional for older bodies whose advertised set omits them. Photo
            // mode keeps its existing handshake untouched when these properties aren't reported.
            let modeSignal = rawPropertyValue(Ptp.Props.liveViewSelector)
            let prohibitSignal = rawPropertyValue(Ptp.MOVIE_PROHIBIT)
            if NikonCamera.needsRemoteFallback(selector: modeSignal, movieProhibit: prohibitSignal,
                                               remoteControlRequested: false) {
                useRemote = true
                log("监看：视频模式需远程控制，跳过保留机身/PC 模式请求")
            }
        }
        if supports(Ptp.CAMERA_MODE) && (useRemote ? !controlMode : !bodyModeRequested) {
            if recording != .unknown && recording != .stopped {
                throw PtpSession.Failure.io("请先在机身结束录像，再切换监看控制方式")
            }
            var mode = try session.call(Ptp.CAMERA_MODE, [useRemote ? 1 : 0])
            // Older bodies can refuse PC-camera mode while their lever is at movie. Try the
            // reference remote mode instead of leaving connection stuck on a quiet retry.
            if !useRemote, mode.code == 0xA003 || mode.code == Ptp.BUSY {
                useRemote = true
                let remote = try session.call(Ptp.CAMERA_MODE, [1])
                if remote.code == Ptp.OK || remote.code == Ptp.BUSY { mode = remote }
                log("监看：保留机身模式被拒，改用远程控制模式 \(Ptp.hex(remote.code))")
            }
            if !useRemote && controlMode { _ = try mode.requireOk() }
            if mode.code != 0xA003 && (mode.code != 0x2005 || useRemote) { _ = try mode.requireOk() }
            controlMode = useRemote
            bodyModeRequested = !useRemote
            log(useRemote ? "监看：请求远程控制" : "监看：请求保留机身控制")
        }
        // LiveViewProhibitionCondition (0xD1A4, OpenCine `NikonLiveViewProhibition`): bit 15
        // "shooting in progress" clears by itself; wait up to ~2 s before refusing (40 × 50 ms).
        var prohibit = try propertyValue(Ptp.LIVE_PROHIBIT)
        var waitReads = 0
        while let p = prohibit, NikonCamera.liveViewProhibitClearsByItself(p), waitReads < 39 {
            Thread.sleep(forTimeInterval: 0.05)
            waitReads += 1
            prohibit = try propertyValue(Ptp.LIVE_PROHIBIT)
        }
        if prohibit != nil && prohibit != 0 { throw PtpSession.Failure.io("无法开启监看：" + NikonCamera.prohibitMessage(prohibit!, false)) }
        let current = try propertyValue(Ptp.LIVE_STATUS)
        if current == nil || current == 0 {
            let r = try session.call(Ptp.LIVE_START)
            if r.code != Ptp.BUSY { _ = try r.requireOk() }
            try waitReady()
        }
        liveRequested = true
    }

    /// Video-mode live view is opened in Nikon remote control mode (CAMERA_MODE[1]). When
    /// the body's photo/movie lever goes back to photo, that remote mode must be released
    /// with CAMERA_MODE[0]; otherwise the body stays in remote control (dials / body
    /// controls locked) and CHANGE_AF_AREA is refused, which made touch focus dead after a
    /// video detour until the camera was restarted. OpenCine restores PC-camera mode
    /// defensively on photo (re)entry for the same reason.
    /// Only a successful OK clears our flags; a busy/refused response is retried by the next
    /// mode probe. Returns true when the body-mode request was sent and accepted.
    /// Only a successful OK clears our flags: a refused response returns false and the
    /// caller retries on its next mode probe. True also means "already in body control".
    @discardableResult
    public func restoreBodyControlAfterMovie() throws -> Bool {
        guard supports(Ptp.CAMERA_MODE), controlMode else { return true }
        if recording != .unknown && recording != .stopped { return false }
        let reply = try session.call(Ptp.CAMERA_MODE, [0])
        guard reply.code == Ptp.OK else {
            log("监看：视频切回照片，请求机身控制被拒 \(Ptp.hex(reply.code))")
            return false
        }
        controlMode = false
        bodyModeRequested = true
        log("监看：视频切回照片，恢复机身控制模式")
        return true
    }

    // MARK: - Preview image size / compression (OpenCine LiveViewStreamPreset)

    /// LiveViewImageSize (0xD1AC): 1 ≈ QVGA, 2 ≈ VGA, 3 ≈ XGA. OpenCine `LiveViewStreamPreset`.
    public static let liveViewSizeChoices: [(raw: Int64, label: String)] = [
        (3, "高 (XGA)"), (2, "标准 (VGA)"), (1, "省流 (QVGA)")
    ]
    /// LiveViewImageCompression (0xD1BC): 0..5 = Basic/Normal/Fine × size/quality priority.
    /// OpenCine maps Fast→0, Balanced→3, Quality→5 and falls back 1/3/5 → 0/2/4 for Z50-class bodies.
    public static func liveViewCompressionFor(size: Int64) -> Int64 {
        switch size { case 3: return 5; case 2: return 3; default: return 0 }
    }

    /// Current LiveViewImageSize value (nil when the body does not expose 0xD1AC).
    public func liveViewImageSize() -> Int64? {
        if let d = try? describe(Ptp.Props.liveViewImageSize) { return d.value }
        // Some bodies expose 0xD1AC only through GET_PROP, not a descriptor.
        return rawPropertyValue(Ptp.Props.liveViewImageSize)
    }

    /// The size to display in settings: prefer the descriptor value, fall back to raw GET_PROP.
    public func currentLiveViewSize() -> Int64 {
        if let d = try? describe(Ptp.Props.liveViewImageSize) { return d.value }
        return rawPropertyValue(Ptp.Props.liveViewImageSize) ?? 0
    }

    /// Reads the descriptor for the preview size. Used by the settings panel to show only the
    /// choices the body actually advertises (never a made-up list).
    public func liveViewSizeDescriptor() -> Ptp.Property? {
        try? describe(Ptp.Props.liveViewImageSize)
    }

    /// Writes LiveViewImageSize (+ matching compression) through the same standard PIMA
    /// SetDevicePropValue path OpenCine uses (1-byte data-out). Returns the accepted size, or
    /// throws with the body's refusal. Caller restarts live view before the next frame.
    @discardableResult
    public func setLiveViewImageSize(_ size: Int64) throws -> Int64 {
        let descriptor = try describe(Ptp.Props.liveViewImageSize)
        guard descriptor.writable else { throw PtpSession.Failure.io("机身报告预览分辨率只读") }
        if !descriptor.choices.isEmpty && !descriptor.choices.contains(size) {
            throw PtpSession.Failure.io("机身未提供该预览分辨率")
        }
        _ = try session.send(Ptp.SET_PROP, Ptp.scalarBytes(descriptor.type, size),
                             [UInt32(Ptp.Props.liveViewImageSize)]).requireOk()
        // Compression follows the size (same three grades as OpenCine's stream presets).
        let compression = NikonCamera.liveViewCompressionFor(size: size)
        if let c = try? describe(Ptp.Props.liveViewImageCompression), c.writable,
           c.choices.isEmpty || c.choices.contains(compression) {
            var accepted = try? session.send(Ptp.SET_PROP, Ptp.scalarBytes(c.type, compression),
                                            [UInt32(Ptp.Props.liveViewImageCompression)]).requireOk().code
            if accepted != Ptp.OK, let fallback = NikonCamera.liveViewCompressionFallback(compression) {
                accepted = try? session.send(Ptp.SET_PROP, Ptp.scalarBytes(c.type, fallback),
                                             [UInt32(Ptp.Props.liveViewImageCompression)]).requireOk().code
            }
        }
        // Read back: only report success when the body's own descriptor now holds the value.
        let after = try describe(Ptp.Props.liveViewImageSize)
        guard after.value == size else {
            throw PtpSession.Failure.io("机身未接受该预览分辨率（读回 \(after.value)）")
        }
        return size
    }

    /// Z50-class bodies accept only 0/2/4; a refused quality-priority byte steps to the same
    /// grade's size-priority byte (OpenCine `LiveViewQualityBias.compressionFallback`).
    public static func liveViewCompressionFallback(_ byte: Int64) -> Int64? {
        switch byte { case 1, 3, 5: return byte - 1; default: return nil }
    }

    public func waitReady() throws {
        if !readySupported { return }
        for _ in 0..<15 {
            let r = try session.call(Ptp.READY)
            if r.code == Ptp.OK { return }
            if r.code == 0x2005 { readySupported = false; return }
            if r.code != Ptp.BUSY { _ = try r.requireOk() }
            Thread.sleep(forTimeInterval: 0.1)
        }
        throw PtpSession.Failure.io("相机持续忙碌，请检查机身提示")
    }

    public func frame() throws -> [UInt8] { try liveFrame().jpeg ?? [] }

    public func liveFrame() throws -> LiveFrame {
        if extendedLive {
            let reply = try session.call(Ptp.LIVE_IMAGE_EX)
            if reply.code != 0x2005 && reply.code != 0x2006 { return try LiveFrame.parse(reply.requireOk().data) }
            extendedLive = false
            log("相机拒绝扩展取景，切回普通 JPEG 取景")
        }
        try require(Ptp.LIVE_IMAGE)
        return try LiveFrame.parse(session.call(Ptp.LIVE_IMAGE).requireOk().data)
    }

    public func liveFrameReusable() throws -> LiveFrame {
        if extendedLive {
            let reply = try session.callReusable(Ptp.LIVE_IMAGE_EX)
            if reply.code != 0x2005 && reply.code != 0x2006 {
                _ = try reply.requireOk()
                return try LiveFrame.parseReusable(reply.buffer, reply.length)
            }
            extendedLive = false
            log("相机拒绝扩展取景，切回普通 JPEG 取景")
        }
        try require(Ptp.LIVE_IMAGE)
        let reply = try session.callReusable(Ptp.LIVE_IMAGE).requireOk()
        return try LiveFrame.parseReusable(reply.buffer, reply.length)
    }

    // MARK: - Focus / capture / movie

    /// How many ChangeAfArea attempts may be refused busy before a tap is reported failed.
    /// OpenCine `NativeCameraSession.changeAfArea`: four attempts, settle DeviceReady between
    /// them. A body that is still finishing a previous AF drive or release answers DeviceBusy
    /// for a beat; retrying makes the tap land instead of being silently dropped.
    public static let focusAreaAttempts = 4
    public static let focusRetryDelay: TimeInterval = 0.12

    /// Moves the AF area and focuses, following OpenCine `NativeCameraSession.changeAfArea`.
    /// `driveAF` follows `StillCapturePolicy.focusPointNeedsAutofocusDrive` (auto style): drive
    /// when the mode is AF-S / AF-A or unknown, do not send an extra half-press while a
    /// continuous AF-C / AF-F loop already chases the moved point, and never drive in MF.
    /// 3D tracking / subject tracking latch from the same ChangeAfArea call; no StartTracking
    /// command is sent by either app.
    public func focusAt(x: Int, y: Int, driveAF: Bool? = nil) throws {
        if !liveRequested { throw PtpSession.Failure.io("相机未进入实时取景") }
        try require(Ptp.CHANGE_AF_AREA)
        try require(Ptp.AF)
        var lastBusy: UInt16 = Ptp.BUSY
        for attempt in 0..<NikonCamera.focusAreaAttempts {
            let reply = try session.call(Ptp.CHANGE_AF_AREA, [UInt32(x), UInt32(y)])
            if reply.code == Ptp.OK { lastBusy = Ptp.OK; break }
            lastBusy = reply.code
            guard reply.code == Ptp.BUSY || reply.code == 0xA004,
                  attempt < NikonCamera.focusAreaAttempts - 1 else {
                _ = try reply.requireOk()
                return
            }
            // Busy is often a drive whose end nobody has read back yet: read it once, then wait.
            if attempt == 0, readySupported {
                _ = try? session.call(Ptp.READY)
            }
            Thread.sleep(forTimeInterval: NikonCamera.focusRetryDelay)
        }
        guard lastBusy == Ptp.OK else { throw PtpSession.Failure.io("相机持续忙碌，未能移动对焦点") }
        // Moving the point alone never focuses: drive AF like a half-press. The result of the AF
        // drive is confirmed by the header's focus state; a still-busy timeout is not a lost tap.
        let shouldDrive: Bool
        if let driveAF { shouldDrive = driveAF } else { shouldDrive = shouldDriveAFAtPoint() }
        if shouldDrive { _ = try? autofocus() }
    }

    /// Active-side focus mode → OpenCine's auto touch-focus policy. Uses the camera's own
    /// properties (movie focus mode in video, stills mode otherwise); unknown mode drives AF,
    /// as the reference does for photography.
    private func shouldDriveAFAtPoint() -> Bool {
        // The active side's focus mode, same codes the readout and its picker use.
        let selector = rawPropertyValue(Ptp.Props.liveViewSelector)
        let useMovie = selector == 1
        let code: UInt16 = useMovie ? CameraReadout.focus.code(movie: true) : CameraReadout.focus.code(movie: false)
        // OpenCine's auto policy: with an unknown focus mode assume photography and drive AF;
        // while in movie mode an unreadable mode does not add a one-shot drive.
        guard let raw = rawPropertyValue(code) else { return !useMovie }
        switch CameraReadout.focusModeLabel(raw, movie: useMovie) {
        case "MF", "AF-C", "AF-F": return false
        default: return true
        }
    }

    public func autofocus() throws {
        try require(Ptp.AF)
        _ = try session.call(Ptp.AF).requireOk()
    }

    public func capture() throws {
        if recording == .recording || recording == .startAccepted {
            throw PtpSession.Failure.io("请先结束录像，再拍照片")
        }
        if supports(Ptp.CAPTURE_CARD) {
            // First parameter: no AF (-1), second: card (0). AF is a separate user action.
            var r = try session.call(Ptp.CAPTURE_CARD, [0xFFFFFFFF, 0])
            if r.code == 0x201D { r = try session.call(Ptp.CAPTURE_CARD, [0xFFFFFFFF]) }
            _ = try r.requireOk()
        } else {
            try require(0x100E)
            _ = try session.call(0x100E, [0, 0]).requireOk()
        }
    }

    /// Outcome of one `DeviceReady` (0x90C8) poll after a still release, following OpenCine
    /// `StillCapturePolicy.releaseReadiness`: 0x2001 = complete, DEVICE_BUSY / the three release
    /// busy codes = still running, anything else = failed.
    public enum StillReleaseState: Equatable { case complete, inProgress, openShutter, failed }

    public static func releaseState(forResponseCode code: UInt16) -> StillReleaseState {
        switch code {
        case Ptp.OK: return .complete
        case Ptp.BUSY, 0xA200, 0xA201, 0xA202: return .inProgress
        default: return .failed
        }
    }

    /// One DeviceReady poll after a still capture (burst loop).
    public func stillReleaseState() -> StillReleaseState {
        do {
            let reply = try session.call(Ptp.READY)
            return NikonCamera.releaseState(forResponseCode: reply.code)
        } catch {
            return .failed
        }
    }

    /// Ends a running bulb exposure (Error ignored: already-terminated or unsupported).
    /// Photo shutter no longer runs a continuous burst, so no bracket is opened or left behind.
    public func terminateCapture() {
        _ = try? session.call(Ptp.TERMINATE_CAPTURE, [0, 0])
    }

    public func startMovie() throws {
        try require(Ptp.MOVIE_START)
        if recording == .recording || recording == .startAccepted {
            throw PtpSession.Failure.io("录像已经开始或正在启动，请查看机身 REC 标识")
        }
        // The photo / movie mode follows the camera's own lever (detected by the UI); the app
        // never switches the lever. Z bodies only accept remote movie commands while in Nikon
        // application mode (0x9435): without it MovieProhibit reports bit 14 "Not in application
        // mode" and the camera shows the crossed-out REC icon. The app enters application mode
        // once at connect; re-assert it here in case the body dropped it (sleep / reconnect).
        _ = enterApplicationMode()
        try startLive(remoteControl: controlMode || !liveRequested)
        if properties.contains(Ptp.MOVIE_PROHIBIT) {
            let prohibit = try propertyValue(Ptp.MOVIE_PROHIBIT)
            if let prohibit, prohibit != 0 {
                throw PtpSession.Failure.io("无法录像：" + NikonCamera.prohibitMessage(prohibit, true))
            }
        }
        // Never automatically retry a record start; an ambiguous transport error may
        // mean the camera already started recording.
        _ = try session.call(Ptp.MOVIE_START).requireOk()
        recording = .startAccepted
    }

    public func stopMovie() throws {
        try require(Ptp.MOVIE_END)
        _ = try session.call(Ptp.MOVIE_END).requireOk()
        recording = .stopAccepted
    }

    public func endLive() throws {
        if recording != .unknown && recording != .stopped {
            throw PtpSession.Failure.io("请在机身确认录像已结束，再关闭监看")
        }
        if !liveRequested { return }
        try require(Ptp.LIVE_END)
        let reply = try session.call(Ptp.LIVE_END)
        if reply.code != 0xA00B { _ = try reply.requireOk() }
        liveRequested = false
    }

    // MARK: - Objects

    /// `storage` selects the card (slot) to list; the default 0xFFFFFFFF lists every object on
    /// every card. Dual-slot bodies return handles per storage ID, so passing the ID of one
    /// slot lists only that card's files (OpenCine `objectHandles(storageID:)`).
    public func objectHandles(storage: UInt32 = 0xFFFFFFFF) throws -> [UInt32] {
        var cursor = Ptp.Cursor(try session.call(Ptp.GET_HANDLES, [storage, 0, 0]).requireOk().data)
        return try cursor.handles()
    }

    public func objectInfo(_ handle: UInt32) throws -> Ptp.ObjectInfo? {
        let reply = try session.call(Ptp.GET_OBJECT_INFO, [handle])
        if reply.code == 0x2009 { return nil }
        return try Ptp.ObjectInfo(handle: handle, reply.requireOk().data)
    }

    /// Embedded JPEG thumbnail of one object (`GetThumb` 0x100A), nil when the body refuses or
    /// has no thumbnail for that object.
    public func objectThumbnail(_ handle: UInt32) throws -> [UInt8]? {
        let reply = try session.call(Ptp.Opcodes.getThumb, [handle])
        guard reply.code == Ptp.OK, !reply.data.isEmpty else { return nil }
        return reply.data
    }

    public func copyMedia(_ media: Ptp.ObjectInfo, _ output: @escaping ([UInt8]) -> Void) throws {
        if media.mimeType == nil { throw PtpSession.Failure.io("文件类型或大小不支持") }
        let size: Int64 = media.size == 0xFFFFFFFF ? try extendedObjectSize(media.handle) : Int64(media.size)
        if size <= 0xFFFFFFFF && supports(Ptp.GET_PARTIAL_OBJECT) {
            if try copyChunks(media.handle, size, false, output) { return }
        }
        if supports(Ptp.GET_PARTIAL_OBJECT_EX) {
            if try copyChunks(media.handle, size, true, output) { return }
        }
        try require(Ptp.GET_OBJECT)
        if size > 0xFFFFFFFF - 12 { throw PtpSession.Failure.io("相机未接受大文件分块传输") }
        try session.receiveObject(media.handle, size, { output(Array($0)) })
    }

    /// Copies only one byte range from a camera object (`offset` ... `offset+length-1`).
    /// Used for a NEF/NRW embedded JPEG preview: the TIFF directories point to the preview,
    /// so a whole-RAW transfer is unnecessary. Falls back to a whole-object copy when the body
    /// does not offer partial reads (the caller can still slice the result). Returns the bytes
    /// actually received (may be shorter only if the camera ended the object at `length`).
    public func copyMediaRange(_ media: Ptp.ObjectInfo, offset: UInt32, length: UInt32,
                               _ output: @escaping ([UInt8]) -> Void) throws {
        guard media.mimeType != nil, length > 0 else { throw PtpSession.Failure.io("文件范围无效") }
        if supports(Ptp.GET_PARTIAL_OBJECT) || supports(Ptp.GET_PARTIAL_OBJECT_EX) {
            let extended = !supports(Ptp.GET_PARTIAL_OBJECT) && supports(Ptp.GET_PARTIAL_OBJECT_EX)
            var remaining = Int64(length)
            var at = Int64(offset)
            while remaining > 0 {
                let count = Int(min(remaining, 1024 * 1024))
                let reply: PtpSession.Reply
                if extended {
                    reply = try session.call(Ptp.GET_PARTIAL_OBJECT_EX,
                        [media.handle, UInt32(truncatingIfNeeded: at), UInt32(truncatingIfNeeded: at >> 32),
                         UInt32(count), 0])
                } else {
                    reply = try session.call(Ptp.GET_PARTIAL_OBJECT,
                        [media.handle, UInt32(truncatingIfNeeded: at), UInt32(count)])
                }
                if at == Int64(offset), reply.code == 0x2005 || reply.code == 0x201D { break }
                let bytes = try reply.requireOk().data
                if bytes.count > count { throw PtpSession.Failure.io("相机返回的文件分块长度异常") }
                if bytes.isEmpty { break }
                output(bytes)
                at += Int64(bytes.count); remaining -= Int64(bytes.count)
            }
        }
    }

    private func extendedObjectSize(_ handle: UInt32) throws -> Int64 {
        try require(Ptp.GET_OBJECT_SIZE)
        let reply = try session.call(Ptp.GET_OBJECT_SIZE, [handle]).requireOk()
        let bytes = reply.data.isEmpty ? reply.parameters : reply.data
        let size: Int64
        if bytes.count == 8 {
            var v: UInt64 = 0
            for i in 0..<8 { v |= UInt64(bytes[i]) << (8 * i) }
            size = Int64(bitPattern: v)
        } else if bytes.count == 4 {
            size = Int64(Ptp.u32(bytes, 0))
        } else { size = 0 }
        if size <= 0 { throw PtpSession.Failure.io("相机未返回有效文件大小") }
        return size
    }

    private func copyChunks(_ handle: UInt32, _ size: Int64, _ extended: Bool, _ output: ([UInt8]) -> Void) throws -> Bool {
        var offset: Int64 = 0
        while offset < size {
            let count = Int(min(size - offset, 1024 * 1024))
            let reply: PtpSession.Reply
            if extended {
                reply = try session.call(Ptp.GET_PARTIAL_OBJECT_EX,
                                         [handle, UInt32(truncatingIfNeeded: offset), UInt32(truncatingIfNeeded: offset >> 32), UInt32(count), 0])
            } else {
                reply = try session.call(Ptp.GET_PARTIAL_OBJECT, [handle, UInt32(truncatingIfNeeded: offset), UInt32(count)])
            }
            if offset == 0 && (reply.code == 0x2005 || reply.code == 0x201D) { return false }
            let bytes = try reply.requireOk().data
            if bytes.isEmpty || bytes.count > count { throw PtpSession.Failure.io("相机返回的文件分块长度异常") }
            output(bytes)
            offset += Int64(bytes.count)
        }
        return true
    }

    // MARK: - Events

    public typealias ObjectEvent = (UInt16, UInt32) -> Void
    public typealias PropertyEvent = (UInt16) -> Void

    @discardableResult
    public func pollEvents(_ listener: ObjectEvent? = nil, _ propListener: PropertyEvent? = nil) throws -> Bool {
        if !eventsSupported { return false }
        let r = try session.call(Ptp.EVENTS)
        if r.code == 0x2005 { eventsSupported = false; return false }
        if r.code == Ptp.BUSY || r.code == 0xA004 { return false }
        _ = try r.requireOk()
        var c = Ptp.Cursor(r.data)
        let count = try c.u16()
        if count > 4096 { throw PtpSession.Failure.io("相机事件列表异常") }
        let before = recording
        for _ in 0..<count {
            let event = UInt16(truncatingIfNeeded: try c.u16())
            let param = try c.u32()
            log("相机事件 \(Ptp.hex(event)) 参数=\(param)")
            if event == 0xC10A { recording = .recording }
            if event == 0xC108 || event == 0xC105 { recording = .stopped }
            if listener != nil && (event == Ptp.OBJECT_ADDED || event == Ptp.OBJECT_REMOVED || event == Ptp.OBJECT_INFO_CHANGED) {
                listener!(event, param)
            }
            if propListener != nil && event == Ptp.DEVICE_PROP_CHANGED { propListener!(UInt16(truncatingIfNeeded: param)) }
        }
        return before != recording
    }

    // MARK: - Storage card / focal length / flash

    public struct StorageInfo: Equatable {
        public let totalBytes: Int64
        public let freeBytes: Int64
        /// `FreeSpaceInImages` @ offset 22: frames the card can still hold at the current still
        /// settings (nil when the dataset omits it or reports the 0xFFFFFFFF sentinel).
        public let freeImages: Int?
        public let label: String
    }

    /// Outcome of the last `storageInfo()` probe (IDs tried + per-ID response), written to the
    /// diagnostic log by the model when no slot answers so a real device trace explains why.
    public private(set) var storageDiagnostic = ""

    /// Reads the inserted card's capacity and free space.
    ///
    /// In application mode Nikon's standard `GetStorageIDs` (0x1004) can hand back placeholder
    /// per-slot IDs that `GetStorageInfo` (0x1005) rejects with 0x2008 (InvalidStorageID), so the
    /// vendor `GetVendorStorageIDs` (0x9209) is tried first and the standard list is the fallback
    /// (same order as OpenCine's `usableStorageIDs`). Returns nil when no slot answers.
    public func storageInfo() throws -> StorageInfo? {
        var diagnostic = ""
        var ids: [UInt32] = []
        if let vendor = try? session.call(Ptp.GET_VENDOR_STORAGE_IDS) {
            if vendor.code == Ptp.OK {
                ids = NikonCamera.parseStorageIDs(vendor.data)
                diagnostic += "0x9209=\(ids.count)个"
            } else {
                diagnostic += "0x9209→\(Ptp.hex(vendor.code))"
            }
        }
        if ids.isEmpty {
            let reply = try session.call(Ptp.GET_STORAGE_IDS)
            guard reply.code == Ptp.OK else {
                storageDiagnostic = diagnostic + " 0x1004→\(Ptp.hex(reply.code))"
                return nil
            }
            ids = NikonCamera.parseStorageIDs(reply.data)
            diagnostic += " 0x1004=\(ids.count)个"
        }
        guard !ids.isEmpty else {
            storageDiagnostic = diagnostic + " 无存储 ID"
            return nil
        }
        var best: StorageInfo?
        var outcomes: [String] = []
        for id in ids.prefix(16) {
            let reply = try session.call(Ptp.GET_STORAGE_INFO, [id])
            if reply.code != Ptp.OK {
                outcomes.append("\(Ptp.hex(id))→\(Ptp.hex(reply.code))")
                continue
            }
            guard let info = NikonCamera.parseStorageInfo(reply.data) else {
                outcomes.append("\(Ptp.hex(id))→解析失败(\(reply.data.count)B)")
                continue
            }
            outcomes.append("\(Ptp.hex(id))→剩余\(info.freeBytes)/总\(info.totalBytes)/余\(info.freeImages.map(String.init) ?? "—")张")
            if best == nil || info.totalBytes > (best?.totalBytes ?? 0) { best = info }
        }
        storageDiagnostic = diagnostic + " " + outcomes.joined(separator: " ")
        return best
    }

    /// One usable storage slot: the card ID plus what `GetStorageInfo` reported for it.
    public struct StorageSlot: Equatable {
        public let id: UInt32
        public let info: StorageInfo
    }

    /// Every inserted card that answers `GetStorageInfo` (dual-slot bodies return two).
    ///
    /// Candidate IDs come from both `GetVendorStorageIDs` (0x9209) and the standard
    /// `GetStorageIDs` (0x1004), de-duplicated, minus the no-value placeholders; each is then
    /// validated by `GetStorageInfo`. That is the same enumeration order as OpenCine's
    /// `usableStorageIDs` — the vendor list alone can omit card 2, and the standard list alone
    /// can hold placeholder IDs in application mode. Rejected slots are skipped, so an empty
    /// slot simply does not appear.
    public func storages() throws -> [StorageSlot] {
        var candidates: [UInt32] = []
        if let vendor = try? session.call(Ptp.GET_VENDOR_STORAGE_IDS), vendor.code == Ptp.OK {
            candidates += NikonCamera.parseStorageIDs(vendor.data)
        }
        if let standard = try? session.call(Ptp.GET_STORAGE_IDS), standard.code == Ptp.OK {
            candidates += NikonCamera.parseStorageIDs(standard.data)
        }
        var seen = Set<UInt32>()
        var slots: [StorageSlot] = []
        for id in candidates where id != 0 && id != 0xFFFF_FFFF && seen.insert(id).inserted {
            guard let reply = try? session.call(Ptp.GET_STORAGE_INFO, [id]), reply.code == Ptp.OK,
                  let info = NikonCamera.parseStorageInfo(reply.data) else { continue }
            slots.append(StorageSlot(id: id, info: info))
        }
        return slots
    }

    /// Parses a GetStorageIDs / GetVendorStorageIDs dataset: UInt32 count followed by that many
    /// UInt32 storage IDs (clamped to what the payload actually holds).
    static func parseStorageIDs(_ data: [UInt8]) -> [UInt32] {
        guard data.count >= 4 else { return [] }
        let declared = Int(Ptp.u32(data, 0))
        let available = (data.count - 4) / 4
        let count = max(0, min(declared, available))
        var out: [UInt32] = []
        out.reserveCapacity(count)
        for i in 0..<count { out.append(Ptp.u32(data, 4 + i * 4)) }
        return out
    }

    /// GetStorageInfo dataset: StorageType u16, FilesystemType u16, AccessCapability u16,
    /// MaxCapacity u64, FreeSpaceInBytes u64, FreeSpaceInImages u32, StorageDescription, VolumeLabel.
    ///
    /// Nikon reports 0xFFFFFFFFFFFFFFFF (or 0xFFFFFFFF) in MaxCapacity when the volume size is
    /// unknown (OpenCine `PTPStorageInfo.unknownCapacityBytes`); the free-space field stays valid,
    /// so the info is returned with `totalBytes == 0` instead of being discarded.
    static func parseStorageInfo(_ data: [UInt8]) -> StorageInfo? {
        guard data.count >= 26 else { return nil }
        func raw(_ o: Int) -> UInt64 {
            var v: UInt64 = 0
            for i in 0..<8 { v |= UInt64(data[o + i]) << (8 * i) }
            return v
        }
        func sane(_ v: UInt64) -> Int64 {
            if v == 0xFFFF_FFFF_FFFF_FFFF || v == 0xFFFF_FFFF || v >= (1 << 50) { return 0 }
            return Int64(v)
        }
        let total = sane(raw(6))
        var free = sane(raw(14))
        guard total > 0 || free > 0 else { return nil }
        if total > 0 { free = max(0, min(free, total)) }
        var c = Ptp.Cursor(data, 26, data.count - 26)
        let imagesRaw = Ptp.u32(data, 22)
        let freeImages: Int? = imagesRaw == 0xFFFF_FFFF ? nil : Int(imagesRaw)
        let description = (try? c.string()) ?? ""
        let label = (try? c.string()) ?? ""
        return StorageInfo(totalBytes: total, freeBytes: max(0, free), freeImages: freeImages,
                           label: label.isEmpty ? description : label)
    }

    /// Focal length in millimetres from the standard PTP FocalLength property (0x5008). Nikon
    /// reports millimetres on most bodies and hundredths on some; values that look like
    /// hundredths (≥ 1000) are normalised. Returns nil when the body does not expose the property.
    public func focalLengthMM() throws -> Int? {
        guard let raw = rawPropertyValue(Ptp.PROP_FOCAL_LENGTH), raw > 0 else { return nil }
        let mm = raw >= 1000 ? raw / 100 : raw
        return mm > 0 && mm <= 5000 ? Int(mm) : nil
    }

    public var flashSettingAvailable: Bool { properties.contains(Ptp.PROP_FLASH_MODE) }

    /// One flash mode offered by the body's FlashMode descriptor (0x500C).
    public struct FlashChoice: Equatable, Identifiable {
        public let raw: Int64
        public let label: String
        public var id: Int64 { raw }
        public var isOn: Bool { NikonCamera.flashOn(raw) }
    }

    /// Labels follow OpenCine `PTPCameraPropertyDecoders.flashMode`: 0x0002 Off, 0x0004 Red-eye,
    /// 0x8010 Fill, 0x8011 Slow, 0x8012 Rear, 0x8013 Red-eye slow. Unknown body codes remain
    /// selectable with their hex value rather than being mapped to the wrong mode.
    public static func flashModeLabel(_ value: Int64) -> String {
        switch UInt16(truncatingIfNeeded: value) {
        case 0x0002: return "关闭"
        case 0x0004: return "防红眼"
        case 0x8010: return "补充闪光"
        case 0x8011: return "慢速同步"
        case 0x8012: return "后帘同步"
        case 0x8013: return "防红眼慢速同步"
        case 0x0001: return "自动闪光"
        default: return "机身模式 \(Ptp.hex(UInt16(truncatingIfNeeded: value)))"
        }
    }

    /// Current FlashMode property: `on` whenever the mode is anything other than "flash off"
    /// (0x0002); `writable` only when the body offers selectable flash modes right now.
    public func flashState() throws -> (on: Bool, writable: Bool) {
        let p = try describe(Ptp.PROP_FLASH_MODE)
        return (NikonCamera.flashOn(p.value), p.writable && !p.selectableValues().isEmpty)
    }

    /// Full body-reported flash mode descriptor: current raw value, writable, and every mode the
    /// body actually offers. This is the data behind the standalone Settings flash picker.
    public func flashDetails() throws -> (current: Int64, writable: Bool, choices: [FlashChoice]) {
        let p = try describe(Ptp.PROP_FLASH_MODE)
        let raw = p.selectableValues()
        return (p.value, p.writable && !raw.isEmpty,
                raw.map { FlashChoice(raw: $0, label: NikonCamera.flashModeLabel($0)) })
    }

    /// Writes one exact mode reported by `flashDetails`. No locally invented mode is ever sent.
    public func setFlashMode(_ raw: Int64) throws {
        let p = try describe(Ptp.PROP_FLASH_MODE)
        guard p.accepts(raw) else { throw PtpSession.Failure.io("机身当前不允许该闪光模式") }
        try setProperty(p, raw)
    }

    /// Turns the flash on (front-curtain fill 0x8010 when offered, otherwise auto 0x0001 — the
    /// first non-off choice) or off (0x0002).
    public func setFlash(on: Bool) throws {
        let p = try describe(Ptp.PROP_FLASH_MODE)
        let values = p.selectableValues()
        let target: Int64
        if on {
            if values.contains(0x8010) { target = 0x8010 }
            else if values.contains(0x0001) { target = 0x0001 }
            else if let other = values.first(where: { $0 != 0x0002 && $0 != 0 }) { target = other }
            else { target = 0x8010 }
        } else {
            target = 0x0002
        }
        try setProperty(p, target)
    }

    public static func flashOn(_ value: Int64) -> Bool { value != 0 && value != 0x0002 }

    // MARK: - Photo / movie mode (follows the camera's own lever)

    /// Raw mode signals read on every probe. `selector` is LiveViewSelector (0xD1A6: 0 = photo,
    /// 1 = movie); `movieProhibit` is MovieProhibitCondition (0xD0A4, bit 13 = the live view
    /// selector is not at movie, bit 14 = "not in application mode"); `appMode` is the host
    /// ApplicationMode property (0xD1F0, 1 = controller mode — NOT a photo/movie flag, logged
    /// for diagnostics only).
    public struct ModeProbe: Equatable {
        public let selector: Int64?
        public let movieProhibit: Int64?
        public let appMode: Int64?
        public let movie: Bool?
        public let source: String

        public var summary: String {
            func hex(_ v: Int64?) -> String { v.map { String(format: "0x%08llX", UInt64(bitPattern: $0)) } ?? "—" }
            let sel = selector.map(String.init) ?? "—"
            let decided = movie.map { $0 ? "视频" : "照片" } ?? "未知"
            return "0xD1A6=\(sel) 0xD0A4=\(hex(movieProhibit)) 0xD1F0=\(appMode.map(String.init) ?? "—") → \(decided)（\(source)）"
        }
    }

    /// Decides photo vs movie from the raw signals. LiveViewSelector is the direct lever state;
    /// MovieProhibit bit 13 is the camera's own "live view selector is not movie" condition and
    /// wins when the two disagree (a selector that reads 0 in controller mode is stale).
    /// Body can start preview in video mode only in the controller/remote camera mode (0x90C2).
    /// OpenCine `NikonPropertyBootstrap` intentionally restores PC camera mode only for stills;
    /// `NativeCameraSession.holdRemoteMode` owns host values while movie is active. A video-mode
    /// camera must therefore be allowed to switch from the connection-time PC mode before
    /// StartLiveView. Keep the mode request after a first live-view refusal as a fallback.
    public static func needsRemoteFallback(selector: Int64?, movieProhibit: Int64?, remoteControlRequested: Bool) -> Bool {
        if remoteControlRequested { return false }
        return interpretMode(selector: selector, movieProhibit: movieProhibit)?.movie == true
    }

    public static func interpretMode(selector: Int64?, movieProhibit: Int64?) -> (movie: Bool, source: String)? {
        let selectorValid = selector == 0 || selector == 1
        let leverAtMovie: Bool? = movieProhibit.map { ($0 & (1 << 13)) == 0 }
        if selectorValid, let lever = leverAtMovie {
            if (selector == 1) == lever { return (lever, "LiveViewSelector") }
            return (lever, "MovieProhibit/冲突")
        }
        if let lever = leverAtMovie { return (lever, "MovieProhibit") }
        if selectorValid { return (selector == 1, "LiveViewSelector") }
        return nil
    }

    public func probeMode() -> ModeProbe {
        let selector = rawPropertyValue(Ptp.Props.liveViewSelector)
        let prohibit = rawPropertyValue(Ptp.MOVIE_PROHIBIT)
        let app = rawPropertyValue(Ptp.Props.appMode)
        let decision = NikonCamera.interpretMode(selector: selector, movieProhibit: prohibit)
        return ModeProbe(selector: selector, movieProhibit: prohibit, appMode: app,
                         movie: decision?.movie, source: decision?.source ?? "无信号")
    }

    /// Test seam / convenience: raw LiveViewSelector (0 = photo, 1 = movie), nil when unreadable.
    public func liveViewSelector() -> Int? {
        rawPropertyValue(Ptp.Props.liveViewSelector).map { Int($0) }
    }

    /// Enters Nikon application / controller mode (ChangeApplicationMode 0x9435, param 1).
    /// Z bodies need this for remote control (property writes, movie start) and to clear the
    /// MovieProhibit "not in application mode" condition behind the camera's crossed-out REC
    /// icon. Older bodies without 0x9435 use the ApplicationMode property (0xD1F0 = 1) instead.
    /// Refusals are tolerated: reads and live view still work without controller mode.
    @discardableResult
    public func enterApplicationMode() -> Bool {
        if supports(Ptp.APPLICATION_MODE) {
            if let r = try? session.call(Ptp.APPLICATION_MODE, [1]), r.code == Ptp.OK {
                applicationModeChanged = true
                return true
            }
            // Some bodies expect (mode, 0) — two parameters.
            if let r = try? session.call(Ptp.APPLICATION_MODE, [1, 0]), r.code == Ptp.OK {
                applicationModeChanged = true
                return true
            }
            return false
        }
        guard properties.contains(Ptp.Props.appMode) else { return false }
        guard let p = try? describe(Ptp.Props.appMode), p.writable else { return false }
        do { try setProperty(p, 1) } catch { return false }
        applicationModeChanged = true
        return true
    }

    /// Movie recording spec decoded from MovieRecordScreenSize (0xD0A0): a 64-bit value whose
    /// bits 48-63 hold the frame width, 32-47 the height and 16-23 the frame rate.
    public struct MovieSpec: Equatable {
        public let width: Int
        public let height: Int
        public let fps: Int

        /// Compact label for the info bar: "4K 30p", "1080 60p", "720 30p", …
        public var label: String {
            let short: String
            if width >= 7680 { short = "8K" }
            else if width >= 6000 { short = "6K" }
            else if width >= 3840 { short = "4K" }
            else if width >= 2560 { short = "2.5K" }
            else if width >= 1920 { short = "1080" }
            else if width >= 1280 { short = "720" }
            else { short = "\(width)×\(height)" }
            return "\(short) \(fps)p"
        }
    }

    public var movieSpecSupported: Bool { rawPropertyValue(Ptp.Props.movieRecordScreenSize) != nil }

    public func movieRecordSpec() throws -> MovieSpec? {
        guard let raw = rawPropertyValue(Ptp.Props.movieRecordScreenSize) else { return nil }
        let value = UInt64(bitPattern: raw)
        let width = Int((value >> 48) & 0xFFFF)
        let height = Int((value >> 32) & 0xFFFF)
        let fps = Int((value >> 16) & 0xFF)
        guard width >= 640, width <= 8192, height >= 360, height <= 5000, fps >= 1, fps <= 240 else { return nil }
        return MovieSpec(width: width, height: height, fps: fps)
    }

    /// White balance colour temperature in Kelvin when the body reports one (photo bodies use
    /// 0xD01E, movie mode 0xD21A — whichever is advertised is read).
    public func wbColorTemperature(movie: Bool) -> Int? {
        let code = movie ? Ptp.Props.wbColorTempMovie : Ptp.Props.wbColorTempPhoto
        let other = movie ? Ptp.Props.wbColorTempPhoto : Ptp.Props.wbColorTempMovie
        for c in [code, other] {
            if let value = rawPropertyValue(c), value >= 1500, value <= 15000 { return Int(value) }
        }
        return nil
    }

    // MARK: - White balance (colour temperature + fine-tune offset)

    /// Everything the WB edit panel needs, read in one worker pass.
    public struct WhiteBalanceExtras {
        public let mode: Int64?
        public let kelvin: Int?
        public let kelvinWritable: Bool
        public let kelvinMin: Int
        public let kelvinMax: Int
        public let kelvinStep: Int
        public let tuneAvailable: Bool
        /// Wire grid coordinate (`row·100 + column·2`, UInt16, 612 = centred), nil when the
        /// current mode has no tune or the body reports an off-grid value.
        public let tuneValue: Int?
    }

    /// Fine-tune (bias) property for a white balance mode, matching OpenCine
    /// `WhiteBalanceTint.tuneProperty(forWBModeLabel:photography:)`. Stills use 0xD017…0xD01D
    /// plus 0xD150 (colour temperature) and 0xD15E (Natural auto); movie mode uses
    /// 0xD212…0xD21B plus 0xD23C. Each value is the UInt16 `row·100 + column·2` grid coordinate
    /// encoded by `WhiteBalanceTint` (612 = centre). "Preset" slots have no wired tune property
    /// (OpenCine leaves them nil) and "Flash" has no movie tune code.
    public static func wbTuneCode(mode: Int64, movie: Bool) -> UInt16? {
        if movie {
            switch mode {
            case 0x0002: return 0xD212   // Auto
            case 0x0006: return 0xD213   // Incandescent
            case 0x0005: return 0xD215   // Fluorescent
            case 0x0004: return 0xD216   // Sunny
            case 0x8010: return 0xD218   // Cloudy
            case 0x8011: return 0xD219   // Shade
            case 0x8012: return 0xD21B   // Choose colour temperature
            case 0x8016: return 0xD23C   // Natural auto
            default: return nil
            }
        }
        switch mode {
        case 0x0002: return 0xD017       // Auto
        case 0x0006: return 0xD018       // Incandescent
        case 0x0005: return 0xD019       // Fluorescent
        case 0x0004: return 0xD01A       // Direct sunlight
        case 0x0007: return 0xD01B       // Flash
        case 0x8010: return 0xD01C       // Cloudy
        case 0x8011: return 0xD01D       // Shade
        case 0x8012: return 0xD150       // Tune Colour Temperature
        case 0x8016: return 0xD15E       // Natural light auto
        default: return nil
        }
    }

    /// Wire grid coordinate → operator text in the body's own units ("A1.5 · G0.75",
    /// "B3 · M1.5", "Neutral"); falls back to hex for an off-grid value.
    public static func whiteBalanceTuneText(_ value: Int) -> String {
        WhiteBalanceTint.label(forPropertyValue: value) ?? String(format: "0x%X", value)
    }

    public func whiteBalanceMode(movie: Bool) -> Int64? {
        rawPropertyValue(movie ? Ptp.Props.movieWhiteBalance : Ptp.Props.whiteBalance)
    }

    /// Reads the current WB mode, colour temperature (descriptor range + current K) and the
    /// fine-tune grid value for that mode. Every request is a raw GET_PROP / GET_PROP_DESC so
    /// bodies that do not advertise these vendor properties in GetDeviceInfo still work.
    public func whiteBalanceExtras(movie: Bool) -> WhiteBalanceExtras {
        let mode = whiteBalanceMode(movie: movie)
        let tempCode = movie ? Ptp.Props.wbColorTempMovie : Ptp.Props.wbColorTempPhoto
        var kelvin: Int?
        var kWritable = false
        var kMin = 2500, kMax = 10000, kStep = 100
        if let p = try? describe(tempCode) {
            let v = Int(clamping: p.value)
            if v >= 1000 && v <= 30000 { kelvin = v }
            kWritable = p.writable
            if p.range && p.max > p.min {
                kMin = max(1000, Int(clamping: p.min)); kMax = min(30000, Int(clamping: p.max))
                kStep = p.step > 0 ? Int(clamping: p.step) : 100
            } else if !p.choices.isEmpty, let lo = p.choices.min(), let hi = p.choices.max(), hi > lo {
                kMin = Int(clamping: lo); kMax = Int(clamping: hi)
                kStep = max(1, Int((hi - lo) / Int64(p.choices.count - 1)))
            }
            if kMax <= kMin { kMax = kMin + 100 }
            kStep = max(1, kStep)
        }
        var tuneAvailable = false
        var tuneValue: Int?
        if let mode, let code = NikonCamera.wbTuneCode(mode: mode, movie: movie), let p = try? describe(code) {
            // OpenCine's Android path accepts either an enumerated grid or a range intersecting
            // the 169-point grid (advertised 0–1224); the old 0…168 check rejected real bodies.
            if p.writable, WhiteBalanceTint.descriptorCoversGrid(
                range: p.range, min: p.min, max: p.max, step: p.step, choices: p.choices) {
                let raw = rawPropertyValue(code) ?? p.value
                if WhiteBalanceTint.cells(fromRawValue: raw) != nil {
                    tuneValue = Int(clamping: raw)
                }
                tuneAvailable = true
            }
        }
        return WhiteBalanceExtras(mode: mode, kelvin: kelvin, kelvinWritable: kWritable,
                                  kelvinMin: kMin, kelvinMax: kMax, kelvinStep: kStep,
                                  tuneAvailable: tuneAvailable, tuneValue: tuneValue)
    }

    /// Writes the colour temperature in Kelvin. The body only accepts a K value while its white
    /// balance mode is "Choose colour temperature" (0x8012), so the mode is switched first when
    /// needed. The value is snapped into the descriptor's range/step or nearest enumerated choice.
    public func setColorTemperature(_ kelvin: Int, movie: Bool) throws {
        let modeCode = movie ? Ptp.Props.movieWhiteBalance : Ptp.Props.whiteBalance
        if let mode = rawPropertyValue(modeCode), mode != 0x8012 {
            let mp = try describe(modeCode)
            if mp.accepts(0x8012) { try setProperty(mp, 0x8012) }
        }
        let tempCode = movie ? Ptp.Props.wbColorTempMovie : Ptp.Props.wbColorTempPhoto
        let p = try describe(tempCode)
        guard p.writable else { throw PtpSession.Failure.io("机身报告色温只读") }
        var target = Int64(kelvin)
        if !p.choices.isEmpty {
            target = p.choices.min(by: { abs($0 - target) < abs($1 - target) }) ?? target
        } else if p.range {
            let step = max(1, p.step)
            let clamped = min(p.max, max(p.min, target))
            target = p.min + ((clamped - p.min) / step) * step
        }
        guard p.accepts(target) else {
            throw PtpSession.Failure.io("色温超出机身允许范围（\(p.range ? "\(p.min)–\(p.max)K" : "机身未列出区间")）")
        }
        try setProperty(p, target)
    }

    /// Writes the white balance fine-tune offset: `ab` −6 (B) … +6 (A), `gm` −6 (M) … +6 (G)
    /// grid cells. The wire value is UInt16 `row·100 + column·2` (612 = centre), matching
    /// OpenCine `WhiteBalanceTint.write`.
    /// `mode` overrides the mode read from the body: after writing a colour temperature the body
    /// is in 0x8012 even if a read-back right after the write still shows the previous mode.
    public func setWhiteBalanceTune(ab: Int, gm: Int, movie: Bool, mode modeOverride: Int64? = nil) throws {
        let modeCode = movie ? Ptp.Props.movieWhiteBalance : Ptp.Props.whiteBalance
        let mode: Int64
        if let modeOverride { mode = modeOverride }
        else if let m = rawPropertyValue(modeCode) { mode = m }
        else { throw PtpSession.Failure.io("无法读取当前白平衡模式") }
        guard let code = NikonCamera.wbTuneCode(mode: mode, movie: movie) else {
            throw PtpSession.Failure.io("当前白平衡模式不支持偏移调节")
        }
        let p = try describe(code)
        guard p.writable else { throw PtpSession.Failure.io("当前白平衡模式不支持偏移调节") }
        let value = Int64(WhiteBalanceTint.propertyValue(
            amberBlueCell: min(6, max(-6, ab)), greenMagentaCell: min(6, max(-6, gm))))
        guard p.accepts(value) else { throw PtpSession.Failure.io("机身不接受该偏移值") }
        try setProperty(p, value)
    }

    // MARK: - Movie tone mode / colour space

    public struct MovieTone: Equatable {
        public let mode: Int64?
        public let label: String
        public let colorSpace: String
        /// Extended property the value came from (0x0001_Dxxx), nil for a codec-fixed tone.
        public let code: UInt32?
        public let fixed: Bool
    }

    /// Reads a 4-byte extended Nikon property (`0x0001_Dxxx`) through GetDevicePropValueEx
    /// (0x943B, single parameter = the 32-bit property code). Z bodies keep movie tone modes in
    /// this extended space, which the 16-bit PIMA GET_PROP cannot address.
    public func rawExtendedPropertyValue(_ code: UInt32) -> Int64? {
        // Attempt the Ex read even when GetDevicePropValueEx is not listed in the operation set:
        // some bodies accept it without advertising it. A refusal simply returns nil.
        guard let r = try? session.call(Ptp.Opcodes.getPropValueEx, [code]), r.code == Ptp.OK else { return nil }
        guard !r.data.isEmpty, r.data.count <= 8 else { return nil }
        var v: Int64 = 0
        for i in 0..<r.data.count { v |= Int64(r.data[i]) << (8 * i) }
        return v
    }

    /// Reads and decodes a 4-byte extended Nikon property descriptor (GetDevicePropDescEx 0x943A).
    /// Only a valid descriptor that names the requested property is accepted. Used for the
    /// movie microphone input sensitivity (0x0001D070), which PIMA's 16-bit property API cannot
    /// address. The resulting values/choices drive a camera-reported picker.
    public func describeExtended(_ code: UInt32) throws -> Ptp.ExtendedProperty {
        let reply = try session.call(Ptp.Opcodes.getPropDescEx, [code])
        let data = try reply.requireOk().data
        return try Ptp.ExtendedProperty(data, code: code)
    }

    /// Writes a 4-byte extended Nikon property with SetDevicePropValueEx (0x943C), after
    /// refreshing its descriptor and checking the advertised enum/range. This is the matching
    /// write path for properties read with `describeExtended` (OpenCine NativeCameraSession).
    public func setExtendedProperty(_ code: UInt32, _ value: Int64) throws {
        let descriptor = try describeExtended(code)
        guard descriptor.writable else { throw PtpSession.Failure.io("机身报告该属性只读") }
        guard descriptor.choices.isEmpty || descriptor.choices.contains(value) else {
            throw PtpSession.Failure.io("机身未提供该值")
        }
        // Scalar width in the descriptor (normally 1 byte for mic sensitivity).
        let bytes = try Ptp.scalarBytes(descriptor.type, value)
        let reply = try session.send(Ptp.Opcodes.setPropValueEx, bytes, [code])
        if reply.code == Ptp.BUSY || reply.code == 0xA004 {
            Thread.sleep(forTimeInterval: 0.12)
            let retry = try session.send(Ptp.Opcodes.setPropValueEx, bytes, [code])
            _ = try retry.requireOk()
        } else {
            _ = try reply.requireOk()
        }
    }

    /// Tone mode names / colour space per the Z5II manual: SDR → Rec.709 (BT.709), N-Log →
    /// BT.2020, HLG → BT.2100; R3D NE is fixed at RED Log3G10 (RWG). Raw values: 0 = SDR,
    /// 1 = N-Log, 2 = HLG (1 is proven by MovieLogOutput in OpenCine's ZR probe).
    public static func toneModeNames(_ value: Int64) -> (label: String, colorSpace: String)? {
        switch value {
        case 0: return ("SDR", "Rec.709")
        case 1: return ("N-Log", "BT.2020")
        case 2: return ("HLG", "BT.2100")
        default: return nil
        }
    }

    /// The movie tone mode for the current MovieFileType (0xD0AF):
    /// - R3D NE (codec 0x31) is fixed to Log3G10;
    /// - 8-bit codecs (depth 0x08: H.264, H.265 8-bit) are fixed to SDR / Rec.709;
    /// - otherwise the codec's own extended tone property is read (H.265 10-bit 0x0001D001,
    ///   N-RAW 12-bit 0x0001D028, ProRes 422 HQ 0x0001D000, ProRes RAW HQ 0x0001D029).
    /// Returns nil when the body does not implement the extended read or refuses the property.
    public func movieToneMode(fileType: Int64?) -> MovieTone? {
        guard let fileType else { return nil }
        let codec = CameraReadout.movieCodecByte(fileType)
        let depth = CameraReadout.movieBitDepth(fileType)
        if codec == 0x31 { return MovieTone(mode: nil, label: "Log3G10", colorSpace: "RWG", code: nil, fixed: true) }
        if depth == 0x08 { return MovieTone(mode: nil, label: "SDR", colorSpace: "Rec.709", code: nil, fixed: true) }
        let code: UInt32
        switch codec {
        case 0x01: code = Ptp.ExtendedProps.movieH265ToneMode
        case 0x02: code = Ptp.ExtendedProps.movieNRawToneMode
        case 0x10: code = Ptp.ExtendedProps.movieProResToneMode
        case 0x11: code = Ptp.ExtendedProps.movieProResRawToneMode
        default: return nil
        }
        guard let v = rawExtendedPropertyValue(code), v >= 0, v <= 0xFF,
              let names = NikonCamera.toneModeNames(v) else { return nil }
        return MovieTone(mode: v, label: names.label, colorSpace: names.colorSpace, code: code, fixed: false)
    }

    /// Nikon MTP: the video Picture Control (0xD237) is refused while the recording tone is
    /// N-Log, HLG or RED Log3G10 (R3D NE), and the stills Picture Control (0xD200) is refused
    /// while the stills ToneMode is HLG. The descriptor can still advertise writable / choices,
    /// so the edit panel asks this before offering the picker instead of letting a write fail.
    public static func moviePictureControlLockReason(label: String, colorSpace: String) -> String? {
        switch label {
        case "N-Log", "HLG", "Log3G10":
            return "当前色彩空间为 \(label) · \(colorSpace)，机身不接受优化校准调节；请把视频色调切回 SDR 后再调"
        default:
            return nil
        }
    }

    /// Stills ToneMode (0x0001D01C): 0 = SDR, 2 = HLG. Only HLG locks the Picture Control.
    public static func stillPictureControlLockReason(toneMode: Int64?) -> String? {
        guard toneMode == 2 else { return nil }
        return "照片色调模式为 HLG，机身不接受优化校准调节；请把色调模式切回 SDR 后再调"
    }

    /// nil when the body should accept a Picture Control write; otherwise the reason it won't.
    public func pictureControlLockReason(movie: Bool) -> String? {
        if movie {
            guard let fileType = rawPropertyValue(Ptp.Props.movieFileType),
                  let tone = movieToneMode(fileType: fileType) else { return nil }
            return NikonCamera.moviePictureControlLockReason(label: tone.label, colorSpace: tone.colorSpace)
        }
        return NikonCamera.stillPictureControlLockReason(toneMode: rawExtendedPropertyValue(Ptp.ExtendedProps.toneMode))
    }

    /// Stored names of the custom / cloud Picture Control slots, reused from OpenCine
    /// `NativeCameraSession.readPictureControlNames(video:)`: `GetPicCtrlDataList` (0x9443) when
    /// advertised (or the op list is unknown), else `GetPicCtrlData` (0x90CC) per custom slot.
    /// Nil when the body answers neither, so callers keep the numbered labels.
    public func pictureControlNames(movie: Bool) -> NikonPictureControlNames? {
        let menu: UInt32 = movie ? 1 : 0
        if info.operations.isEmpty || supports(Ptp.Opcodes.getPicCtrlDataList),
           let r = try? session.call(Ptp.Opcodes.getPicCtrlDataList, [0xFFFF_FFFF, menu]),
           r.code == Ptp.OK, let names = NikonPictureControlNames.parseList(Data(r.data)) {
            return names
        }
        guard supports(Ptp.Opcodes.getPicCtrlData) else { return nil }
        var found: [UInt16: String] = [:]
        for item in NikonPictureControlNames.customItems {
            // p2 0 = current values; the menu parameter is optional, so photo leaves it out.
            let params: [UInt32] = movie ? [UInt32(item), 0, menu] : [UInt32(item), 0]
            guard let r = try? session.call(Ptp.Opcodes.getPicCtrlData, params), r.code == Ptp.OK,
                  let name = NikonPictureControlNames.registrationName(inDataSet: Data(r.data)) else { continue }
            found[item] = name
        }
        return NikonPictureControlNames(names: found)
    }

    // MARK: - Properties

    public func describe(_ code: UInt16) throws -> Ptp.Property {
        // Ask the body directly instead of trusting the advertised property list: several Nikon
        // bodies expose movie / vendor properties (0xD1A8 shutter, 0xD1A9 aperture, 0xD1AA ISO,
        // 0xD237 picture control, …) that GetDeviceInfo + GetVendorPropCodes do not list, and
        // gating on that list is why video-mode adjustments could be read but not edited.
        if code == 0 { throw PtpSession.Failure.io("当前拍摄模式下不支持此参数") }
        let p = try Ptp.Property(session.call(Ptp.GET_PROP_DESC, [UInt32(code)]).requireOk().data)
        if p.code != code { throw PtpSession.Failure.io("属性响应不匹配") }
        return p
    }

    public func setProperty(_ p: Ptp.Property, _ value: Int64) throws {
        // Refresh writable state before writing: camera mode may have changed. A refusal of the
        // refresh itself is tolerated when the descriptor the panel loaded still allows the value
        // (Nikon bodies occasionally answer Device Busy / stale descriptors to GET_PROP_DESC right
        // after a live-view frame); a body that explicitly reports the property read-only still
        // blocks the write.
        let current: Ptp.Property
        do {
            current = try describe(p.code)
        } catch {
            if session.isClosed { throw error }
            guard p.writable, p.accepts(value) else { throw error }
            log("属性 \(Ptp.hex(p.code)) 刷新描述符失败，沿用面板读数 type=0x\(String(p.type, radix: 16, uppercase: true)) value=0x\(String(UInt64(bitPattern: value), radix: 16, uppercase: true))")
            current = p
        }
        var target = current
        if !current.accepts(value) {
            if !current.writable {
                throw PtpSession.Failure.io("机身报告 \(Ptp.hex(p.code)) 当前只读（\(Ptp.responseMessage(0x200F))）")
            }
            // The refreshed descriptor says writable but its value list rejected a value from the
            // list the same property advertised when the panel opened. Trust the loaded descriptor
            // and let the body judge the value; otherwise report the value, not a generic failure.
            guard p.writable, p.accepts(value) else {
                let hex = String(UInt16(truncatingIfNeeded: value), radix: 16, uppercase: true)
                throw PtpSession.Failure.io("机身不接受该值（\(Ptp.hex(p.code)) = 0x\(hex)）")
            }
            log("属性 \(Ptp.hex(p.code)) 新描述符未列该值，沿用面板描述符写入")
            target = p
        }
        let bytes = try Ptp.scalarBytes(target.type, value)
        // Device Busy (0x2019) / Invalid Status (0xA004) right after a live-view frame is transient:
        // retry a couple of times before reporting the refusal. Other camera refusals are final.
        for attempt in 0..<3 {
            let reply = try session.send(Ptp.SET_PROP, bytes, [UInt32(target.code)])
            if reply.code == Ptp.OK { return }
            if reply.code == Ptp.BUSY || reply.code == 0xA004 {
                if attempt < 2 {
                    Thread.sleep(forTimeInterval: attempt == 0 ? 0.09 : 0.18)
                    continue
                }
            }
            throw PtpSession.Failure.camera(code: reply.code)
        }
        throw PtpSession.Failure.io("写入 \(Ptp.hex(target.code)) 未收到相机响应")
    }

    public func restoreApplicationMode() throws {
        // Called only after a confirmed movie-complete event, never on a blind disconnect.
        if !applicationModeChanged || recording != .stopped { return }
        if supports(Ptp.APPLICATION_MODE) { _ = try session.call(Ptp.APPLICATION_MODE, [0]).requireOk() }
        else if let original = originalAppMode { try writeByteProperty(Ptp.APP_MODE_PROP, original) }
        applicationModeChanged = false
    }

    /// True when the only live-view prohibition is bit 15 (a capture still being processed) —
    /// the state OpenCine's `NikonLiveViewProhibition.clearsByItself` waits out.
    public static func liveViewProhibitClearsByItself(_ mask: Int64) -> Bool {
        mask == (1 << 15)
    }

    /// Decodes a prohibition bitfield into operator copy. `movie == true` is
    /// `MovieRecProhibitionCondition` (0xD0A4, Z5II layout per OpenCine `NikonRecordProhibition`);
    /// `movie == false` is `LiveViewProhibitionCondition` (0xD1A4), whose documented bits are
    /// 2 sequence error, 8 battery exhausted, 15 shooting in progress, 17 temperature,
    /// 28 lens / mount-adapter problem (OpenCine `NikonLiveViewProhibition`).
    public static func prohibitMessage(_ mask: Int64, _ movie: Bool) -> String {
        var reasons = [String]()
        if movie {
            let bits = [0, 1, 2, 3, 10, 11, 12, 13, 14, 18, 19, 20]
            let messages = [
                "未插入存储卡", "存储卡错误", "存储卡未格式化", "存储卡已满", "已经在录像",
                "存储卡写保护", "请退出取景放大", "请将机身拨杆切至视频", "未进入应用控制模式",
                "拍摄序列错误", "镜头错误或警告", "当前编码格式需要更高速存储卡",
            ]
            for i in 0..<bits.count where (mask & (1 << Int64(bits[i]))) != 0 { reasons.append(messages[i]) }
        } else {
            if mask & (1 << 2) != 0 { reasons.append("拍摄序列不允许开启监看") }
            if mask & (1 << 8) != 0 { reasons.append("相机电池电量耗尽") }
            if mask & (1 << 15) != 0 { reasons.append("相机正在处理拍摄，请稍候重试") }
            if mask & (1 << 17) != 0 { reasons.append("相机温度过高，无法开启监看") }
            if mask & (1 << 28) != 0 { reasons.append("镜头或卡口转接环异常") }
        }
        return (reasons.isEmpty ? "请检查机身提示" : reasons.joined(separator: "；"))
            + String(format: " [0x%08llX]", UInt64(bitPattern: mask))
    }
}
