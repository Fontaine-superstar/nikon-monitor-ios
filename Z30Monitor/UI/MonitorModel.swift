import Foundation
import SwiftUI
import Combine
import ImageCaptureCore
import CoreGraphics
import ImageIO

/// Focus-peaking mark colour (spec: 黑 / 白 / 红 / 绿 / 蓝).
enum PeakingColor: String, CaseIterable, Identifiable {
    case black = "黑", white = "白", red = "红", green = "绿", blue = "蓝"
    var id: String { rawValue }
    var title: String { rawValue }
    /// Painted RGB in the Metal shader (linear sRGB [0…1]).
    var rgb: (r: Float, g: Float, b: Float) {
        switch self {
        case .black: return (0.02, 0.02, 0.02)
        case .white: return (0.98, 0.96, 0.90)
        case .red: return (1.0, 0.18, 0.15)
        case .green: return (0.15, 0.95, 0.35)
        case .blue: return (0.20, 0.52, 1.0)
        }
    }
}

/// Zebra stripe slope: ↗ (rising) or ↘ (falling) diagonals.
enum ZebraDirection: String, CaseIterable, Identifiable {
    case rising = "↗", falling = "↘"
    var id: String { rawValue }
    var title: String { rawValue }
    var shaderValue: Float { self == .rising ? 0 : 1 }
}

/// Aspect-ratio reference guide over the live frame (spec list, duplicates removed).
enum AspectGuide: String, CaseIterable, Identifiable {
    case none = "关闭"
    case r1x1 = "1:1"
    case r2_76 = "2.76:1"
    case r2_4 = "2.4:1"
    case r2_39 = "2.39:1"
    case r2_35 = "2.35:1"
    case r2 = "2:1"
    case r1_85 = "1.85:1"
    case r14_9 = "14:9"
    case r4_3 = "4:3"
    case r4_5 = "4:5"
    case r9_16 = "9:16"

    var id: String { rawValue }
    var title: String { rawValue }
    var ratio: CGFloat? {
        switch self {
        case .none: return nil
        case .r1x1: return 1
        case .r2_76: return 2.76
        case .r2_4: return 2.4
        case .r2_39: return 2.39
        case .r2_35: return 2.35
        case .r2: return 2
        case .r1_85: return 1.85
        case .r14_9: return 14.0 / 9.0
        case .r4_3: return 4.0 / 3.0
        case .r4_5: return 4.0 / 5.0
        case .r9_16: return 9.0 / 16.0
        }
    }
}

/// The app's brain: port of MainActivity's worker/tick/state-machine logic onto Combine + a single
/// serial USB worker. Every camera command runs on `worker`; UI state is published on main.
///
/// Safety invariants carried over verbatim:
/// - disconnect / background release never sends EndLiveView, EndMovie or mode changes;
/// - capture is never retried after an ambiguous failure;
/// - a generation counter invalidates in-flight work when the connection changes.
@MainActor
final class MonitorModel: ObservableObject {
    // MARK: - Published UI state
    @Published var connectionTitle = "USB 未连接"
    @Published var connectionDetail = "相机 USB 模式请选择 MTP/PTP"
    @Published var notice = "相机画面将在连接后显示"
    @Published var statusTitle = ""
    @Published var statusDetail = ""
    @Published var cameraModel = "相机"
    @Published var connected = false
    @Published var connecting = false
    /// True when iOS denied ImageCaptureCore camera access; the center card then offers Settings.
    @Published var cameraDenied = false
    @Published var busy = false
    @Published var rapidActive = false
    /// True once a live camera frame has arrived (live view is producing frames).
    @Published var hasFrame = false
    /// True while the bundled standby photo is shown in the frame area (launch, disconnected,
    /// after EndLive, protection transfer).
    @Published var standby = false
    /// True from a successful StartLive until EndLive / disconnect; drives the top prompt.
    @Published var monitoring = false
    @Published var recording = NikonCamera.Recording.unknown {
        didSet {
            if recording == .recording {
                if recordingSince == nil { recordingSince = Date() }
            } else if recording != .startAccepted && recording != .stopAccepted {
                if recordingSince != nil { recordingSince = nil }
            }
            // Stamp the moment a pending state was entered, so the mode probe can tell a state
            // that is merely waiting for the body from one that is stuck (see onModeProbe).
            if recording != oldValue {
                pendingSince = (recording == .startAccepted || recording == .stopAccepted) ? Date() : nil
            }
        }
    }
    @Published var recordingSince: Date?
    /// When `recording` entered .startAccepted / .stopAccepted; nil when settled.
    private var pendingSince: Date?
    @Published var readings = [CameraReadout: String]()
    /// Photo / movie mode. Driven only by the camera's own ApplicationMode property (0xD1F0):
    /// the app never switches it, the user flips the camera's photo / movie switch.
    @Published var videoMode = false
    /// True once the body has reported its current photo / movie mode.
    @Published var appModeKnown = false
    /// Live monitor frame rate (decoded frames shown per second).
    @Published var liveFps: Double = 0
    /// White balance colour temperature reported by the body (Kelvin), when available.
    @Published var wbKelvin: Int?
    /// Current movie recording spec reported by MovieRecordScreenSize (0xD0A0), e.g. "4K 30p".
    @Published var movieSpecLabel: String?
    /// Current video file type decoded from MovieFileType (0xD0AF), e.g. "H.265 10bit MOV".
    @Published var movieFormatLabel: String?
    /// Current movie tone mode / colour space, e.g. "N-Log · BT.2020" or "SDR · Rec.709".
    @Published var movieToneLabel: String?
    /// Stills Picture Control name read while in video mode, used when the movie Picture Control
    /// is "同拍照" (follow the stills setting) so the top bar can show the real name.
    @Published var photoPictureLabel: String?

    /// Extra continuous-drive settings read from the body while the drive dial is open
    /// (速度设置 / 连拍张数), shown as a second dial column in the p2 popup when available.
    struct DriveExtra: Identifiable, Equatable {
        let id: String
        let code: UInt16
        let title: String
        let labels: [String]
        let values: [Int64]
        var selected: Int
    }
    @Published var driveExtras: [DriveExtra] = []

    // White-balance edit panel state (colour temperature + fine-tune offset)
    @Published var wbKelvinWritable = false
    @Published var wbKelvinMin = 2500
    @Published var wbKelvinMax = 10000
    @Published var wbKelvinStep = 100
    @Published var wbTuneAvailable = false
    /// White-balance fine-tune wire coordinate (`row·100 + column·2`, UInt16, 612 = centre),
    /// decoded through `WhiteBalanceTint.cells(fromPropertyValue:)`.
    @Published var wbTuneValue: Int? = nil
    /// Bumped after a confirmed colour-temperature / tune write so the panel snaps its sliders to
    /// the values read back from the body.
    @Published var wbWriteRevision = 0
    @Published var frameMetrics = ""
    @Published var frameStalledSeconds: Int?
    @Published var toast: String?
    @Published var alert: CameraAlert?
    @Published var hudEnabled = true {
        didSet { readoutRevision += 1 }
    }
    @Published var touchEnabled = true
    @Published var fullScreen = false

    // MARK: - On-screen element switches (设置 → 辅助监看)

    /// The five items that can be drawn over the live picture. Each switch turns the WHOLE item
    /// off — the view is not rendered at all — rather than blanking its graphics or text while it
    /// keeps occupying its place. All default to on, which is the behaviour before these existed.
    enum OverlayItem: String, CaseIterable, Identifiable {
        case topBar, bottomTiles, statusBadges, afBrackets, splitHandle
        var id: String { rawValue }
        var title: String {
            switch self {
            case .topBar: return "顶部信息条"
            case .bottomTiles: return "底部信息块"
            case .statusBadges: return "状态徽标"
            case .afBrackets: return "AF 对焦框"
            case .splitHandle: return "分屏分割线"
            }
        }
        var subtitle: String {
            switch self {
            case .topBar: return "焦距 · 快门 · 光圈 · ISO · WB · 时间码"
            case .bottomTiles: return "波形图 · 直方图 · 剩余张数 · 格式 · 麦克风"
            case .statusBadges: return "录像计时 · 画面卡顿提示"
            case .afBrackets: return "相机回报的对焦区域"
            case .splitHandle: return "LUT 原画对比的分界线"
            }
        }
        private var defaultsKey: String { "overlay." + rawValue }
    }

    /// Which of the five items are switched off. A set so the views can test membership directly.
    @Published var hiddenOverlays: Set<OverlayItem> = []

    /// Whether `item`'s switch is on, as stored (defaults to true when never set).
    static func overlayStoredOn(_ item: OverlayItem) -> Bool {
        UserDefaults.standard.object(forKey: "overlay." + item.rawValue) as? Bool ?? true
    }

    /// True when `item` should be drawn over the picture. Off items live in `hiddenOverlays`,
    /// which is restored from UserDefaults on launch.
    func overlayShown(_ item: OverlayItem) -> Bool { !hiddenOverlays.contains(item) }

    /// Flips one item's switch and persists it (one key per item, all defaulting to on).
    func toggleOverlay(_ item: OverlayItem) {
        let nowHidden = !hiddenOverlays.contains(item)
        if nowHidden { hiddenOverlays.insert(item) } else { hiddenOverlays.remove(item) }
        UserDefaults.standard.set(!nowHidden, forKey: "overlay." + item.rawValue)
    }

    // Lens / storage card / flash (polled from the body)
    @Published var focalLengthMM: Int?
    @Published var cardFreeBytes: Int64?
    @Published var cardTotalBytes: Int64?
    /// `FreeSpaceInImages` from GetStorageInfo: real remaining still frames reported by the body.
    @Published var cardFreeImages: Int?
    /// True while a held shutter burst loop is running (photo mode, continuous drive).
    @Published var burstHolding = false
    @Published var flashOn = false
    /// nil = not queried yet, true = flash mode writable, false = body has no flash setting.
    @Published var flashSupported: Bool?
    @Published var flashBusy = false

    /// Shutter key behaviour: take a photo / toggle movie, or grab the current frame as a still.
    enum ShutterMode { case capture, still }
    @Published var shutterMode: ShutterMode = .capture

    // Monitor effects (mirrors MainActivity fields)
    @Published var histogram = true {
        didSet { if histogram != oldValue { refreshScopes() } }
    }
    @Published var waveform = true {
        didSet { if waveform != oldValue { refreshScopes() } }
    }
    @Published var peaking = false
    @Published var zebra = false
    @Published var zebraThreshold = 95
    @Published var falseColor = false
    @Published var grid = 0          // 0, 3, 4
    @Published var mirror = false
    @Published var zoom2x = false
    // Landscape spec: assist / composition / aspect guidance (see PDF "Nikon monitor UI设计规范")
    @Published var peakingColor: PeakingColor = .red
    @Published var peakingStrength = 60      // 0…100
    @Published var zebraDirection: ZebraDirection = .rising
    @Published var levelEnabled = false
    @Published var crosshair = false
    @Published var centerDot = false
    @Published var aspectGuide: AspectGuide = .none

    // LUT state
    @Published var activeLut: LutLibrary.Entry?
    /// LUT preview is always on (the preview switch is hidden): a chosen LUT always grades the frame.
    @Published var lutEnabled = true
    @Published var lutStrength = 100
    @Published var lutSplit = false
    @Published var lutSplitPos: Float = 0.5
    @Published var lutCategory: LutCategory = .all
    @Published var lutLoading = false
    @Published var showLutPanel = false

    // Media page (left rail 媒体): objects on the camera card and their decoded thumbnails.
    struct MediaPreview: Identifiable {
        let info: Ptp.ObjectInfo
        var id: UInt32 { info.handle }
        var image: CGImage?
        var loading: Bool
        var message: String?
    }
    @Published var mediaItems: [Ptp.ObjectInfo] = []
    @Published var mediaThumbnails: [UInt32: CGImage] = [:]
    @Published var mediaLoading = false
    @Published var mediaNotice = ""
    @Published var mediaPreview: MediaPreview?
    /// Storage slots the body reports as inserted (one per card; two on a dual-slot body).
    @Published var mediaStorages: [NikonCamera.StorageSlot] = []
    /// The card the media page is listing; nil means "all cards" (before any enumeration, or
    /// a single-slot body where there is nothing to switch).
    @Published var mediaStorageId: UInt32?

    // Scopes / focus overlay
    @Published var scopes: ScopeAnalyzer.Snapshot?
    @Published var focusGeometry: LiveFrame.Focus?

    /// Latest decoded frame for SwiftUI overlays (grid, AF brackets, scopes) and for 存帧.
    @Published var currentImage: CGImage?
    var currentPixels: (pixels: [UInt8], width: Int, height: Int)?
    /// Set by `ContentView` once the Metal renderer exists; receives each decoded frame directly.
    private weak var _renderer: MonitorRenderer?
    var renderer: MonitorRenderer? {
        get { _renderer }
        set {
            _renderer = newValue
            // The standby photo was shown before the renderer existed: push it now.
            if let px = currentPixels { newValue?.enqueue(pixels: px.pixels, width: px.width, height: px.height) }
        }
    }

    let log = DiagnosticLog()
    let lutLibrary = LutLibrary()
    let browser = CameraBrowser()

    struct CameraAlert: Identifiable {
        let id = UUID()
        let title: String
        let message: String
    }

    enum Phase { case idle, connected, streaming, protection }

    // MARK: - Private state
    private var worker = DispatchQueue(label: "dev.local.z30monitor.worker", qos: .userInitiated)
    /// JPEG decode + scope analysis run here, off the USB worker, so the next `GetLiveViewImage`
    /// round trip starts while the previous frame is still being decoded (OpenCine
    /// `NikonLiveViewPump`: "start N+1 before picture decode of N"). PTP itself stays strictly
    /// serialized on `worker` — only this queue is allowed to touch the session.
    private let decodeQueue = DispatchQueue(label: "dev.local.z30monitor.decode", qos: .userInitiated)
    private var session: PtpSession?
    private var camera: NikonCamera?
    private var monitorProbe: MonitorProbe?
    private var protectedTransfer: ProtectedTransfer?
    private var transport: ICPtpTransport?
    private var deviceConnection: ICDeviceConnection?
    private var phase: Phase = .idle
    private var streaming = false
    private var generation = 0
    var readoutRevision = 0
    /// Upper bound on preview frames per second. The body serves a fresh 640×424 frame for every
    /// `GetLiveViewImage`, so this is only a ceiling: the loop never idles below it (it pulls the
    /// next frame as soon as the previous transfer finished). 10 used to be the default, which
    /// measured 9.4–9.8 fps on a Z body and looked choppy.
    static let defaultFps = 60
    private var targetFps = MonitorModel.defaultFps
    private var nextFrame: Int64 = 0
    private var lastEvents: Int64 = 0
    private var lastScopeAt: Int64 = 0
    private var nextProtectionStep: Int64 = 0
    private var frameFailures = 0
    private var foreground = true
    private var framesInSample = 0
    private var rateStart: Int64 = 0
    private var lastFrameAt: Int64 = 0
    private var displayedFps: Double = 0
    private var lastFeedDiag = ""
    private var lastFeedDiagFps: Double = 0
    private var lastFeedDiagRtt: Double = 0
    /// One frame at most is being decoded. Claimed on `worker` right before a pull, released on
    /// `decodeQueue` the moment decoding is over (publication to the main queue does not hold it).
    /// Guarded by `imagePendingLock` because both queues touch it.
    private var imagePending = false
    private let imagePendingLock = NSLock()
    /// Monotonic sequence of frames pulled off the wire (worker writes under `imagePendingLock`)
    /// and of the newest frame actually shown (`publishedSequence`, main thread only). A decoded
    /// frame is published only when it is newer than what is on screen, so a frame left over from
    /// before a reconnect can never replace the live picture.
    private var frameSequence: UInt64 = 0
    private var publishedSequence: UInt64 = 0
    private var scopeAnalyzer = ScopeAnalyzer()
    // Extras polling (worker queue only)
    private var nextControlPollAt: Int64 = 0
    private var controlPollCursor = 0
    private var lastExtrasAt: Int64 = 0
    private var lastStorageAt: Int64 = 0
    private var extrasUnsupportedFocal = false
    private var extrasUnsupportedFlash = false
    private var storageMisses = 0
    private var extrasUnsupportedWbTemp = false
    private var extrasUnsupportedMovieSpec = false
    private var lastModeAt: Int64 = 0
    private var lastAppMode: Int?
    private var modeUnsupportedLogged = false
    private var lastModeDiag = ""
    private var movieSpecMisses = 0
    private var wbTempMisses = 0
    private var focalMisses = 0
    private var movieFormatMisses = 0
    private var lastToneDiag = ""
    /// Last MovieProhibit bit 10 ("already recording") seen by the mode probe.
    private var recMaskFlag = false
    private var standbyImage: CGImage?
    private var timerCancellable: AnyCancellable?

    // Automatic connection (no manual confirmation): a camera found by the browser is opened and
    // live view is started straight away. Only an explicit "断开相机" in Settings keeps the app
    // disconnected while the body stays plugged in.
    private var userDisconnected = false
    private var autoConnectFailures = 0
    private var autoConnectScheduled = false
    private var autoConnectPollCount = 0

    static func now() -> Int64 { Int64(DispatchTime.now().uptimeNanoseconds / 1_000_000) }

    init() {
        browser.onChange = { [weak self] in self?.browserDevicesChanged() }
        // Restore LUT settings (SharedPreferences "monitor-lut" in the Android app).
        let d = UserDefaults.standard
        lutStrength = min(100, max(0, d.integer(forKey: "lut.strength") == 0 ? 100 : d.integer(forKey: "lut.strength")))
        // LUT preview is always on; ignore any legacy "off" value saved by older builds.
        lutEnabled = true
        lutSplit = d.bool(forKey: "lut.split")
        lutSplitPos = min(0.92, max(0.08, d.float(forKey: "lut.splitPos") == 0 ? 0.5 : d.float(forKey: "lut.splitPos")))
        lutCategory = LutCategory(rawValue: d.string(forKey: "lut.category") ?? "") ?? .all
        // Restore which on-screen items are switched off (see OverlayItem).
        hiddenOverlays = Set(OverlayItem.allCases.filter { !MonitorModel.overlayStoredOn($0) })
        zebraThreshold = d.object(forKey: "zebra") as? Int ?? 95
        // The old builds saved the Android app's 5 / 10 / 20 choice under "fps" (there is no UI for
        // it any more). Those values were a throttle, not a capability: migrate them once to the
        // new ceiling so an upgraded install does not stay at 10 fps.
        let savedFps = d.object(forKey: "fps") as? Int ?? 0
        if savedFps >= 60 {
            targetFps = savedFps
        } else {
            if savedFps != 0 { log.add("帧率上限: \(savedFps) → \(MonitorModel.defaultFps) fps（旧设置为节流值，已迁移）") }
            targetFps = MonitorModel.defaultFps
            d.set(targetFps, forKey: "fps")
        }
        if let saved = d.string(forKey: "lut.file"), !saved.isEmpty {
            restoreLut(id: saved)
        }
        #if DEBUG
        // Screenshot aids for the monitor effects (simctl cannot tap the assist popups):
        //   -debugPeaking sets focus peaking on, -debugFalseColor sets false colour on.
        let args = ProcessInfo.processInfo.arguments
        if args.contains("-debugPeaking") { peaking = true }
        if args.contains("-debugFalseColor") { falseColor = true }
        #endif
        log.add("Nikon Monitor \(MonitorModel.appVersionString) (iOS) / \(UIDeviceName()) / \(ProcessInfo.processInfo.operatingSystemVersionString)")
        // 500 ms UI ticker (refreshFrameStatus in MonitorScreen).
        timerCancellable = Timer.publish(every: 0.5, on: .main, in: .common)
            .autoconnect()
            .sink { [weak self] _ in self?.refreshFrameStatus() }
        // Launch straight into the main monitor UI with the standby photo.
        enterStandby()
    }

    private func UIDeviceName() -> String {
        return UIDevice.current.name
    }

    // MARK: - Connection

    var canStartPreview: Bool { connected && !busy && !rapidActive && !monitoring }
    /// True when either a live frame or the standby photo is on screen.
    var hasDisplay: Bool { hasFrame || standby }

    func connectTapped() {
        if connected {
            alert = CameraAlert(title: "断开手机监看？",
                                message: "不会发送停止录像指令。若机身正在录像，请在相机上确认录制和保存状态。")
            return
        }
        guard !connecting else { return }
        connecting = true
        cameraDenied = false
        userDisconnected = false
        autoConnectFailures = 0
        notice = "正在连接相机…"
        setStatus("正在连接 USB", "如弹出授权窗口，请允许访问相机")
        // (Re)start discovery: iOS does not surface a camera plugged in while the browser was stopped,
        // and the control-authorization prompt can only appear once the app is active. resetIfDenied
        // lets a previously auto-denied request (e.g. old build without NSCameraUsageDescription)
        // present the system prompt again.
        browser.start(resetIfDenied: true)
        log.add("连接: 授权=\(browser.authorizationText) 浏览=\(browser.isBrowsing ? "是" : "否")")
        // Up to 20 s: the user may need time to read and accept the system permission alert.
        waitForCamera(attempts: 80)
    }

    /// Polls the browser for up to ~20 s so a just-attached camera (and the system permission
    /// prompt) has time to resolve before reporting "not found".
    private func waitForCamera(attempts left: Int) {
        let g = generation
        if g != generation { return }
        if !connecting && !browser.authorizationDenied { return }
        if browser.authorizationDenied {
            connecting = false
            cameraDenied = true
            log.add("连接失败: 相机访问未授权（\(browser.authorizationText)），浏览器: \(browser.status)")
            setStatus("相机访问被拒绝", "请在 设置 > 隐私与安全性 > 相机 中允许 Nikon Monitor")
            notice = "需要相机访问权限\n请在系统设置中允许 Nikon Monitor 访问相机"
            alert = CameraAlert(title: "需要相机访问权限",
                                message: "请到 iPhone「设置 > 隐私与安全性 > 相机」中打开 Nikon Monitor 的开关，然后回到这里重新连接。")
            return
        }
        if left <= 0 {
            connecting = false
            for d in browser.devices {
                log.add("USB vid=\(Ptp.hex(UInt16(truncatingIfNeeded: d.usbVendorID))) pid=\(Ptp.hex(UInt16(truncatingIfNeeded: d.usbProductID))) name=\(d.name ?? "?") transport=\(d.transportType ?? "?")")
            }
            log.add("连接失败: 20 秒内未枚举到 USB 相机（授权=\(browser.authorizationText) 浏览器=\(browser.status)）")
            setStatus("未发现尼康 USB 相机", "请用数据线连接相机，并检查相机 MTP/PTP 设置")
            notice = "未发现相机\n请确认数据线支持数据传输、相机 USB 模式为 MTP/PTP"
            alert = CameraAlert(title: "连接 Z30", message: MonitorModel.helpText)
            return
        }
        let cameras = browser.cameras
        guard !cameras.isEmpty else {
            DispatchQueue.main.asyncAfter(deadline: .now() + 0.25) { [weak self] in self?.waitForCamera(attempts: left - 1) }
            return
        }
        log.add("发现 \(cameras.count) 台相机: \(cameras.map { "\($0.name ?? "?") [\(Ptp.hex(UInt16(truncatingIfNeeded: $0.usbVendorID))):\(Ptp.hex(UInt16(truncatingIfNeeded: $0.usbProductID)))]" }.joined(separator: ", "))")
        // Multi-camera: pick the first Nikon; the Z30 use-case is a single device.
        let pick = cameras.count == 1 ? cameras[0]
            : cameras.first { ($0.name ?? "").lowercased().contains("nikon") || ($0.name ?? "").lowercased().contains("z 30") } ?? cameras[0]
        open(pick)
    }

    private func browserDevicesChanged() {
        if browser.authorizationDenied {
            cameraDenied = true
            if connecting, !connected {
                connecting = false
                notice = "需要相机访问权限\n请在系统设置中允许 Nikon Monitor 访问相机"
                setStatus("相机访问被拒绝", "请在 设置 > 隐私与安全性 > 相机 中允许 Nikon Monitor")
            }
            return
        }
        cameraDenied = false
        if browser.cameras.isEmpty {
            // Cable unplugged (or no camera yet): forget earlier failures / an explicit disconnect
            // so the next plug-in is picked up automatically.
            autoConnectFailures = 0
            userDisconnected = false
        }
        guard !connected, !connecting else { return }
        if let c = browser.cameras.first {
            setStatus("发现 \(c.name ?? "相机")", "正在自动连接…")
            autoConnect()
        }
    }

    /// Opens the attached Nikon body straight away (no "连接相机" tap): called when the browser
    /// reports a camera, when the app returns to the foreground and by the retry timer.
    private func autoConnect() {
        guard foreground, !connected, !connecting, !cameraDenied, !userDisconnected, !pickingDocument else { return }
        let cameras = browser.cameras
        guard !cameras.isEmpty else { return }
        let pick = cameras.count == 1 ? cameras[0]
            : cameras.first { ($0.name ?? "").lowercased().contains("nikon") || ($0.name ?? "").lowercased().contains("z 30") } ?? cameras[0]
        log.add("自动连接: \(pick.name ?? "相机")")
        open(pick)
    }

    /// Retries an automatic connection a few times with a growing delay (e.g. the body was still
    /// waking up, or the system camera-permission prompt had not been answered yet).
    private func scheduleAutoRetry() {
        guard foreground, !connected, !connecting, !userDisconnected, autoConnectFailures < 4, !autoConnectScheduled else { return }
        autoConnectFailures += 1
        autoConnectScheduled = true
        let delay = 1.5 * Double(autoConnectFailures)
        log.add("将在 \(String(format: "%.1f", delay)) 秒后自动重试连接（第 \(autoConnectFailures) 次）")
        DispatchQueue.main.asyncAfter(deadline: .now() + delay) { [weak self] in
            guard let self else { return }
            self.autoConnectScheduled = false
            guard self.foreground, !self.connected, !self.connecting, !self.userDisconnected, !self.cameraDenied else { return }
            self.autoConnect()
        }
    }

    /// Polls the browser for a few seconds after returning to the foreground: `browser.start()`
    /// may not emit a device-added callback when the camera was already enumerated before the app
    /// was backgrounded.
    private func pollForCamera() {
        guard foreground, !connected, !connecting, !userDisconnected, !cameraDenied, autoConnectPollCount < 16 else { return }
        if !browser.cameras.isEmpty { autoConnect(); return }
        autoConnectPollCount += 1
        DispatchQueue.main.asyncAfter(deadline: .now() + 0.4) { [weak self] in
            guard let self, self.foreground, !self.connected, !self.connecting else { return }
            self.pollForCamera()
        }
    }

    /// Opens this app's row in iOS Settings (used after camera authorization was denied).
    func openSystemSettings() {
        guard let url = URL(string: UIApplication.openSettingsURLString) else { return }
        UIApplication.shared.open(url)
    }

    private func open(_ device: ICCameraDevice) {
        connecting = true
        notice = "正在连接相机…"
        setStatus("正在连接 USB", "如弹出授权窗口，请允许访问相机")
        let g = generation
        let conn = ICDeviceConnection(device: device)
        deviceConnection = conn
        conn.onRemoved = { [weak self] in
            Task { @MainActor in self?.disconnect(title: "数据线已断开", detail: "若相机正在录像，请在机身确认 REC 和存储状态") }
        }
        conn.onEvent = { [weak self] data in self?.transport?.enqueueEvent(data) }
        conn.open { [weak self] result in
            guard let self, g == self.generation else { return }
            switch result {
            case .success:
                self.worker.async {
                    guard g == self.generation, self.foreground else { return }
                    do {
                        let t = ICPtpTransport(device: device)
                        t.onLog = { line in self.log.add("IC: \(line)") }
                        let s = PtpSession(t, { line in self.log.add(line) }, { g == self.generation && (self.foreground || self.pickingDocument) })
                        // ImageCaptureCore already opened the PTP session; never send OpenSession again.
                        s.usesExternalSession = true
                        let cam = try NikonCamera(s, { line in self.log.add(line) })
                        self.log.add("会话就绪: \(cam.info.manufacturer) \(cam.info.model) ops=\(cam.info.operations.count) props=\(cam.properties.count)")
                        // Enter Nikon application / controller mode once per session: Z bodies
                        // need it for remote property writes and movie start, and it clears the
                        // MovieProhibit "not in application mode" condition that shows the
                        // crossed-out REC icon on the camera (and disables movie recording).
                        let appModeOK = cam.enterApplicationMode()
                        let firstProbe = cam.probeMode()
                        self.log.add("应用模式: \(appModeOK ? "已进入" : "机身未接受")；\(firstProbe.summary)")
                        self.resetExtrasPolling()
                        let probe = MonitorProbe(cam)
                        Task { @MainActor in
                            guard g == self.generation, self.foreground else { return }
                            self.transport = t; self.session = s; self.camera = cam; self.monitorProbe = probe
                            self.connected = true; self.connecting = false
                            self.cameraModel = cam.info.model
                            self.setStatus("\(cam.info.model) 已连接", "拍照／视频请在机身切换")
                            self.notice = "相机已连接"
                            self.phase = .connected
                            self.videoMode = false; self.appModeKnown = false; self.liveFps = 0; self.wbKelvin = nil
                            self.movieSpecLabel = nil; self.movieFormatLabel = nil; self.movieToneLabel = nil
                            self.photoPictureLabel = nil
                            self.wbTuneAvailable = false; self.wbTuneValue = nil
                            self.cardFreeImages = nil; self.cardFreeBytes = nil; self.cardTotalBytes = nil
                            self.autoConnectFailures = 0
                            self.scheduleTick(100)
                            self.refreshFlash()
                            // Auto-start live view: no "开启监看" confirmation. Quiet so a failure
                            // only leaves the banner with a retry button instead of a modal alert.
                            self.startMonitoring(remoteControl: false, quiet: true)
                        }
                    } catch {
                        Task { @MainActor in self.fatal(error, g: g) }
                    }
                }
            case .failure(let e):
                self.connecting = false
                self.log.add("打开会话失败: \(conn.errorText ?? e.localizedDescription)")
                self.setStatus("相机会话打开失败", conn.errorText ?? e.localizedDescription)
                self.notice = "无法与相机建立会话\n正在自动重试…"
                self.scheduleAutoRetry()
            }
        }
    }

    var pickingDocument = false

    func disconnect(title: String, detail: String) {
        generation += 1
        resetScreen(title, detail)
        let s = session
        worker.async { s?.abort() }
        deviceConnection?.closeSession()
        deviceConnection = nil
        transport = nil
        log.add("\(title) / \(detail)")
    }

    /// Explicit "断开相机" from Settings. Stays disconnected while the body remains plugged in
    /// (auto-connect would otherwise reconnect immediately); re-plugging the cable or returning
    /// to the foreground clears the flag.
    func userDisconnect() {
        userDisconnected = true
        disconnect(title: "已断开", detail: "重新连接前，请先检查机身是否正在录像")
    }

    private func resetScreen(_ title: String, _ detail: String) {
        connected = false; connecting = false; cameraDenied = false; busy = false; rapidActive = false
        streaming = false; monitoring = false; phase = .idle
        frameStalledSeconds = nil
        recording = .unknown; recordingSince = nil; pendingSince = nil
        focalLengthMM = nil; cardFreeBytes = nil; cardTotalBytes = nil; cardFreeImages = nil
        burstHolding = false
        isoAutoAvailable = false; isoAutoOn = false; isoAutoProperty = nil
        driveRawProbes = []; driveExtras = []; currentReleaseRaw = nil
        burstLock.lock(); burstHoldRequested = false; burstLoopActive = false; burstStopRequested = false; burstLock.unlock()
        flashOn = false; flashSupported = nil; flashBusy = false
        videoMode = false; appModeKnown = false; liveFps = 0; wbKelvin = nil; movieSpecLabel = nil
        mediaItems = []; mediaThumbnails = [:]; mediaLoading = false; mediaNotice = ""; mediaPreview = nil
        mediaStorages = []; mediaStorageId = nil; mediaGeneration &+= 1
        enterStandby()
        notice = "\(title)\n\(detail)"
        setStatus(title, detail)
    }

    private func fatal(_ error: Error, g: Int) {
        log.add("连接中止 \(describe(error))")
        let s = session
        worker.async { s?.abort() }
        session = nil; camera = nil; monitorProbe = nil; protectedTransfer = nil
        transport = nil; deviceConnection?.closeSession(); deviceConnection = nil
        streaming = false
        // A frame may still be sitting in the decode queue; make sure it cannot hold the pipeline
        // shut after a reconnect (its generation check drops it anyway).
        releaseImageSlot()
        if g == generation {
            resetScreen("连接已中断", "录像状态请在相机上确认")
            setStatus("连接已中断", describe(error))
        }
    }

    func describe(_ error: Error) -> String {
        if let f = error as? PtpSession.Failure { return PtpSession.message(f) }
        if let l = error as? LocalizedError { return l.errorDescription ?? error.localizedDescription }
        return error.localizedDescription
    }

    private func setStatus(_ title: String, _ detail: String) {
        statusTitle = title
        statusDetail = detail
        connectionTitle = title
        connectionDetail = detail
        log.add("\(title) / \(detail)")
    }

    // MARK: - Actions (generic "run on worker, report" wrapper = MainActivity.action)

    private func action(_ label: String, _ op: @escaping (NikonCamera) throws -> Void, onSuccess: (() -> Void)? = nil,
                        quiet: Bool = false) {
        guard connected, !busy, !rapidActive else { return }
        let g = generation
        busy = true
        worker.async { [weak self] in
            guard let self, g == self.generation, let cam = self.camera else { return }
            Task { @MainActor in
                // hop off main for the blocking call: run it synchronously on this worker queue
            }
            do {
                try op(cam)
                let rec = cam.recording
                DispatchQueue.main.async {
                    guard g == self.generation else { return }
                    self.busy = false
                    self.setStatus(label, "拍照／视频请在机身切换")
                    self.recording = rec
                    onSuccess?()
                }
            } catch {
                let closed = self.session?.isClosed ?? true
                DispatchQueue.main.async {
                    guard g == self.generation else { return }
                    if closed { self.fatal(error, g: g); return }
                    self.busy = false
                    let msg = self.describe(error)
                    if quiet {
                        // Automatic attempt failed: no modal confirmation — the banner keeps the
                        // reason and a manual retry button.
                        self.setStatus("自动开启监看失败", msg)
                        self.notice = "无法自动开启监看\n\(msg)"
                    } else {
                        self.setStatus("操作未完成", msg)
                        self.alert = CameraAlert(title: "相机提示", message: msg)
                    }
                }
                self.log.add("操作错误 \(error)")
            }
        }
    }

    func startMonitoring(remoteControl: Bool, quiet: Bool = false) {
        action("监看已开启", { cam in
            try cam.startLive(remoteControl: remoteControl)
        }, onSuccess: { [weak self] in
            self?.streaming = true
            self?.monitoring = true
            self?.frameFailures = 0
            self?.phase = .streaming
            if !(self?.hasFrame ?? true) { self?.notice = "等待相机画面…" }
            self?.scheduleTick(16)
        }, quiet: quiet)
    }

    func closeMonitoring() {
        guard connected else { return }
        action("已退出监看", { cam in
            try cam.endLive()
        }, onSuccess: { [weak self] in
            self?.streaming = false
            self?.monitoring = false
            self?.phase = .connected
            self?.enterStandby()
            self?.notice = "相机已连接"
        })
    }

    func capture() { action("相机已接受拍照指令，请在机身确认文件") { try $0.capture() } }
    func autofocus() { action("相机已接受对焦指令") { try $0.autofocus() } }
    func stopMovie() { action("相机已接受停止指令，请确认写卡状态") { try $0.stopMovie() } }

    func startMovie() {
        action("录像指令已接受，请确认机身 REC", { cam in
            try cam.startMovie()
        }, onSuccess: { [weak self] in
            self?.streaming = true; self?.monitoring = true; self?.frameFailures = 0; self?.phase = .streaming
            if !(self?.hasFrame ?? true) { self?.notice = "等待相机画面…" }
            self?.scheduleTick(16)
        })
    }

    func touchFocus(geometry: LiveFrame.Focus, x: Float, y: Float) {
        action("相机已接受触控对焦") { try $0.focusAt(x: geometry.cameraX(x), y: geometry.cameraY(y)) }
    }

    // MARK: - Exposure dials (loadProperty / writeProperty in MainActivity)

    @Published var editingField: CameraReadout?
    @Published var exposureOptions: [String] = []
    @Published var exposureSelected: Int = -1
    @Published var exposureStatus = ""
    @Published var exposureHelp = ""
    @Published var exposureEditable = false
    private var exposureRevision = 0
    private var editingProperty: Ptp.Property?
    private var editingValues: [Int64] = []
    private var readOnly = Set<CameraReadout>()
    /// Custom / cloud Picture Control names per menu, read with the picture property (OpenCine
    /// `NikonPictureControlNames`). Keeps numbered labels when the body answers neither op.
    private var stillPictureNames = NikonPictureControlNames()
    private var moviePictureNames = NikonPictureControlNames()
    // ISO Auto (still 0xD054 / movie 0xD0AD) integrated into the ISO dial as the "自动" choice.
    private var isoAutoAvailable = false
    private var isoAutoOn = false
    private var isoAutoProperty: Ptp.Property?
    // Continuous-drive extra settings (BurstNumber / BurstInterval / speed custom settings).
    private var driveRawProbes: [(code: UInt16, property: Ptp.Property)] = []
    private var currentReleaseRaw: Int64?

    /// Top-bar ISO: shows 自动 while the body's Auto ISO is on, else the ISO value.
    var isoTopDisplay: String {
        if readings[.autoIso] == "开" { return "自动" }
        return readings[.iso] ?? CameraReadout.unavailable
    }

    /// Top-bar white balance. The Kelvin figure belongs to the "Choose colour temperature" WB
    /// mode only: every other mode (自动 / 晴天 / 荧光灯 / 白炽灯 / 预设 / 同拍照 …) keeps its
    /// current Kelvin in 0xD01E too, so showing it there misreported the active setting.
    /// → 色温 mode: "5000K" · any other mode: the preset / mode name · nothing read: "—".
    var whiteBalanceTopDisplay: String {
        let mode = readings[.whiteBalance] ?? CameraReadout.unavailable
        if mode == "色温" {
            return wbKelvin.map { "\($0)K" } ?? mode
        }
        return mode
    }

    /// Picture Control shown in the top bar.
    ///
    /// In video mode the movie Picture Control (0xD237) is refused while the recording tone is
    /// N-Log / HLG / Log3G10, and a failed 0xD237 read leaves no value — show「不可用」instead of the
    /// stills value in those cases; when the movie Picture Control is available show its name.
    var pictureControlDisplay: String {
        let value = readings[.picture] ?? CameraReadout.unavailable
        guard videoMode else { return value }
        if let tone = movieToneLabel {
            let label = tone.components(separatedBy: " · ").first ?? tone
            if ["N-Log", "HLG", "Log3G10"].contains(label) { return "不可用" }
        }
        if value.isEmpty || value == CameraReadout.unavailable || value == "不可用" { return "不可用" }
        if value == "同拍照" { return photoPictureLabel ?? "同拍照" }
        return value
    }

    func loadProperty(_ field: CameraReadout) {
        guard !busy, !rapidActive, connected || standby else { return }
        exposureRevision += 1
        let edit = exposureRevision
        editingField = field
        exposureStatus = "正在读取"; exposureHelp = ""; exposureEditable = false
        exposureOptions = []; exposureSelected = -1
        if !connected { showStandbyProperty(field, edit); return }
        let movie = videoMode
        // Drive / burst (释放模式 0x5013) only exists in photo mode.
        if field == .release && movie {
            exposureStatus = "不可用"
            exposureHelp = "当前为视频模式；连拍 / 释放模式请将机身切到照片模式后再调"
            return
        }
        let g = generation
        worker.async { [weak self] in
            guard let self, g == self.generation, edit == self.exposureRevision, let cam = self.camera else { return }
            do {
                let prop = try cam.describe(field.code(movie: movie))
                let wbExtras: NikonCamera.WhiteBalanceExtras? = field == .whiteBalance ? cam.whiteBalanceExtras(movie: movie) : nil
                // Custom Picture Control stored names (OpenCine `readPictureControlNames`). Nil
                // when the body lacks both `GetPicCtrlDataList` and `GetPicCtrlData`.
                let pictureNames: NikonPictureControlNames? = field == .picture ? cam.pictureControlNames(movie: movie) : nil
                // Picture Control is refused by the body in N-Log / HLG / R3D NE (video) and HLG
                // (stills). Ask before showing the picker so the panel explains the camera's rule
                // instead of offering values whose write would fail.
                let pictureLock: String? = field == .picture ? cam.pictureControlLockReason(movie: movie) : nil
                // ISO Auto property joined to the ISO dialog.
                var isoAutoProbe: Ptp.Property? = nil
                if field == .iso {
                    let autoCode: UInt16 = movie ? 0xD0AD : 0xD054
                    isoAutoProbe = try? cam.describe(autoCode)
                    if let p = isoAutoProbe {
                        self.log.add("ISO自动: \(Ptp.hex(autoCode)) 可写=\(p.writable) 当前=\(p.value) 选项=\(p.choices.count)")
                    } else {
                        self.log.add("ISO自动: 机身不支持 \(Ptp.hex(autoCode))")
                    }
                }
                // Continuous-drive extras: standard BurstNumber (0x5018), BurstInterval (0x5019)
                // and Nikon continuous-speed custom properties (0xD068 low, 0xD186 high).
                var driveProbes: [(UInt16, Ptp.Property)] = []
                if field == .release {
                    for code in [UInt16(0x5018), 0x5019, 0xD068, 0xD186, 0xD069, 0xD1B4] {
                        if let p = try? cam.describe(code) {
                            driveProbes.append((code, p))
                            self.log.add("连拍附加: \(Ptp.hex(code)) 可写=\(p.writable) 当前=\(p.value) 范围=\(p.range) \(p.min)...\(p.max)/\(p.step) 选项=\(p.choices.count)")
                        } else {
                            self.log.add("连拍附加: \(Ptp.hex(code)) 不可读")
                        }
                    }
                }
                DispatchQueue.main.async {
                    guard edit == self.exposureRevision else { return }
                    if let pictureNames {
                        if movie { self.moviePictureNames = pictureNames }
                        else { self.stillPictureNames = pictureNames }
                        self.log.add("优化校准名称: 照片 \(self.stillPictureNames.names.count) · 视频 \(self.moviePictureNames.names.count)")
                    }
                    if field == .iso {
                        self.isoAutoProperty = isoAutoProbe
                        self.isoAutoAvailable = isoAutoProbe != nil
                        self.isoAutoOn = (isoAutoProbe?.value ?? 0) != 0
                        if isoAutoProbe != nil {
                            self.updateReading(.autoIso, self.isoAutoOn ? "开" : "关")
                        }
                    }
                    if field == .release {
                        self.driveRawProbes = driveProbes
                    }
                    self.showProperty(field, movie: movie, edit: edit, property: prop, prefix: "机身 ",
                                      lockReason: pictureLock,
                                      isoAutoOverride: field == .iso ? self.isoAutoOn : nil)
                    if let wbExtras { self.applyWhiteBalanceExtras(wbExtras, movie: movie) }
                }
            } catch {
                let closed = self.session?.isClosed ?? true
                DispatchQueue.main.async {
                    if closed { self.fatal(error, g: g); return }
                    if edit == self.exposureRevision { self.showPropertyError("读取失败", error) }
                }
            }
        }
    }

    func closeExposure() {
        exposureRevision += 1
        editingField = nil
        editingProperty = nil
        driveExtras = []
    }

    private func showProperty(_ field: CameraReadout, movie: Bool, edit: Int, property: Ptp.Property, prefix: String,
                              lockReason: String? = nil, isoAutoOverride: Bool? = nil) {
        let actual = formatProperty(field, property.value, movie: movie)
        updateReading(field, actual)
        let advertised = property.selectableValues()
        // Drive-mode dial follows the requested order (单张 · 低速连拍 · 高速连拍 · 高速连拍+ ·
        // C15/C30/higher C · 自拍), not the body's raw enumeration order.
        let values = field == .release ? CameraReadout.sortedReleaseValues(advertised) : advertised
        readOnly = property.writable ? readOnly.subtracting([field]) : readOnly.union([field])
        editingProperty = property
        editingValues = values
        if field == .release { currentReleaseRaw = property.value }
        if field == .picture {
            let valueHex = String(UInt16(truncatingIfNeeded: property.value), radix: 16, uppercase: true)
            log.add("优化校准描述符: \(Ptp.hex(property.code)) type=0x\(String(property.type, radix: 16, uppercase: true)) 可写=\(property.writable) 当前=0x\(valueHex) 选项=\(values.count)")
        }
        if let lockReason {
            exposureOptions = []; exposureSelected = -1
            exposureStatus = field == .picture ? "不可用" : prefix + actual
            exposureHelp = lockReason
            exposureEditable = false
            log.add("\(field.label)不可调节: \(lockReason)")
            return
        }
        if !property.writable || values.isEmpty {
            exposureOptions = []; exposureSelected = -1
            exposureStatus = property.writable ? "机身未提供档位" : "机身报告只读"
            exposureHelp = "可点右上角重读"
            exposureEditable = false
            return
        }
        if field == .iso && isoAutoAvailable {
            let autoOn = isoAutoOverride ?? isoAutoOn
            exposureOptions = ["自动"] + values.map { formatProperty(field, $0, movie: movie) }
            exposureSelected = autoOn ? 0 : (values.firstIndex(of: property.value).map { $0 + 1 } ?? -1)
            exposureStatus = prefix + (autoOn ? "自动" : actual)
        } else {
            exposureOptions = values.map { formatProperty(field, $0, movie: movie) }
            exposureSelected = values.firstIndex(of: property.value) ?? -1
            exposureStatus = prefix + actual
        }
        exposureHelp = "滑动选择，松手应用"
        exposureEditable = true
        if field == .release {
            refreshDriveExtras(releaseRaw: property.value)
        }
    }

    func writeSelected(_ index: Int) {
        guard connected, !busy, !rapidActive, let field = editingField, let property = editingProperty,
              index >= 0 else { return }
        let movie = videoMode
        let edit = exposureRevision
        if field == .iso && isoAutoAvailable {
            guard index == 0 || index - 1 < editingValues.count else { return }
            writeISOSelected(index, field, property, movie, edit)
            return
        }
        guard index < editingValues.count else { return }
        let value = editingValues[index]
        let valueHex = String(UInt16(truncatingIfNeeded: value), radix: 16, uppercase: true)
        let valueText = exposureOptions.indices.contains(index) ? exposureOptions[index] : "机身选项 \(value)"
        log.add("写入 \(field.label): \(Ptp.hex(property.code)) = 0x\(valueHex)（\(valueText)）")
        let g = generation
        busy = true
        exposureStatus = "等待机身回读"
        worker.async { [weak self] in
            guard let self, g == self.generation, let cam = self.camera else { return }
            if edit != self.exposureRevision { return }
            do {
                try cam.setProperty(property, value)
                self.readAppliedProperty(g, field, movie, edit, value, 0)
            } catch {
                let closed = self.session?.isClosed ?? true
                DispatchQueue.main.async {
                    guard g == self.generation else { return }
                    if closed { self.fatal(error, g: g); return }
                    self.finishPropertyWrite(field, movie: movie, edit: edit, actual: nil, error: error, result: "写入失败")
                }
            }
        }
    }

    /// ISO dialog write with the synthetic 「自动」 choice at index 0: auto → Auto ISO = 1
    /// (0xD054 photo / 0xD0AD movie); a manual value clears Auto ISO first when it is on, then
    /// writes the ISO property. Both properties are read back so the dial and top bar stay synced.
    private func writeISOSelected(_ index: Int, _ field: CameraReadout, _ property: Ptp.Property,
                                  _ movie: Bool, _ edit: Int) {
        let wantAuto = index == 0
        let rawValue: Int64 = wantAuto ? 0 : editingValues[index - 1]
        let label = exposureOptions.indices.contains(index) ? exposureOptions[index] : (wantAuto ? "自动" : "\(rawValue)")
        let autoProp = isoAutoProperty
        let autoCode: UInt16 = movie ? 0xD0AD : 0xD054
        log.add("写入 ISO: \(wantAuto ? "自动" : String(rawValue))")
        let g = generation
        busy = true
        exposureStatus = "等待机身回读"
        worker.async { [weak self] in
            guard let self, g == self.generation, let cam = self.camera else { return }
            guard edit == self.exposureRevision else { return }
            do {
                if let autoProp {
                    if wantAuto {
                        try cam.setProperty(autoProp, 1)
                    } else if (try? cam.describe(autoCode).value) != 0 {
                        try cam.setProperty(autoProp, 0)
                    }
                }
                if !wantAuto { try cam.setProperty(property, rawValue) }
                Thread.sleep(forTimeInterval: 0.12)
                let actualIso = try? cam.describe(property.code)
                let actualAuto = try? cam.describe(autoCode)
                DispatchQueue.main.async {
                    guard g == self.generation else { return }
                    self.busy = false
                    guard self.videoMode == movie else { return }
                    let autoOn = actualAuto.map { $0.value != 0 } ?? wantAuto
                    self.isoAutoOn = autoOn
                    self.isoAutoProperty = actualAuto ?? autoProp
                    self.isoAutoAvailable = self.isoAutoProperty != nil
                    self.updateReading(.autoIso, autoOn ? "开" : "关")
                    if let actualIso {
                        self.showProperty(field, movie: movie, edit: edit, property: actualIso,
                                          prefix: wantAuto ? "已写入 " : "已读回 ",
                                          isoAutoOverride: autoOn)
                        if wantAuto {
                            self.exposureStatus = "已写入 自动"
                            self.exposureHelp = "已同步机身自动 ISO"
                        }
                    } else if edit == self.exposureRevision {
                        self.exposureOptions = wantAuto ? ["自动"] : self.exposureOptions
                        self.exposureSelected = wantAuto ? 0 : index
                        self.exposureStatus = wantAuto ? "已写入 自动" : "已写入 \(label)"
                    }
                }
            } catch {
                let closed = self.session?.isClosed ?? true
                DispatchQueue.main.async {
                    guard g == self.generation else { return }
                    if closed { self.fatal(error, g: g); return }
                    self.finishPropertyWrite(field, movie: movie, edit: edit, actual: nil, error: error, result: "写入失败")
                }
            }
        }
    }

    // MARK: - Continuous-drive extra settings (速度设置 / 连拍张数)

    private func refreshDriveExtras(releaseRaw: Int64?) {
        guard let raw = releaseRaw, CameraReadout.isContinuousRelease(raw) else {
            if !driveExtras.isEmpty { driveExtras = [] }
            return
        }
        let rawU16 = UInt16(truncatingIfNeeded: raw)
        let speedOrder: [UInt16]
        switch rawU16 {
        case 0x8010: speedOrder = [0xD068, 0x5019, 0xD186]
        case 0x0002, 0x8019: speedOrder = [0xD186, 0x5019, 0xD068]
        default: speedOrder = [0x5019]
        }
        var extras: [DriveExtra] = []
        for code in speedOrder {
            guard let p = driveRawProbes.first(where: { $0.code == code })?.property, p.writable,
                  let options = Self.driveExtraOptions(code: code, property: p) else { continue }
            extras.append(DriveExtra(id: Ptp.hex(code), code: code, title: "速度设置",
                                     labels: options.labels, values: options.values,
                                     selected: options.values.firstIndex(of: p.value) ?? -1))
            break
        }
        let countCode: UInt16 = driveRawProbes.contains(where: { $0.code == 0x5018 && $0.property.writable }) ? 0x5018 : 0xD069
        if let p = driveRawProbes.first(where: { $0.code == countCode })?.property, p.writable,
           let options = Self.driveExtraOptions(code: countCode, property: p) {
            extras.append(DriveExtra(id: Ptp.hex(countCode), code: countCode, title: "连拍张数",
                                     labels: options.labels, values: options.values,
                                     selected: options.values.firstIndex(of: p.value) ?? -1))
        }
        if driveExtras != extras { driveExtras = extras }
    }

    private static func driveExtraOptions(code: UInt16, property p: Ptp.Property) -> (values: [Int64], labels: [String])? {
        var values = p.selectableValues()
        if values.isEmpty, p.range, p.min < p.max {
            // Large ranges (e.g. BurstNumber 1…65535): offer practical stops inside the range.
            let candidates: [Int64]
            switch code {
            case 0x5019:
                candidates = [10, 15, 20, 25, 30, 33, 40, 50, 60, 100, 125, 200, 250, 500, 1000]
            case 0x5018, 0xD069:
                candidates = [1, 2, 3, 5, 10, 15, 20, 25, 30, 40, 50, 60, 80, 100, 120, 150, 200, 300, 500, 999, 65535]
            default:
                candidates = [1, 2, 3, 5, 10, 15, 20, 30, 40, 60, 120]
            }
            values = candidates.filter { v in
                v >= p.min && v <= p.max && (p.step <= 0 || (v - p.min) % p.step == 0)
            }
            if p.value >= p.min, p.value <= p.max, !values.contains(p.value) {
                values.append(p.value); values.sort()
            }
        }
        guard !values.isEmpty else { return nil }
        let labels: [String] = values.map { v in
            switch code {
            case 0x5018, 0xD069:
                return v == 65535 ? "最大" : "\(v) 张"
            case 0x5019:
                // BurstInterval is in milliseconds: show the equivalent frames-per-second speed.
                if v > 0 && v <= 1000 {
                    let fps = Int((1000.0 / Double(v)).rounded())
                    return "\(max(1, fps)) 张/秒"
                }
                return "\(v) ms"
            default:
                // Nikon continuous-speed custom properties carry the fps value directly.
                if v >= 1 && v <= 240 { return "\(v) 张/秒" }
                return "\(v)"
            }
        }
        return (values, labels)
    }

    func writeDriveExtra(_ code: UInt16, index: Int) {
        guard connected, !busy, !rapidActive, editingField == .release, camera != nil else { return }
        guard let extra = driveExtras.first(where: { $0.code == code }), index >= 0, index < extra.values.count,
              let probeProperty: Ptp.Property = driveRawProbes.first(where: { $0.code == code })?.property
        else { return }
        let probe = (code: code, property: probeProperty)
        let value = extra.values[index]
        let label = extra.labels[index]
        let movie = videoMode
        let g = generation
        log.add("写入 \(extra.title): \(Ptp.hex(code)) = \(value)（\(label)）")
        busy = true
        exposureStatus = "等待机身回读"
        worker.async { [weak self] in
            guard let self, g == self.generation, let cam = self.camera else { return }
            do {
                try cam.setProperty(probe.property, value)
                Thread.sleep(forTimeInterval: 0.1)
                let actual = try? cam.describe(code)
                DispatchQueue.main.async {
                    guard g == self.generation else { return }
                    self.busy = false
                    guard self.videoMode == movie else { return }
                    if let actual {
                        if let i = self.driveRawProbes.firstIndex(where: { $0.code == code }) {
                            self.driveRawProbes[i] = (code, actual)
                        }
                        self.refreshDriveExtras(releaseRaw: self.currentReleaseRaw)
                        self.exposureStatus = "已写入 \(extra.title) \(label)"
                        self.exposureHelp = "滑动选择，松手应用"
                        self.log.add("连拍设置已写: \(Ptp.hex(code)) = \(actual.value)")
                    } else {
                        self.exposureStatus = "已写入 \(extra.title) \(label)"
                    }
                }
            } catch {
                let closed = self.session?.isClosed ?? true
                DispatchQueue.main.async {
                    guard g == self.generation else { return }
                    self.busy = false
                    if closed { self.fatal(error, g: g); return }
                    let msg = self.describe(error)
                    self.exposureStatus = "\(extra.title)写入失败"
                    self.exposureHelp = msg
                    self.toast = "\(extra.title)写入失败：\(msg)"
                    self.log.add("连拍设置写入失败: \(msg)")
                }
            }
        }
    }

    private func readAppliedProperty(_ g: Int, _ field: CameraReadout, _ movie: Bool, _ edit: Int, _ requested: Int64, _ attempt: Int) {
        guard g == generation, let cam = camera else { return }
        do {
            let actual = try cam.describe(field.code(movie: movie))
            if actual.value != requested && attempt < 4 {
                worker.asyncAfter(deadline: .now() + 0.18) { [weak self] in
                    self?.readAppliedProperty(g, field, movie, edit, requested, attempt + 1)
                }
            } else {
                DispatchQueue.main.async {
                    self.finishPropertyWrite(field, movie: movie, edit: edit, actual: actual, error: nil,
                                             result: actual.value == requested ? "已读回 " : "机身实际 ")
                }
            }
        } catch {
            let closed = session?.isClosed ?? true
            if closed { DispatchQueue.main.async { self.fatal(error, g: g) }; return }
            if case PtpSession.Failure.camera = error, attempt < 4 {
                worker.asyncAfter(deadline: .now() + 0.18) { [weak self] in
                    self?.readAppliedProperty(g, field, movie, edit, requested, attempt + 1)
                }
            } else {
                DispatchQueue.main.async {
                    self.finishPropertyWrite(field, movie: movie, edit: edit, actual: nil, error: error, result: "已写入 · 未读回")
                }
            }
        }
    }

    private func finishPropertyWrite(_ field: CameraReadout, movie: Bool, edit: Int, actual: Ptp.Property?, error: Error?, result: String) {
        busy = false
        if edit == exposureRevision, videoMode == movie {
            if let actual { showProperty(field, movie: movie, edit: edit, property: actual, prefix: result) }
            else if let error { showPropertyError(result, error) }
        } else if let actual, videoMode == movie {
            updateReading(field, formatProperty(field, actual.value, movie: movie))
        }
        if field == .whiteBalance, actual != nil {
            let g = generation
            worker.async { [weak self] in
                guard let self, g == self.generation, let cam = self.camera else { return }
                let extras = cam.whiteBalanceExtras(movie: movie)
                DispatchQueue.main.async {
                    guard g == self.generation, self.videoMode == movie else { return }
                    self.applyWhiteBalanceExtras(extras, movie: movie)
                }
            }
        }
    }

    private func showPropertyError(_ result: String, _ error: Error) {
        let reason = describe(error)
        log.add("\(result) / \(reason)")
        exposureOptions = []; exposureSelected = -1
        exposureStatus = result
        // The toast can sit behind the sheet, so the reason also stays in the panel itself.
        exposureHelp = reason
        exposureEditable = false
        if result == "读取失败" || result == "写入失败" { toast = reason }
    }

    // MARK: - White balance extras (colour temperature + fine-tune offset)

    private func applyWhiteBalanceExtras(_ extras: NikonCamera.WhiteBalanceExtras, movie: Bool) {
        guard videoMode == movie else { return }
        wbKelvinWritable = extras.kelvinWritable
        wbKelvinMin = extras.kelvinMin; wbKelvinMax = max(extras.kelvinMin + 1, extras.kelvinMax)
        wbKelvinStep = max(1, extras.kelvinStep)
        if let k = extras.kelvin, wbKelvin != k { wbKelvin = k }
        wbTuneAvailable = extras.tuneAvailable
        wbTuneValue = extras.tuneValue
        // Keep the WB mode dial on the mode the body now reports (e.g. after writing a Kelvin
        // value switched it to "Choose colour temperature").
        if editingField == .whiteBalance, let mode = extras.mode, let idx = editingValues.firstIndex(of: mode) {
            if exposureSelected != idx { exposureSelected = idx }
        }
    }

    /// Writes the colour temperature (Kelvin) on the worker. The body is switched to the
    /// "Choose colour temperature" WB mode first when needed, then the K property is written.
    func setWhiteBalanceKelvin(_ kelvin: Int) {
        guard connected, !busy, !rapidActive, editingField == .whiteBalance, camera != nil else { return }
        let movie = videoMode
        let g = generation
        busy = true
        exposureStatus = "正在写入色温 \(kelvin)K"
        exposureHelp = "已发送，等待机身读回"
        worker.async { [weak self] in
            guard let self, g == self.generation, let cam = self.camera else { return }
            do {
                try cam.setColorTemperature(kelvin, movie: movie)
                let extras = cam.whiteBalanceExtras(movie: movie)
                let actual = extras.kelvin ?? kelvin
                DispatchQueue.main.async {
                    guard g == self.generation else { return }
                    self.busy = false
                    if self.videoMode == movie {
                        self.applyWhiteBalanceExtras(extras, movie: movie)
                        self.exposureStatus = "色温已写入 \(actual)K"
                        self.exposureHelp = "继续滑动可再调 · 机身读回 \(actual)K"
                        self.log.add("白平衡色温: \(actual)K")
                    }
                }
            } catch {
                let closed = self.session?.isClosed ?? true
                DispatchQueue.main.async {
                    guard g == self.generation else { return }
                    self.busy = false
                    if closed { self.fatal(error, g: g); return }
                    let msg = self.describe(error)
                    self.exposureStatus = "色温写入失败"
                    self.exposureHelp = msg
                    self.toast = "色温写入失败：\(msg)"
                    self.log.add("白平衡色温写入失败: \(msg)")
                }
            }
        }
    }

    /// Writes the white balance fine-tune offset: ab −6 (B) … +6 (A), gm −6 (M) … +6 (G).
    func setWhiteBalanceTune(ab: Int, gm: Int) {
        guard connected, !busy, !rapidActive, editingField == .whiteBalance, camera != nil else { return }
        let movie = videoMode
        let g = generation
        busy = true
        exposureStatus = "正在写入偏移…"
        exposureHelp = "已发送，等待机身读回"
        worker.async { [weak self] in
            guard let self, g == self.generation, let cam = self.camera else { return }
            do {
                try cam.setWhiteBalanceTune(ab: ab, gm: gm, movie: movie)
                let extras = cam.whiteBalanceExtras(movie: movie)
                DispatchQueue.main.async {
                    guard g == self.generation else { return }
                    self.busy = false
                    if self.videoMode == movie {
                        self.applyWhiteBalanceExtras(extras, movie: movie)
                        let text = extras.tuneValue.map { NikonCamera.whiteBalanceTuneText($0) } ?? "\(ab), \(gm)"
                        self.exposureStatus = "偏移已写入 \(text)"
                        self.exposureHelp = "A–B 每格 0.5 · G–M 每格 0.25，各 ±6 格，Neutral 为居中"
                        self.log.add("白平衡偏移: \(text)")
                    }
                }
            } catch {
                let closed = self.session?.isClosed ?? true
                DispatchQueue.main.async {
                    guard g == self.generation else { return }
                    self.busy = false
                    if closed { self.fatal(error, g: g); return }
                    let msg = self.describe(error)
                    self.exposureStatus = "偏移写入失败"
                    self.exposureHelp = msg
                    self.toast = "偏移写入失败：\(msg)"
                    self.log.add("白平衡偏移写入失败: \(msg)")
                }
            }
        }
    }

    /// Writes the white-balance panel's colour temperature and/or A–B / G–M offset to the body.
    /// Called automatically when the slider or tint pad is released. Kelvin goes first because
    /// writing it switches the body to the "Choose colour temperature" WB mode (0x8012), then the
    /// offset is written against that mode. Values read back repopulate the panel via
    /// `wbWriteRevision`.
    func applyWhiteBalanceEdits(kelvin: Int?, ab: Int?, gm: Int?) {
        guard connected, !busy, !rapidActive, editingField == .whiteBalance, camera != nil else { return }
        guard kelvin != nil || (ab != nil && gm != nil) else { return }
        let movie = videoMode
        let g = generation
        busy = true
        exposureStatus = "正在写入色温 / 偏移…"
        exposureHelp = "已发送，等待机身读回"
        worker.async { [weak self] in
            guard let self, g == self.generation, let cam = self.camera else { return }
            do {
                if let kelvin {
                    try cam.setColorTemperature(kelvin, movie: movie)
                    Thread.sleep(forTimeInterval: 0.12)
                }
                if let ab, let gm {
                    // A Kelvin write switches the body to "Choose colour temperature" (0x8012);
                    // aim the offset at that mode's grid even if a read right now is still stale.
                    try cam.setWhiteBalanceTune(ab: ab, gm: gm, movie: movie, mode: kelvin != nil ? 0x8012 : nil)
                }
                // Give the body a beat to apply before reading the values back.
                Thread.sleep(forTimeInterval: 0.35)
                let extras = cam.whiteBalanceExtras(movie: movie)
                DispatchQueue.main.async {
                    guard g == self.generation else { return }
                    self.busy = false
                    guard self.videoMode == movie else { return }
                    self.applyWhiteBalanceExtras(extras, movie: movie)
                    var parts = [String]()
                    if let k = kelvin { parts.append("色温 \(extras.kelvin ?? k)K") }
                    if let ab, let gm {
                        let tuneText = extras.tuneValue.map { NikonCamera.whiteBalanceTuneText($0) } ?? "\(ab), \(gm)"
                        parts.append("偏移 \(tuneText)")
                    }
                    let text = parts.joined(separator: " · ")
                    self.exposureStatus = "已写入 " + text
                    self.exposureHelp = "调整色温或网格后松手即自动写入"
                    self.wbWriteRevision &+= 1
                    self.log.add("白平衡写入: \(text)")
                }
            } catch {
                let closed = self.session?.isClosed ?? true
                DispatchQueue.main.async {
                    guard g == self.generation else { return }
                    self.busy = false
                    if closed { self.fatal(error, g: g); return }
                    let msg = self.describe(error)
                    self.exposureStatus = "色温 / 偏移写入失败"
                    self.exposureHelp = msg
                    self.toast = "写入失败：\(msg)"
                    self.log.add("白平衡写入失败: \(msg)")
                }
            }
        }
    }

    private func showStandbyProperty(_ field: CameraReadout, _ edit: Int) {
        let values: [String]
        switch field {
        case .shutter: values = ["1/30", "1/50", "1/60", "1/100", "1/125", "1/250", "1/500"]
        case .aperture: values = ["f/2.8", "f/4", "f/5.6", "f/8", "f/11", "f/16"]
        case .iso: values = ["自动", "100", "200", "400", "800", "1600", "3200", "6400"]
        case .ev: values = ["-1.0 EV", "-0.7 EV", "-0.3 EV", "+0.0 EV", "+0.3 EV", "+0.7 EV", "+1.0 EV"]
        case .picture: values = ["标准", "自然", "鲜艳", "单色", "人像", "风景", "平面", "自动", "梦幻", "C1"]
        case .release: values = ["单张", "低速连拍", "高速连拍", "高速连拍+", "高速连拍 C15", "高速连拍 C30", "高速连拍 C60", "高速连拍 C120", "自拍"]
        case .focus: values = videoMode ? ["AF-S", "AF-C", "AF-F", "MF"] : ["AF-S", "AF-C", "AF-A", "MF"]
        case .afArea: values = ["单点", "微点", "动态区域", "3D 跟踪", "宽区域 S", "宽区域 L", "自动区域", "对象跟踪"]
        case .vr: values = ["关", "标准", "运动"]
        default: values = ["自动", "晴天", "阴天", "阴影", "白炽灯"]
        }
        let current = readings[field] ?? (field == .release ? "单张" : CameraReadout.unavailable)
        exposureOptions = values
        exposureSelected = values.firstIndex(of: current) ?? -1
        exposureStatus = "示例 \(current)"
        exposureHelp = "滑动选择，松手应用"
        exposureEditable = true
        editingValues = []
        editingProperty = nil
    }

    func standbySelect(_ index: Int) {
        guard let field = editingField, index >= 0, index < exposureOptions.count else { return }
        updateReading(field, exposureOptions[index])
        showStandbyProperty(field, exposureRevision)
    }

    func formatProperty(_ field: CameraReadout, _ value: Int64, movie: Bool) -> String {
        let display = field.display(value, movie: movie)
        // Custom / cloud Picture Control slots show their stored name (OpenCine
        // `NikonPictureControlNames.display`) instead of the numbered "C3"/"云2" label. The
        // picker still commits `editingValues[index]`, the raw item code, so writes are unchanged.
        if field == .picture {
            let names = movie ? moviePictureNames : stillPictureNames
            if let shown = names.display(display), shown != display { return shown }
        }
        if field == .release && display == CameraReadout.unavailable {
            return CameraReadout.releaseModeLabel(value)
        }
        return display == CameraReadout.unavailable ? "机身选项 \(Ptp.hex(UInt16(truncatingIfNeeded: value)))" : display
    }

    // MARK: - Readings

    func updateReading(_ field: CameraReadout, _ value: String) {
        if field == .program && readings[field] != value { readOnly.removeAll() }
        readings[field] = value
    }

    // MARK: - Tick loop (MainActivity.tick)

    /// Arming guard for the tick loop. Touched from `worker` (the streaming loop re-arms itself
    /// there) and from the main thread (`startMonitoring`, foreground changes), hence the lock.
    private let tickLock = NSLock()
    private var tickScheduled = false

    private var isTickScheduled: Bool { tickLock.lock(); defer { tickLock.unlock() }; return tickScheduled }
    private func setTickScheduled(_ v: Bool) { tickLock.lock(); tickScheduled = v; tickLock.unlock() }

    func scheduleTick(_ delayMs: Int64) {
        guard !isTickScheduled else { return }
        setTickScheduled(true)
        worker.asyncAfter(deadline: .now() + .milliseconds(max(2, Int(delayMs)))) { [weak self] in
            self?.tickLoop()
        }
    }

    /// Runs on `worker`. While streaming this loop re-arms itself on the same queue, without a
    /// round trip through the main thread per frame: at 30–60 fps a main-queue hop (which can
    /// wait behind SwiftUI's rendering) added more to the frame interval than the USB transfer.
    private func tickLoop() {
        // Short waits are slept off right here: GCD timers jitter by a few ms, which is a whole
        // frame at 60 fps. Anything longer goes back through asyncAfter so the queue stays free
        // for user actions (capture, property writes) between frames.
        var remaining = tickOnWorker()
        while remaining >= 0 && remaining <= 8 && isTickScheduled {
            Thread.sleep(forTimeInterval: Double(max(1, remaining)) / 1000.0)
            remaining = tickOnWorker()
        }
        if remaining < 0 { setTickScheduled(false); return }
        worker.asyncAfter(deadline: .now() + .milliseconds(Int(remaining))) { [weak self] in
            self?.tickLoop()
        }
    }

    /// Runs on the worker queue. Returns the next delay in ms, or -1 to stop scheduling.
    private func tickOnWorker() -> Int64 {
        if !foreground || camera == nil { return -1 }
        let g = generation
        if protectedTransfer != nil { return tickProtection(g) }
        do {
            let now = MonitorModel.now()
            let eventInterval: Int64 = streaming ? 600 : 1200
            if now - lastEvents >= eventInterval {
                lastEvents = now
                if let cam = camera {
                    let changed = try cam.pollEvents(nil) { code in self.monitorProbe?.onPropertyChanged(code) }
                    if changed {
                        let rec = cam.recording
                        DispatchQueue.main.async { self.recording = rec }
                    }
                }
            }
            if !streaming {
                // Extras first: the photo/movie lever is detected before the readout sweep picks
                // photo or movie property codes.
                pollMode(g, now: now)
                pollExtras(g, now: now)
                pollReadout(g, now: now)
                return 200
            }
            if now < nextFrame { return max(4, nextFrame - now) }
            // Ceiling only. The period is the shortest the body can serve; when a transfer takes
            // longer than that the next pull is not delayed any further.
            let framePeriod = 1000 / Int64(max(1, targetFps))
            // One frame in the decode pipeline at a time: skip this slot instead of queueing a
            // backlog (the body's next frame will be fresher anyway).
            if !takeImageSlot() { return max(4, framePeriod / 2) }
            guard let cam = camera else { releaseImageSlot(); return 250 }
            let liveFrame: LiveFrame
            let transferStarted = now
            do {
                liveFrame = try cam.liveFrameReusable()
            } catch {
                releaseImageSlot()
                throw error
            }
            let transferEnded = MonitorModel.now()
            nextFrame = transferEnded + max(0, framePeriod - (transferEnded - transferStarted))
            // Only the JPEG bytes and the Nikon header are copied here; decoding and the scope
            // pass run on `decodeQueue` while this queue already pulls the next frame. The
            // reusable receive buffer is refilled by that next pull, so nothing below may keep a
            // reference to `liveFrame.rawBuffer`.
            let jpegBytes = Array(liveFrame.buffer[liveFrame.offset..<(liveFrame.offset + liveFrame.length)])
            let header = Array(liveFrame.rawBuffer.prefix(min(liveFrame.headerLength, liveFrame.rawBuffer.count)))
            let seq = nextFrameSequence()
            decodeQueue.async { [weak self] in
                self?.decodeAndPublish(jpegBytes, header: header, seq: seq, g: g)
            }
            // Between-frames control traffic (readouts, mode probe, storage) shares the one PTP
            // channel with the live feed. Run it right after a pull so a poll never lands right
            // before the next one, and keep the readout sweep from eating a whole frame slot.
            runControlPoll(g, now: transferEnded)
            return max(1, nextFrame - MonitorModel.now())
        } catch PtpSession.Failure.camera(let code) where code == Ptp.BUSY || code == 0xA004 {
            frameFailures += 1
            if frameFailures % 30 == 1 {
                DispatchQueue.main.async { self.notice = "相机忙，正在等待画面" }
            }
            nextFrame = MonitorModel.now() + 200
            return 200
        } catch {
            if let s = session, !s.isClosed, frameFailures < 3 {
                frameFailures += 1
                log.add("预览数据错误 \(error)")
                return 80
            }
            DispatchQueue.main.async { self.fatal(error, g: g) }
            return -1
        }
    }

    // MARK: - Frame pipeline (one frame in flight through decode at a time)

    /// Claims the single decode slot. Called on `worker` only.
    private func takeImageSlot() -> Bool {
        imagePendingLock.lock(); defer { imagePendingLock.unlock() }
        if imagePending { return false }
        imagePending = true
        return true
    }

    /// Gives the decode slot back. Safe from any queue.
    private func releaseImageSlot() {
        imagePendingLock.lock(); imagePending = false; imagePendingLock.unlock()
    }

    /// Worker side: hands out the next sequence number for a pulled frame.
    private func nextFrameSequence() -> UInt64 {
        imagePendingLock.lock(); defer { imagePendingLock.unlock() }
        frameSequence &+= 1
        return frameSequence
    }

    /// True when no frame with a higher sequence has been shown yet. Main thread only.
    private func shouldPublish(_ seq: UInt64) -> Bool {
        if seq <= publishedSequence { return false }
        publishedSequence = seq
        return true
    }

    /// Decodes one live-view JPEG and publishes it when it is still the newest frame. Runs on
    /// `decodeQueue`; must never touch the PTP session.
    private func decodeAndPublish(_ jpegBytes: [UInt8], header: [UInt8], seq: UInt64, g: Int) {
        // The slot means "a frame is being decoded". Release it the moment decoding is over so
        // the worker can pull again; publishing is asynchronous and does not hold the slot.
        defer { releaseImageSlot() }
        // A decode failure is logged but never tears the connection down: the next pull replaces
        // the frame. (It used to be counted as a transport error on the worker.)
        guard let image = decodeJPEG(jpegBytes), let px = rgbaPixels(of: image) else {
            DispatchQueue.main.async { [weak self] in
                guard let self, g == self.generation else { return }
                self.log.add("预览数据错误 无法解码预览图像（已跳过该帧）")
            }
            return
        }
        let focus = LiveFrame.focusGeometry(header: header, jpegLength: jpegBytes.count,
                                            jpegWidth: px.width, jpegHeight: px.height)
        let afterDecode = MonitorModel.now()
        var snapshot: ScopeAnalyzer.Snapshot? = nil
        // Scope pass keeps its own cadence (≈8 Hz) so it never runs twice inside one window.
        if histogram || waveform, afterDecode - lastScopeAt >= 120 {
            lastScopeAt = afterDecode
            snapshot = scopeAnalyzer.analyze(pixels: px.pixels, width: px.width, height: px.height,
                                             bytesPerRow: px.width * 4, bgra: false, histogram: histogram, waveform: waveform)
        }
        DispatchQueue.main.async {
            // Only ever move forward: a frame older than the one on screen (or belonging to a
            // previous connection) is dropped. `decodeQueue` is serial, so this only rejects a
            // frame that arrived after a reconnect, never a normal in-order frame.
            guard g == self.generation, self.foreground, self.shouldPublish(seq) else { return }
            self.applyFrame(image, pixels: px, focus: focus, scopes: snapshot)
        }
    }

    private func tickProtection(_ g: Int) -> Int64 {
        let now = MonitorModel.now()
        if now < nextProtectionStep { return max(15, nextProtectionStep - now) }
        nextProtectionStep = now + 60
        do {
            if now - lastEvents >= 450 {
                lastEvents = now
                try camera?.pollEvents({ event, handle in self.protectedTransfer?.onEvent(event, handle) })
            }
            try protectedTransfer?.step(now: now)
            return max(15, nextProtectionStep - MonitorModel.now())
        } catch {
            if session?.isClosed ?? true {
                DispatchQueue.main.async { self.fatal(error, g: g) }
                return -1
            }
            if case PtpSession.Failure.camera(let code) = error, code == Ptp.BUSY || code == 0xA004 {
                nextProtectionStep = now + 800
                return 800
            }
            protectedTransfer = nil
            log.add("保护速传结束 / \(describe(error))")
            DispatchQueue.main.async { self.finishProtection("保护速传已暂停：\(self.describe(error))") }
            return 250
        }
    }

    /// One readout step. Returns true when it sent a GET_PROP (so the caller counts it against the
    /// per-frame control budget), false when nothing was due.
    @discardableResult
    private func pollReadout(_ g: Int, now: Int64) -> Bool {
        guard let probe = monitorProbe else { return false }
        let revision = readoutRevision
        let movie = videoMode
        do {
            return try probe.step(now: now, movie: movie, includeHud: hudEnabled) { field, value in
                DispatchQueue.main.async {
                    if revision == self.readoutRevision { self.updateReading(field, value) }
                }
            }
        } catch {
            DispatchQueue.main.async { self.fatal(error, g: g) }
            return true
        }
    }

    // MARK: - Lens focal length / storage card / flash

    private func resetExtrasPolling() {
        nextControlPollAt = 0
        controlPollCursor = 0
        lastExtrasAt = 0
        lastStorageAt = 0
        extrasUnsupportedFocal = false
        extrasUnsupportedFlash = false
        storageMisses = 0
        extrasUnsupportedWbTemp = false
        extrasUnsupportedMovieSpec = false
        lastModeAt = 0
        lastAppMode = nil
        modeUnsupportedLogged = false
        lastModeDiag = ""
        movieSpecMisses = 0
        wbTempMisses = 0
        focalMisses = 0
        movieFormatMisses = 0
        lastToneDiag = ""
        recMaskFlag = false
    }

    /// Between-frame control traffic. Every poll is a PTP round trip on the same channel as the
    /// live feed, so the next frame waits for it. At 10 fps that was invisible; at 30–60 fps a
    /// burst of polls reads as a periodic hitch. Each tick therefore runs at most ONE due control
    /// job (OpenCine `LiveViewPollPacing`): the due jobs take turns, so a long one never stacks
    /// on another within the same frame gap.
    private func runControlPoll(_ g: Int, now: Int64) {
        guard camera != nil, phase != .protection else { return }
        guard now >= nextControlPollAt else {
            // Between heavy jobs still let the readout sweep breathe: it is a single GET_PROP.
            pollReadout(g, now: now)
            return
        }
        // Strictly one control operation per frame gap. The readout sweep (top-bar exposure
        // values) is one GET_PROP at most and is due most often, so it leads the round-robin;
        // the lever probe is weighted double so a photo/movie flip still reads within ~0.7 s.
        let order = [3, 0, 3, 1, 3, 0, 3, 2]
        for _ in 0..<order.count {
            let job = order[controlPollCursor % order.count]
            controlPollCursor += 1
            switch job {
            case 0: if now - lastModeAt >= MonitorModel.modeProbeIntervalMs { pollMode(g, now: now); return }
            case 1: if now - lastExtrasAt >= MonitorModel.extrasIntervalMs { pollExtras(g, now: now); return }
            case 2: if now - lastStorageAt >= MonitorModel.storageIntervalMs { pollStorage(g, now: now); return }
            default: if pollReadout(g, now: now) { return }
            }
        }
        // Nothing due: do not re-scan every frame.
        nextControlPollAt = now + MonitorModel.controlPollGapMs
    }

    static let modeProbeIntervalMs: Int64 = 700
    /// Slow-changing extras (file type, tone, focal length, flash, WB kelvin): up to ~10 PTP round
    /// trips in one go, so they run less often than the lever probe to keep the burst rare.
    static let extrasIntervalMs: Int64 = 2000
    static let storageIntervalMs: Int64 = 6000
    static let controlPollGapMs: Int64 = 40

    /// Photo / movie mode follows the body's own lever (LiveViewSelector 0xD1A6 + MovieProhibit
    /// 0xD0A4): three raw GET_PROP round trips, every `modeProbeIntervalMs`.
    private func pollMode(_ g: Int, now: Int64) {
        guard let cam = camera, now - lastModeAt >= MonitorModel.modeProbeIntervalMs else { return }
        lastModeAt = now
        onModeProbe(cam.probeMode(), g: g)
    }

    /// Movie spec / file type / tone / WB kelvin / focal length / flash, each switched off after
    /// the body first says it does not offer it.
    private func pollExtras(_ g: Int, now: Int64) {
        guard let cam = camera, now - lastExtrasAt >= MonitorModel.extrasIntervalMs else { return }
        lastExtrasAt = now
        pollExtrasBody(cam, g: g)
    }

    /// Card capacity (GetVendorStorageIDs / GetStorageInfo).
    private func pollStorage(_ g: Int, now: Int64) {
        guard let cam = camera, now - lastStorageAt >= MonitorModel.storageIntervalMs else { return }
        lastStorageAt = now
        pollStorageBody(cam, g: g)
    }

    private func onModeProbe(_ probe: NikonCamera.ModeProbe, g: Int) {
        // Photo / movie mode follows the body's own photo/movie lever. Both signals are probed
        // with raw GET_PROP reads (not gated on the advertised property list):
        //   LiveViewSelector 0xD1A6 (0 = photo, 1 = movie) is the direct lever state;
        //   MovieProhibitCondition 0xD0A4 bit 13 = the live view selector is not at movie.
        // Read every 700 ms so flipping the camera's lever updates the UI within about a second.
        // Only record real readings: a transient transport failure (all three "—") must not
        // overwrite the last known summary or spam the diagnostic log.
        if probe.selector != nil || probe.movieProhibit != nil || probe.appMode != nil {
            if probe.summary != lastModeDiag {
                lastModeDiag = probe.summary
                log.add("模式探测: \(probe.summary)")
            }
        }
        // Reconcile the REC timer with the body's own recording state: MovieProhibitCondition
        // bit 10 means "already in movie recording" (set while the body records, cleared as
        // soon as recording stops on the camera body — even before/without a 0xC108 event).
        if let mask = probe.movieProhibit {
            let inRecording = (mask & (1 << 10)) != 0
            let bitFlipped = inRecording != recMaskFlag
            // Reconcile a pending state against the body even when the bit did not flip: a stop
            // (or a start the body never acted on) settles on the body without the bit changing
            // relative to our last observation. Reading `recording` is main-thread work, so the
            // decision itself is made inside the hop below; here we only decide whether to hop.
            if bitFlipped || pendingSince != nil {
                recMaskFlag = inRecording
                DispatchQueue.main.async {
                    guard g == self.generation else { return }
                    // A pending request gets 3 s to take effect — movie start / stop is not instant.
                    let pendingStuck: Bool = {
                        guard let since = self.pendingSince,
                              Date().timeIntervalSince(since) > 3 else { return false }
                        return (self.recording == .startAccepted || self.recording == .stopAccepted) && !inRecording
                    }()
                    guard bitFlipped || pendingStuck else { return }
                    if inRecording {
                        // Promote .startAccepted/.unknown/.stopped to .recording; never undo a
                        // stop we just requested (.stopAccepted) while the body still reports it
                        // recording.
                        if self.recording != .recording && self.recording != .stopAccepted {
                            self.recording = .recording
                        }
                    } else if self.recording == .recording || self.recording == .stopAccepted
                                || (self.recording == .startAccepted && pendingStuck) {
                        // The body has cleared its "recording" bit, so a stop we requested has
                        // taken effect: land on .stopped. Without this, .stopAccepted could only
                        // ever leave through a 0xC105/0xC108 event, and when the body does not send
                        // one the shutter key stayed disabled forever (its guard is
                        // `recording == .stopAccepted`). A start the body never acted on falls back
                        // the same way so the operator can retry. The body's flag is the authority.
                        self.recording = .stopped
                    }
                }
            }
        }
        if let movie = probe.movie {
            let flag = movie ? 1 : 0
            if lastAppMode != flag || videoMode != movie || !appModeKnown {
                lastAppMode = flag
                // Property availability depends on the mode: drop codes rejected in the
                // other mode and re-read the extras (movie spec, WB Kelvin, format) right away.
                monitorProbe?.resetAfterModeChange()
                lastExtrasAt = 0
                extrasUnsupportedMovieSpec = false; movieSpecMisses = 0
                extrasUnsupportedWbTemp = false; wbTempMisses = 0
                movieFormatMisses = 0; lastToneDiag = ""
                DispatchQueue.main.async {
                    guard g == self.generation else { return }
                    self.appModeKnown = true
                    if self.videoMode != movie {
                        self.videoMode = movie
                        self.readings = [:]
                        self.readoutRevision += 1
                        self.wbKelvin = nil
                        self.movieSpecLabel = nil
                        self.movieFormatLabel = nil
                        self.movieToneLabel = nil
                        self.photoPictureLabel = nil
                        self.log.add("相机模式: \(movie ? "视频" : "照片")（\(probe.source) 回报）")
                    }
                }
            }
        } else if !modeUnsupportedLogged {
            modeUnsupportedLogged = true
            log.add("无法读取照片/视频模式（\(probe.summary)）")
        }
    }

    private func pollExtrasBody(_ cam: NikonCamera, g: Int) {
        if !extrasUnsupportedMovieSpec {
            if let spec = (try? cam.movieRecordSpec()) ?? nil {
                movieSpecMisses = 0
                DispatchQueue.main.async {
                    guard g == self.generation else { return }
                    if self.movieSpecLabel != spec.label { self.movieSpecLabel = spec.label }
                }
            } else {
                movieSpecMisses += 1
                if movieSpecMisses >= 4 { extrasUnsupportedMovieSpec = true }
            }
        }
        // Video file type (codec / bit depth / container) + tone mode / colour space, shown
        // in video mode. Only meaningful while the body reports video mode; reset on switch.
        if videoMode {
            if let fileType = cam.rawPropertyValue(Ptp.Props.movieFileType) {
                movieFormatMisses = 0
                let formatText = CameraReadout.movieFileTypeLabel(fileType)
                let tone = cam.movieToneMode(fileType: fileType)
                let toneText = tone.map { "\($0.label) · \($0.colorSpace)" }
                let diag = tone.map { "\($0.fixed ? "固定" : "0x\(String($0.code ?? 0, radix: 16, uppercase: true))=\($0.mode.map(String.init) ?? "—")") → \($0.label)" } ?? "未读取到色调属性"
                if diag != lastToneDiag {
                    lastToneDiag = diag
                    log.add("视频格式: \(formatText)；色调: \(diag)")
                }
                DispatchQueue.main.async {
                    guard g == self.generation else { return }
                    if self.movieFormatLabel != formatText { self.movieFormatLabel = formatText }
                    if self.movieToneLabel != toneText { self.movieToneLabel = toneText }
                }
            } else {
                movieFormatMisses += 1
                if movieFormatMisses == 4 { log.add("无法读取 MovieFileType(0xD0AF)，视频格式栏保持 —") }
            }
            // Movie Picture Control "同拍照" (100): read the stills Picture Control (0xD200) so
            // the top bar can show its real name instead of "同拍照".
            if let raw = cam.rawPropertyValue(CameraReadout.picture.code(movie: false)) {
                let label = CameraReadout.picture.display(raw, movie: false)
                if label != CameraReadout.unavailable {
                    DispatchQueue.main.async {
                        guard g == self.generation else { return }
                        if self.photoPictureLabel != label { self.photoPictureLabel = label }
                    }
                }
            }
        }
        if !extrasUnsupportedWbTemp {
            if let k = cam.wbColorTemperature(movie: videoMode) {
                wbTempMisses = 0
                DispatchQueue.main.async {
                    guard g == self.generation else { return }
                    if self.wbKelvin != k { self.wbKelvin = k }
                }
            } else {
                wbTempMisses += 1
                if wbTempMisses >= 4 { extrasUnsupportedWbTemp = true }
            }
        }
        if !extrasUnsupportedFocal {
            if let mm = try? cam.focalLengthMM() {
                focalMisses = 0
                DispatchQueue.main.async {
                    guard g == self.generation else { return }
                    if self.focalLengthMM != mm { self.focalLengthMM = mm }
                }
            } else {
                focalMisses += 1
                if focalMisses >= 4 { extrasUnsupportedFocal = true }
            }
        }
        if !extrasUnsupportedFlash {
            if cam.flashSettingAvailable {
                if let state = try? cam.flashState() {
                    DispatchQueue.main.async {
                        guard g == self.generation, !self.flashBusy else { return }
                        self.flashSupported = state.writable
                        if self.flashOn != state.on { self.flashOn = state.on }
                    }
                }
            } else {
                extrasUnsupportedFlash = true
                DispatchQueue.main.async {
                    guard g == self.generation else { return }
                    self.flashSupported = false
                }
            }
        }
    }

    private func pollStorageBody(_ cam: NikonCamera, g: Int) {
        do {
            if let info = try cam.storageInfo() {
                storageMisses = 0
                let total: Int64? = info.totalBytes > 0 ? info.totalBytes : nil
                let changed = cardFreeBytes != info.freeBytes || cardTotalBytes != total || cardFreeImages != info.freeImages
                DispatchQueue.main.async {
                    guard g == self.generation else { return }
                    self.cardFreeBytes = info.freeBytes
                    self.cardTotalBytes = total
                    self.cardFreeImages = info.freeImages
                }
                if changed {
                    let shots = info.freeImages.map { " · 余 \($0) 张" } ?? ""
                    if let total {
                        log.add("存储卡: 剩余 \(CardStorageBadge.bytes(info.freeBytes)) / 总 \(CardStorageBadge.bytes(total))\(shots)")
                    } else {
                        log.add("存储卡: 剩余 \(CardStorageBadge.bytes(info.freeBytes))（机身未报告总容量）\(shots)")
                    }
                }
            } else {
                storageMisses += 1
                if storageMisses == 1 || storageMisses == 4 {                    let diag = cam.storageDiagnostic.isEmpty ? "" : " · \(cam.storageDiagnostic)"
                    log.add("存储卡: 机身未返回有效容量（第 \(storageMisses) 次），继续重试\(diag)")
                }
            }
        } catch {
            if case PtpSession.Failure.camera(let code) = error, code == Ptp.BUSY || code == 0xA004 {
                // Busy: retry on the next storage interval.
            } else {
                storageMisses += 1
                if storageMisses == 1 {
                    log.add("存储卡: 读取失败 \(describe(error))，继续重试")
                }
            }
        }
    }

    /// Re-reads the flash mode property and whether the body currently allows changing it.
    func refreshFlash() {
        guard connected, camera != nil else { flashSupported = nil; return }
        let g = generation
        worker.async { [weak self] in
            guard let self, g == self.generation, let cam = self.camera else { return }
            guard cam.flashSettingAvailable else {
                DispatchQueue.main.async { if g == self.generation { self.flashSupported = false } }
                return
            }
            do {
                let state = try cam.flashState()
                DispatchQueue.main.async {
                    guard g == self.generation, !self.flashBusy else { return }
                    self.flashSupported = state.writable
                    self.flashOn = state.on
                }
            } catch {
                DispatchQueue.main.async { if g == self.generation { self.flashSupported = false } }
            }
        }
    }

    /// Writes FlashMode on the body and reports the result; reverts the switch on failure.
    func toggleFlash() {
        guard connected, !rapidActive, !flashBusy, flashSupported != false else { return }
        let want = !flashOn
        let previous = flashOn
        flashBusy = true
        let g = generation
        worker.async { [weak self] in
            guard let self, g == self.generation, let cam = self.camera else { return }
            do {
                try cam.setFlash(on: want)
                let actual = (try? cam.propertyValue(Ptp.PROP_FLASH_MODE)).map { NikonCamera.flashOn($0) }
                DispatchQueue.main.async {
                    guard g == self.generation else { return }
                    self.flashBusy = false
                    self.flashOn = actual ?? want
                    self.flashSupported = true
                    self.log.add("闪光灯: \(self.flashOn ? "开" : "关")")
                    self.setStatus(self.flashOn ? "闪光灯已开启" : "闪光灯已关闭", "闪光模式由机身回报")
                }
            } catch {
                let closed = self.session?.isClosed ?? true
                DispatchQueue.main.async {
                    guard g == self.generation else { return }
                    self.flashBusy = false
                    self.flashOn = previous
                    if closed { self.fatal(error, g: g); return }
                    let msg = self.describe(error)
                    self.log.add("闪光灯设置失败: \(msg)")
                    self.setStatus("闪光灯设置失败", msg)
                    self.alert = CameraAlert(title: "闪光灯", message: msg)
                    self.refreshFlash()
                }
            }
        }
    }

    /// Centre shutter key. 拍摄 = photo capture / movie start-stop (as before);
    /// 静帧 = save the current monitor frame (LUT baked in when preview is on) to Photos.
    func shutterTapped() {
        switch shutterMode {
        case .still:
            saveMonitorFrame(includeLut: true)
        case .capture:
            if videoMode {
                let recording = self.recording == .recording || self.recording == .startAccepted || self.recording == .stopAccepted
                if recording { stopMovie() } else { startMovie() }
            } else {
                capture()
            }
        }
    }

    /// Real remaining still frames for the photo-mode storage tile: `FreeSpaceInImages`
    /// (GetStorageInfo) first, then the body's `ExposureRemaining` reading (0xD1F1).
    var remainingShots: Int? {
        if let n = cardFreeImages { return n }
        if let text = readings[.remaining] {
            let digits = text.filter { $0.isNumber }
            if !digits.isEmpty, let n = Int(digits) { return n }
        }
        return nil
    }

    /// Estimated remaining video recording time from real free bytes + active movie format.
    var remainingVideoText: String? {
        guard let free = cardFreeBytes else { return nil }
        let seconds = RecordEstimator.remainingSeconds(freeBytes: free,
                                                       specLabel: movieSpecLabel ?? "",
                                                       formatLabel: movieFormatLabel ?? "")
        return RecordEstimator.durationText(seconds: seconds)
    }

    // MARK: - Shutter press (photo mode): tap = one frame, hold in a continuous drive = burst
    //
    // Built on `ShutterHoldState` (OpenCine `StillShutterHold`) with one extra guarantee this
    // body needs: a remote release can latch into a run regardless of the drive dial, so the
    // press is always stoppable.
    //   finger-down → plain single-frame release (0x9207);
    //   poll DeviceReady (0x90C8) until the frame completes;
    //   finger still down + continuous drive → open the remote-mode bracket (best effort) and send
    //   the next release; repeat while held;
    //   finger-up → after a short grace period TerminateCapture (0x920C) ends whatever is still
    //   running, first release or chained run alike, so nothing can ever fire unattended;
    //   a second press while a press is active also terminates it (like ending a bulb exposure).

    private let burstLock = NSLock()
    private var burstHoldRequested = false
    private var burstLoopActive = false
    private var burstStopRequested = false

    /// Finger-down on the shutter key in photo mode. Starts the press: the first frame is released
    /// immediately, exactly like a tap, so a quick tap never loses it. A press that arrives while
    /// a previous one is still running asks that run to stop instead of starting another.
    func shutterPressed() {
        burstLock.lock()
        if burstLoopActive {
            // Second press ends the run in flight (bulb / latched burst), like OpenZCine.
            burstStopRequested = true
            burstHoldRequested = false
            burstLock.unlock()
            log.add("快门: 再次按下，停止当前释放")
            worker.async { [weak self] in self?.camera?.terminateCapture() }
            return
        }
        let allowed = connected && !busy && !rapidActive && camera != nil && !videoMode && shutterMode == .capture
        guard allowed else { burstLock.unlock(); return }
        burstLoopActive = true
        burstHoldRequested = true
        burstStopRequested = false
        burstLock.unlock()
        let g = generation
        burstHolding = true
        busy = true
        worker.async { [weak self] in
            guard let self, g == self.generation, let cam = self.camera else {
                self?.finishBurstHold(g, 0)
                return
            }
            let raw = cam.rawPropertyValue(CameraReadout.release.code(movie: false))
            let continuous = CameraReadout.isContinuousRelease(raw)
            self.log.add("快门: 按下 · 释放模式 \(raw.map { "\(CameraReadout.releaseModeLabel($0)) (\(Ptp.hex(UInt16(truncatingIfNeeded: $0))))" } ?? "读取失败") · \(continuous ? "按住连拍" : "单张")")
            var press = ShutterHoldState(continuousDrive: continuous)
            self.runShutterPress(&press, cam: cam, g: g, bracketOpen: false)
        }
    }

    /// Finger-up. The press loop ends whatever is still running after a short grace period, so a
    /// tap keeps its frame while a held burst stops the moment the finger lifts.
    func shutterReleased() {
        burstLock.lock()
        let active = burstLoopActive
        let held = burstHoldRequested
        burstHoldRequested = false
        burstLock.unlock()
        if active && held { log.add("快门: 松开") }
    }

    private func burstStillHeld() -> Bool {
        burstLock.lock(); defer { burstLock.unlock() }
        return burstHoldRequested && !burstStopRequested
    }

    /// Sends one release and polls DeviceReady until it completes, then chains while held.
    /// Runs entirely on the worker queue; every exit path closes the bracket and the press.
    private func runShutterPress(_ press: inout ShutterHoldState, cam: NikonCamera, g: Int, bracketOpen: Bool) {
        var bracketOpen = bracketOpen
        defer {
            if bracketOpen { cam.endBurstBracket() }
            _ = press.fingerUp()
            finishBurstHold(g, press.burstRuns)
        }
        guard g == generation, burstStillHeld() else { return }
        // Capture can be refused with DeviceBusy right after a previous run; retry briefly.
        var sent = false
        for attempt in 0..<6 {
            do {
                try cam.capture()
                sent = true
                break
            } catch PtpSession.Failure.camera(let code) where (code == Ptp.BUSY || code == 0xA004) && attempt < 5 {
                Thread.sleep(forTimeInterval: 0.08)
                continue
            } catch {
                let closed = session?.isClosed ?? true
                log.add("拍照失败 \(describe(error))")
                if closed { DispatchQueue.main.async { self.fatal(error, g: g) } }
                else { DispatchQueue.main.async { if g == self.generation { self.toast = "相机拒绝拍照：\(self.describe(error))" } } }
                return
            }
        }
        guard sent else {
            log.add("拍照失败 相机忙")
            DispatchQueue.main.async { if g == self.generation { self.toast = "相机忙，请稍后再试" } }
            return
        }
        let grace: TimeInterval = 0.6        // finger-up right after release: let the frame finish
        let hardCap: TimeInterval = 8.0     // a release never completing: stop it unattended
        var attempts = 0
        var terminated = false
        while g == generation {
            Thread.sleep(forTimeInterval: 0.12)
            attempts += 1
            let held = burstStillHeld()
            // Finger lifted (or a second press) while something is still running: after the grace
            // period terminate it. This covers the first release too, because this body latches a
            // remote release into a run regardless of the drive dial.
            if !held && !terminated && Double(attempts) * 0.12 >= grace {
                terminated = true
                cam.terminateCapture()
                log.add("快门: 已发送停止释放")
            }
            if Double(attempts) * 0.12 >= hardCap && !terminated {
                terminated = true
                cam.terminateCapture()
                log.add("快门: 释放超时，已发送停止")
            }
            switch cam.stillReleaseState() {
            case .inProgress, .openShutter:
                continue
            case .complete:
                if terminated { return }
                guard burstStillHeld(), press.releaseCompleted() else { return }
                // Finger still down in a continuous drive: chain a burst run. The bracket is best
                // effort — a refusal (release / AF settling) still lets the run fire.
                if !bracketOpen {
                    do { bracketOpen = try cam.beginBurstBracket() }
                    catch { log.add("连拍: 开启远程模式失败 \(describe(error))") }
                    if bracketOpen { log.add("连拍: 第 \(press.burstRuns) 段 · 远程模式 + 连拍上限已开启") }
                }
                do {
                    try cam.capture()
                } catch {
                    let closed = session?.isClosed ?? true
                    log.add("连拍: 续拍失败 \(describe(error))")
                    if closed { DispatchQueue.main.async { self.fatal(error, g: g) } }
                    return
                }
                attempts = 0
                terminated = false
            case .failed:
                // Quiet when a finger-up already terminated the run.
                if !terminated && press.burstRuns == 0 {
                    log.add("拍照: 机身未完成释放")
                    DispatchQueue.main.async { if g == self.generation { self.toast = "相机未能完成拍照" } }
                }
                return
            }
        }
    }

    /// Ends the press on the main queue: clears the busy gate and reports the run count.
    private func finishBurstHold(_ g: Int, _ runs: Int) {
        burstLock.lock()
        burstLoopActive = false
        burstHoldRequested = false
        burstStopRequested = false
        burstLock.unlock()
        DispatchQueue.main.async { [weak self] in
            guard let self else { return }
            if g == self.generation {
                self.busy = false
                self.burstHolding = false
            }
            if runs > 0 {
                self.log.add("连拍结束: 共 \(runs + 1) 次释放")
                if g == self.generation { self.setStatus("连拍结束", "共 \(runs + 1) 次释放") }
            }
        }
    }

    // MARK: - Frame application (MonitorScreen.showFrame)

    private func applyFrame(_ image: CGImage, pixels: (pixels: [UInt8], width: Int, height: Int),
                            focus: LiveFrame.Focus?, scopes: ScopeAnalyzer.Snapshot?) {
        let now = MonitorModel.now()
        let w = image.width, h = image.height
        var updateMetrics = frameMetrics.isEmpty || !hasFrame
        let firstFrame = !hasFrame
        let renewed = firstFrame || now - lastFrameAt >= 1500
        if renewed { rateStart = now; framesInSample = 0; displayedFps = 0; updateMetrics = true }
        else { framesInSample += 1 }
        lastFrameAt = now
        if now - rateStart >= 1000 {
            displayedFps = Double(framesInSample) * 1000 / Double(max(1, now - rateStart))
            rateStart = now; framesInSample = 0; updateMetrics = true
        }
        if updateMetrics { liveFps = displayedFps }
        currentImage = image
        currentPixels = pixels
        focusGeometry = focus
        if let scopes { self.scopes = scopes }
        // Hand the frame to the Metal renderer straight from here: the pixels are already in
        // memory, so the view no longer has to rasterise the CGImage a second time on the main
        // thread, and a frame is shown on the very next display refresh.
        renderer?.enqueue(pixels: pixels.pixels, width: pixels.width, height: pixels.height)
        standby = false
        hasFrame = true
        monitoring = true
        if !notice.isEmpty { notice = "" }
        if updateMetrics {
            var m = "\(w) × \(h)"
            if displayedFps > 0 { m += String(format: " · %.1f fps", displayedFps) }
            if zoom2x { m += " · 2×" }
            frameMetrics = m
            // Tell the diagnostic log what the feed is actually doing, but only when it changes
            // noticeably (else this would be a line per second). The body can only serve frames as
            // fast as one round trip allows, so this shows whether the ceiling is the cable / body
            // or the app.
            if displayedFps > 0, let rtt = transport?.lastLiveRoundTripMs, rtt >= 0 {
                let moved = abs(displayedFps - lastFeedDiagFps) > max(1.0, lastFeedDiagFps * 0.1)
                    || abs(rtt - lastFeedDiagRtt) > max(1.5, lastFeedDiagRtt * 0.1)
                if lastFeedDiag.isEmpty || moved {
                    lastFeedDiagFps = displayedFps; lastFeedDiagRtt = rtt
                    lastFeedDiag = String(format: "预览: %.1f fps · 取帧往返 %.1f ms", displayedFps, rtt)
                    log.add(lastFeedDiag)
                }
            }
        }
    }

    private func refreshFrameStatus() {
        if recording == .recording { /* timer text derived in view */ }
        if !standby, hasFrame, lastFrameAt != 0 {
            let age = MonitorModel.now() - lastFrameAt
            frameStalledSeconds = age >= 1500 ? Int(age / 1000) : nil
        } else {
            frameStalledSeconds = nil
        }
    }

    // MARK: - Standby photo (shown while no live view is running)

    /// Puts the bundled landscape photo into the frame area. Called at launch, after disconnect,
    /// after EndLive and while protection transfer runs, so the app always opens straight into the
    /// main monitor UI with a populated frame instead of an empty idle screen.
    private func enterStandby() {
        if standbyImage == nil { standbyImage = loadStandbyImage() }
        guard let img = standbyImage else {
            standby = false; hasFrame = false
            currentImage = nil; currentPixels = nil; focusGeometry = nil; scopes = nil
            frameMetrics = ""; readings = [:]
            return
        }
        hasFrame = false
        standby = true
        liveFps = 0
        currentImage = img
        currentPixels = rgbaPixels(of: img)
        if let px = currentPixels { renderer?.enqueue(pixels: px.pixels, width: px.width, height: px.height) }
        focusGeometry = nil
        frameStalledSeconds = nil
        frameMetrics = "\(img.width) × \(img.height)"
        readings = [:]
        updateReading(.size, "\(img.width)×\(img.height)")
        updateReading(.program, "M"); updateReading(.shutter, "1/60"); updateReading(.aperture, "f/5.6")
        updateReading(.iso, "100"); updateReading(.whiteBalance, "自动"); updateReading(.picture, "标准")
        updateReading(.ev, "+0.0 EV"); updateReading(.quality, "演示图片"); updateReading(.afArea, "单点")
        updateReading(.release, "单张"); updateReading(.focus, "AF-S"); updateReading(.afArea, "单点")
        #if DEBUG
        // Screenshot aid: `-debugFakeFrame` pretends the standby photo is a live frame, so the
        // full chrome (top bar, tiles, badges) is drawn and can be captured in the simulator,
        // which has no USB camera channel. Debug builds only.
        if ProcessInfo.processInfo.arguments.contains("-debugFakeFrame") { hasFrame = true }
        #endif
        refreshScopes()
    }

    private func loadStandbyImage() -> CGImage? {
        guard let url = Bundle.main.url(forResource: "monitor_standby", withExtension: "jpg"),
              let data = try? Data(contentsOf: url) else { return nil }
        return decodeJPEG([UInt8](data))
    }

    /// Recomputes histogram / waveform for the standby photo on the worker queue.
    private func refreshScopes() {
        guard standby else { return }
        guard histogram || waveform, let px = currentPixels else {
            scopes = nil
            return
        }
        let hist = histogram, wave = waveform
        worker.async { [weak self] in
            guard let self else { return }
            let snap = self.scopeAnalyzer.analyze(pixels: px.pixels, width: px.width, height: px.height,
                                                  bytesPerRow: px.width * 4, bgra: false, histogram: hist, waveform: wave)
            DispatchQueue.main.async {
                guard self.standby else { return }
                self.scopes = snap
            }
        }
    }

    // MARK: - LUT

    private func restoreLut(id: String) {
        if id == LutPreset.identityID { loadIdentityLut(showPanel: false); return }
        if let preset = LutPreset.all.first(where: { $0.id == id }) { loadBuiltInLut(preset, showPanel: false); return }
        if let entry = lutLibrary.entries().first(where: { $0.id == id }) { activeLut = entry }
    }

    func loadIdentityLut(showPanel: Bool) {
        guard !lutLoading else { return }
        lutLoading = true
        worker.async { [weak self] in
            let entry = LutLibrary.Entry(file: nil, name: LutPreset.identityName, id: LutPreset.identityID, lut: CubeLut.identity(17))
            DispatchQueue.main.async { self?.finishLutLoad(entry, showPanel: showPanel) }
        }
    }

    func loadBuiltInLut(_ preset: LutPreset, showPanel: Bool) {
        guard !lutLoading else { return }
        lutLoading = true
        worker.async { [weak self] in
            guard let self else { return }
            do {
                let lut = try MonitorModel.loadBundledLut(preset.asset)
                let entry = LutLibrary.Entry(file: nil, name: preset.label, id: preset.id, lut: lut)
                DispatchQueue.main.async { self.finishLutLoad(entry, showPanel: showPanel) }
            } catch {
                DispatchQueue.main.async { self.failLutLoad(error, showPanel: showPanel) }
            }
        }
    }

    func loadUserLut(_ entry: LutLibrary.Entry, showPanel: Bool = true) {
        guard !lutLoading else { return }
        lutLoading = true
        worker.async { [weak self] in
            guard let self else { return }
            if let lut = self.lutLibrary.read(entry) {
                DispatchQueue.main.async { self.finishLutLoad(LutLibrary.Entry(file: entry.file, name: entry.name, id: entry.id, lut: lut), showPanel: showPanel) }
            } else {
                DispatchQueue.main.async { self.failLutLoad(CubeLut.LutError.invalidLine, showPanel: showPanel) }
            }
        }
    }

    func importLut(from url: URL) {
        guard !lutLoading else { return }
        lutLoading = true
        worker.async { [weak self] in
            guard let self else { return }
            do {
                let entry = try self.lutLibrary.importFile(at: url)
                DispatchQueue.main.async { self.finishLutLoad(entry, showPanel: true) }
            } catch {
                DispatchQueue.main.async { self.failLutLoad(error, showPanel: true) }
            }
        }
    }

    /// The bundle is flat: "looks/soft-skin.cube" → "soft-skin.cube".
    static func loadBundledLut(_ asset: String) throws -> CubeLut {
        let name = (asset as NSString).lastPathComponent
        let base = (name as NSString).deletingPathExtension
        let ext = (name as NSString).pathExtension
        guard let url = Bundle.main.url(forResource: base, withExtension: ext),
              let text = try? String(contentsOf: url, encoding: .utf8) else { throw CubeLut.LutError.invalidLine }
        return try CubeLut.read(text)
    }

    private func finishLutLoad(_ entry: LutLibrary.Entry, showPanel: Bool) {
        lutLoading = false
        activeLut = activeLut == entry ? activeLut : entry
        lutEnabled = true
        saveLutSettings()
        if showPanel { showLutPanel = true }
    }

    private func failLutLoad(_ error: Error, showPanel: Bool) {
        lutLoading = false
        toast = "读取 LUT 失败 · \(describe(error))"
        if showPanel { showLutPanel = true }
    }

    /// Kept for callers that used to switch LUT preview off: preview can no longer be disabled.
    func disableLut() {
        lutEnabled = true
        saveLutSettings()
    }

    func removeCurrentLut() {
        guard let entry = activeLut, let url = entry.file else { return }
        do { try FileManager.default.removeItem(at: url) } catch { toast = "无法移除此 LUT"; return }
        activeLut = nil
        lutEnabled = true
        saveLutSettings()
    }

    func saveLutSettings() {
        guard !lutLoading else { return }
        let d = UserDefaults.standard
        d.set(activeLut?.id ?? "", forKey: "lut.file")
        d.set(true, forKey: "lut.enabled")
        d.set(lutStrength, forKey: "lut.strength")
        d.set(lutSplit, forKey: "lut.split")
        d.set(lutSplitPos, forKey: "lut.splitPos")
        d.set(lutCategory.rawValue, forKey: "lut.category")
        d.set(zebraThreshold, forKey: "zebra")
        d.set(targetFps, forKey: "fps")
    }

    // MARK: - Save frame

    func saveMonitorFrame(includeLut: Bool) {
        guard let image = currentImage, let px = currentPixels else { return }
        let lutSnapshot = (includeLut && lutEnabled && activeLut != nil && lutStrength > 0) ? activeLut : nil
        let strength = Float(lutStrength) / 100
        let applyLut = lutSnapshot?.lut
        worker.async { [weak self] in
            guard let self else { return }
            var pixels = px.pixels
            if let lut = applyLut { lut.applyToRGBA8(&pixels, strength: strength) }
            guard let cg = MonitorModel.image(fromRGBA: pixels, width: px.width, height: px.height),
                  let jpeg = MonitorModel.jpegData(cg, quality: 0.95) else {
                DispatchQueue.main.async { self.toast = "存帧失败：JPEG 编码失败" }
                return
            }
            let name = (applyLut != nil ? "Z30-LUT-" : "Z30-") + String(Int(Date().timeIntervalSince1970 * 1000)) + ".jpg"
            MonitorModel.saveToPhotos(jpeg, name: name) { ok in
                DispatchQueue.main.async {
                    self.toast = ok ? (applyLut != nil ? "已保存带 LUT 取景帧至相册 Z30 监看" : "原始取景帧已保存至相册 Z30 监看") : "存帧失败：无法写入相册"
                }
            }
        }
    }

    // MARK: - Protection transfer

    func toggleProtectedTransfer() {
        guard connected, !busy else { return }
        if rapidActive {
            let g = generation
            worker.async { [weak self] in
                guard let self, g == self.generation else { return }
                self.protectedTransfer = nil
                DispatchQueue.main.async { self.finishProtection("保护速传已关闭") }
            }
            return
        }
        alert = CameraAlert(title: "保护速传",
                            message: "开启后暂停手机监看并扫描存储卡。等待提示“正在监听保护操作”，再到相机回放中按 A（保护）键。手机将接收新设为保护的照片和视频原件。")
    }

    func startProtection() {
        guard connected, !busy, !rapidActive else { return }
        let g = generation
        rapidActive = true
        notice = "正在准备保护速传…"
        worker.async { [weak self] in
            guard let self, g == self.generation, let cam = self.camera else { return }
            do {
                try cam.prepareProtectedTransfer()
                self.streaming = false
                self.nextProtectionStep = 0; self.lastEvents = 0
                let transfer = ProtectedTransfer(cam, { media in try self.saveProtectedMedia(g, media) },
                                                 { message in DispatchQueue.main.async { self.notice = message } })
                self.protectedTransfer = transfer
                DispatchQueue.main.async {
                    self.monitoring = false
                    self.enterStandby()
                    self.phase = .protection
                    self.setStatus("保护速传", "在相机的回放界面选择照片或视频")
                    self.scheduleTick(60)
                }
            } catch {
                let closed = self.session?.isClosed ?? true
                DispatchQueue.main.async {
                    if closed { self.fatal(error, g: g); return }
                    self.streaming = self.streaming && (self.camera?.liveRequested ?? false)
                    self.monitoring = self.streaming
                    if !self.streaming { self.enterStandby() }
                    self.finishProtection("未能开启保护速传：\(self.describe(error))")
                }
            }
        }
    }

    private func finishProtection(_ message: String) {
        rapidActive = false
        phase = streaming ? .streaming : (connected ? .connected : .idle)
        notice = message
        setStatus(message, "")
    }

    private func saveProtectedMedia(_ g: Int, _ media: Ptp.ObjectInfo) throws {
        guard g == generation, foreground else { throw PtpSession.Failure.io("速传已取消") }
        guard let cam = camera else { return }
        var data = [UInt8]()
        try cam.copyMedia(media) { data.append(contentsOf: $0) }
        guard let url = MonitorModel.tempFile(name: media.name) else { throw PtpSession.Failure.io("无法创建临时文件") }
        try Data(data).write(to: url)
        let ok = MonitorModel.saveMediaToPhotos(url, isVideo: media.isVideo)
        try? FileManager.default.removeItem(at: url)
        if !ok { throw PtpSession.Failure.io("相册写入失败") }
    }

    // MARK: - Media page (存储卡中的图像)

    /// Bumped whenever the displayed card changes or the library is reset, so a listing that is
    /// still reading the previous card is discarded instead of overwriting the new card's grid.
    private var mediaGeneration: UInt64 = 0

    /// Reads the camera card's object list and embedded thumbnails on the serial worker. Only
    /// JPEG/HEIF thumbnails are decoded; videos and RAW keep their name/kind card. Refuses
    /// gracefully (notice) while disconnected, recording or busy.
    ///
    /// On a dual-slot body the storage IDs are enumerated first (`NikonCamera.storages()`), the
    /// currently selected card is kept if it is still inserted, otherwise the first card is used,
    /// and only that card's handles are listed (`objectHandles(storage:)`).
    func refreshMediaLibrary() {
        guard connected, !rapidActive, camera != nil else {
            mediaNotice = connected ? "当前状态无法读取存储卡" : "连接相机后可浏览存储卡"
            return
        }
        guard !mediaLoading else { return }
        let g = generation
        mediaGeneration &+= 1
        let listing = mediaGeneration
        let wantedStorage = mediaStorageId
        mediaLoading = true
        mediaNotice = ""
        worker.async { [weak self] in
            guard let self, g == self.generation, let cam = self.camera else { return }
            do {
                let slots = try cam.storages()
                let selected = wantedStorage.flatMap { id in slots.first { $0.id == id } } ?? slots.first
                var handles: [UInt32]
                if let selected {
                    handles = try cam.objectHandles(storage: selected.id)
                } else {
                    // No slot answered GetStorageInfo: fall back to the all-storages listing.
                    handles = try cam.objectHandles()
                }
                var infos: [Ptp.ObjectInfo] = []
                // Newest first; cap the list so a full card cannot stall the UI worker.
                for handle in handles.reversed().prefix(240) {
                    if let info = try? cam.objectInfo(handle) { infos.append(info) }
                }
                var thumbs: [UInt32: CGImage] = [:]
                for info in infos {
                    if thumbs.count >= 80 { break }
                    if info.isVideo { continue }
                    guard let bytes = try? cam.objectThumbnail(info.handle),
                          let image = MonitorModel.decodeImage(bytes, maxPixel: 360) else { continue }
                    thumbs[info.handle] = image
                }
                DispatchQueue.main.async {
                    guard g == self.generation, listing == self.mediaGeneration else { return }
                    self.mediaStorages = slots
                    self.mediaStorageId = selected?.id
                    self.mediaItems = infos
                    self.mediaThumbnails = thumbs
                    self.mediaLoading = false
                    self.mediaNotice = infos.isEmpty ? "存储卡中没有可显示的文件" : ""
                    self.log.add("媒体: \(slots.count) 张卡，读取卡 \(selected.map { Ptp.hex($0.id) } ?? "全部") \(infos.count) 项，缩略图 \(thumbs.count)")
                }
            } catch {
                DispatchQueue.main.async {
                    guard g == self.generation, listing == self.mediaGeneration else { return }
                    self.mediaLoading = false
                    self.mediaNotice = "读取存储卡失败：\(self.describe(error))"
                }
            }
        }
    }

    /// Switches the media page to another card slot and lists it afresh. No-op while a listing
    /// is still underway so the in-flight result stays consistent with the selected card.
    func selectMediaStorage(_ id: UInt32) {
        guard mediaStorageId != id, !mediaLoading else { return }
        mediaStorageId = id
        mediaItems = []; mediaThumbnails = [:]; mediaNotice = ""; mediaPreview = nil
        refreshMediaLibrary()
    }

    /// Loads the full image for one tapped media item into `mediaPreview` (videos and RAW report
    /// their size instead of decoding).
    func loadMediaPreview(_ info: Ptp.ObjectInfo) {
        mediaPreview = MediaPreview(info: info, image: mediaThumbnails[info.handle], loading: true, message: nil)
        guard connected, !rapidActive, camera != nil else {
            mediaPreview?.loading = false
            mediaPreview?.message = "相机未连接"
            return
        }
        let g = generation
        worker.async { [weak self] in
            guard let self, g == self.generation, let cam = self.camera else { return }
            var data = [UInt8]()
            do {
                try cam.copyMedia(info) { data.append(contentsOf: $0) }
                let isImage = info.mimeType?.hasPrefix("image/") ?? false
                if isImage, let image = MonitorModel.decodeImage(data, maxPixel: 1800) {
                    DispatchQueue.main.async {
                        guard g == self.generation, self.mediaPreview?.id == info.handle else { return }
                        self.mediaPreview?.image = image
                        self.mediaPreview?.loading = false
                        self.mediaPreview?.message = nil
                    }
                } else {
                    let size = MonitorModel.byteText(Int64(data.count))
                    let message = info.isVideo
                        ? "视频文件 · \(size)（请在机身或系统相册中播放）"
                        : "该格式无法在 App 内解码预览 · \(size)"
                    DispatchQueue.main.async {
                        guard g == self.generation, self.mediaPreview?.id == info.handle else { return }
                        self.mediaPreview?.loading = false
                        self.mediaPreview?.message = message
                    }
                }
            } catch {
                DispatchQueue.main.async {
                    guard g == self.generation, self.mediaPreview?.id == info.handle else { return }
                    self.mediaPreview?.loading = false
                    self.mediaPreview?.message = "读取失败：\(self.describe(error))"
                }
            }
        }
    }

    func closeMediaPreview() { mediaPreview = nil }

    /// Decodes JPEG/HEIF bytes into a downsampled `CGImage` (thumbnails 360 px, preview 1800 px).
    static func decodeImage(_ bytes: [UInt8], maxPixel: Int) -> CGImage? {
        guard !bytes.isEmpty,
              let src = CGImageSourceCreateWithData(Data(bytes) as CFData, nil) else { return nil }
        let opts: [CFString: Any] = [
            kCGImageSourceCreateThumbnailFromImageAlways: true,
            kCGImageSourceCreateThumbnailWithTransform: true,
            kCGImageSourceThumbnailMaxPixelSize: maxPixel,
            kCGImageSourceShouldCacheImmediately: true,
        ]
        return CGImageSourceCreateThumbnailAtIndex(src, 0, opts as CFDictionary)
    }

    static func byteText(_ v: Int64) -> String {
        let gb = Double(v) / 1_073_741_824
        if gb >= 1 { return String(format: "%.2f GB", gb) }
        let mb = Double(v) / 1_048_576
        return String(format: "%.1f MB", mb)
    }

    // MARK: - Lifecycle

    func appDidEnterBackground() {
        foreground = false
        if !pickingDocument, connected || connecting {
            disconnect(title: "监看已暂停", detail: "返回后可重新连接，录像状态请查看机身")
        }
    }

    func appWillEnterForeground() {
        foreground = true
        // A fresh foreground clears earlier failures and an explicit disconnect; the camera is
        // detected and connected again automatically.
        if !connected {
            autoConnectFailures = 0
            autoConnectScheduled = false
            userDisconnected = false
            autoConnectPollCount = 0
        }
        // iOS suspends the ImageCaptureCore browser while backgrounded; a camera plugged in during
        // that window is only enumerated after a fresh start(). Coming back from Settings should
        // also pick up a newly granted camera permission.
        browser.start()
        if browser.authorizationDenied {
            cameraDenied = true
        } else if cameraDenied {
            cameraDenied = false
        }
        // Auto-connect: a camera that is already listed (or arrives without a delegate callback)
        // is opened without any tap; pollForCamera also covers the system permission prompt.
        DispatchQueue.main.async { [weak self] in
            guard let self, self.foreground, !self.connected, !self.connecting else { return }
            if !self.browser.cameras.isEmpty { self.autoConnect() } else { self.pollForCamera() }
        }
    }

    // MARK: - Image helpers

    private func decodeJPEG(_ bytes: [UInt8]) -> CGImage? {
        guard let src = CGImageSourceCreateWithData(Data(bytes) as CFData, nil),
              let img = CGImageSourceCreateImageAtIndex(src, 0, nil) else { return nil }
        if img.width <= 0 || img.height <= 0 || img.width * img.height > 12_000_000 { return nil }
        return img
    }

    private func rgbaPixels(of image: CGImage) -> (pixels: [UInt8], width: Int, height: Int)? {
        let w = image.width, h = image.height
        var pixels = [UInt8](repeating: 0, count: w * h * 4)
        guard let ctx = CGContext(data: &pixels, width: w, height: h, bitsPerComponent: 8, bytesPerRow: w * 4,
                                  space: CGColorSpace(name: CGColorSpace.sRGB)!,
                                  bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue) else { return nil }
        ctx.interpolationQuality = .none
        ctx.draw(image, in: CGRect(x: 0, y: 0, width: w, height: h))
        return (pixels, w, h)
    }

    static func image(fromRGBA pixels: [UInt8], width: Int, height: Int) -> CGImage? {
        var px = pixels
        guard let ctx = CGContext(data: &px, width: width, height: height, bitsPerComponent: 8, bytesPerRow: width * 4,
                                  space: CGColorSpace(name: CGColorSpace.sRGB)!,
                                  bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue) else { return nil }
        return ctx.makeImage()
    }

    static func jpegData(_ image: CGImage, quality: CGFloat) -> Data? {
        let data = NSMutableData()
        guard let dst = CGImageDestinationCreateWithData(data, "public.jpeg" as CFString, 1, nil) else { return nil }
        CGImageDestinationAddImage(dst, image, [kCGImageDestinationLossyCompressionQuality: quality] as CFDictionary)
        return CGImageDestinationFinalize(dst) ? data as Data : nil
    }

    static func tempFile(name: String) -> URL? {
        let url = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString + "-" + name)
        return url
    }

    /// Writes into the Photos library (requires NSPhotoLibraryAddUsageDescription). Album name "Z30 监看".
    static func saveToPhotos(_ data: Data, name: String, completion: @escaping (Bool) -> Void) {
        guard let url = tempFile(name: name) else { completion(false); return }
        do { try data.write(to: url) } catch { completion(false); return }
        let ok = saveMediaToPhotos(url, isVideo: false)
        try? FileManager.default.removeItem(at: url)
        completion(ok)
    }

    static func saveMediaToPhotos(_ url: URL, isVideo: Bool) -> Bool {
        let semaphore = DispatchSemaphore(value: 0)
        var success = false
        PHPhotoLibrary.shared().performChanges({
            if isVideo {
                _ = PHAssetChangeRequest.creationRequestForAssetFromVideo(atFileURL: url)
            } else {
                _ = PHAssetChangeRequest.creationRequestForAssetFromImage(atFileURL: url)
            }
        }) { ok, _ in
            success = ok
            semaphore.signal()
        }
        _ = semaphore.wait(timeout: .now() + 10)
        return success
    }

    static let helpText = """
    1. 使用支持数据传输的 USB-C 数据线，连接相机与手机。
    2. 相机：设定菜单 → USB → MTP/PTP。若找不到此项，请核对固件版本。
    3. 建议先将相机“USB 供电”设为禁用，并使用充足电量的相机电池。
    4. 插入可用存储卡，展开镜头，退出机身菜单。
    5. 插好数据线并允许系统“相机”访问权限后，应用会自动检测相机、建立连接并开启监看，无需手动确认。

    照片 / 视频模式由机身自己的“照片/视频”开关决定，应用内不提供切换，顶部会显示机身回报的当前模式。请先建立监看，再开始录像。若录像时断线，请先在机身停止录像，再重连。

    曝光与优化校准设置受机身模式限制。手机放大仅放大预览，不能提高预览分辨率。
    """

    /// Project homepage (设置 → 帮助与诊断 → 连接帮助).
    /// "1.0.4" (or "1.0.4 (7)" when the build number is set) read from the bundle, so the shown
    /// version always matches the packaged ipa without editing any source string.
    static var appVersionString: String {
        let info = Bundle.main.infoDictionary
        let short = info?["CFBundleShortVersionString"] as? String ?? "—"
        let build = info?["CFBundleVersion"] as? String ?? ""
        return build.isEmpty || build == "1" ? short : "\(short) (\(build))"
    }

    static let projectHomepage = URL(string: "https://github.com/Fontaine-superstar/nikon-monitor-ios")!

    /// Opens the project homepage in Safari. Handed the model's UIKit import so the call site in
    /// the settings list stays a plain closure.
    static func openProjectHomepage() {
        UIApplication.shared.open(projectHomepage)
    }
}

import Photos
import UIKit
