import CoreImage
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

    // MARK: - Camera connection information (Settings → 相机连接信息)

    /// Identity reported by the body's PTP GetDeviceInfo at connect time. Cleared on disconnect or
    /// when the connection drops, so the Settings screen never shows stale device data.
    @Published var cameraManufacturer = ""
    @Published var cameraFirmwareVersion = ""
    @Published var cameraPtpOperations: Set<UInt16> = []
    @Published var cameraPtpProperties: Set<UInt16> = []
    /// "USB" while a live camera session is attached; empty when disconnected.
    @Published var cameraTransportName = ""
    /// When the current camera session became ready (local time).
    @Published var cameraConnectedAt: Date?
    @Published var connected = false
    @Published var connecting = false
    /// True when iOS denied ImageCaptureCore camera access; the center card then offers Settings.
    @Published var cameraDenied = false
    @Published var busy = false
    /// Identifies the operation that owns `busy`. A late completion from an older action (for
    /// example a write followed immediately by opening another field) must never clear the busy
    /// gate owned by the newer action; otherwise two PTP transactions could overlap on the one
    /// session. Main thread only.
    private var busyToken: UInt64 = 0
    /// True once a live camera frame has arrived (live view is producing frames).
    @Published var hasFrame = false
    /// True while the bundled standby photo is shown in the frame area (launch, disconnected,
    /// after EndLive).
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
                if oldValue != .startAccepted || recording != .recording {
                    DispatchQueue.main.async { [weak self] in self?.syncGyroRecording() }
                }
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

    /// Extra continuous-drive speed setting read from the body while the drive dial is open,
    /// shown as a second dial column in the p2 popup when available. Burst frame count is not
    /// offered: holding the shutter and releasing it controls a burst.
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
    /// iPad monitor canvas: fill the preview area with the frame (aspect-fill, cropping the
    /// long edge) instead of letterboxing it with black bands. Defaults to on for iPad (the
    /// operator asked for the iPad's black edges to go away); the Settings switch lets the
    /// user return to the complete uncropped aspect-fit picture. iPhone is always aspect-fit.
    @Published var aspectFillPreview: Bool = UserDefaults.standard.object(forKey: "preview.aspectFill") as? Bool
        ?? (UIDevice.current.userInterfaceIdiom == .pad) {
        didSet { UserDefaults.standard.set(aspectFillPreview, forKey: "preview.aspectFill") }
    }
    /// Preview resolution requested from the body's LiveViewImageSize (0xD1AC): 0 = body
    /// default (not sent), 1 QVGA / 2 VGA / 3 XGA. Settings → 监看显示 → 预览分辨率.
    @Published var previewSizeRAW: Int = 0 {
        didSet {
            guard previewSizeRAW != oldValue else { return }
            UserDefaults.standard.set(previewSizeRAW, forKey: "preview.sizeRaw")
        }
    }
    @Published var previewSizeOptions: [(raw: Int64, label: String)] = []
    @Published var previewSizeCurrent: Int64 = 0
    @Published var previewSizeBusy = false
    @Published var previewSizeStatus = ""
    private(set) var previewSizeApplied = false
    @Published var fullScreen = false

    // MARK: - On-screen element switches (设置 → 辅助监看)

    /// The five items that can be drawn over the live picture. Each switch turns the WHOLE item
    /// off — the view is not rendered at all — rather than blanking its graphics or text while it
    /// keeps occupying its place. All default to on, which is the behaviour before these existed.
    enum OverlayItem: String, CaseIterable, Identifiable {
        case topBar, bottomTiles, statusBadges, afBrackets, splitHandle
        // Independent HUD module switches available in the 辅助监看 panel. They sit in addition
        // to the coarse bottomTiles switch (Settings → 画面元素) so every HUD module can be turned
        // on/off without affecting the others.
        case waveform, histogram, storage, format, mic
        var id: String { rawValue }
        var title: String {
            switch self {
            case .topBar: return "顶部信息条"
            case .bottomTiles: return "底部信息块"
            case .statusBadges: return "状态徽标"
            case .afBrackets: return "AF 对焦框"
            case .splitHandle: return "分屏分割线"
            case .waveform: return "波形图"
            case .histogram: return "直方图"
            case .storage: return "存储卡 / 剩余张数"
            case .format: return "照片 / 视频格式"
            case .mic: return "麦克风信息"
            }
        }
        var subtitle: String {
            switch self {
            case .topBar: return "焦距 · 快门 · 光圈 · ISO · WB · 时间码"
            case .bottomTiles: return "波形图 · 直方图 · 剩余张数 · 格式 · 麦克风"
            case .statusBadges: return "录像计时 · 画面卡顿提示"
            case .afBrackets: return "相机回报的对焦区域"
            case .splitHandle: return "LUT 原画对比的分界线"
            case .waveform: return "亮度波形图块"
            case .histogram: return "RGB 直方图块"
            case .storage: return "剩余张数 / 剩余录制时间"
            case .format: return "照片或视频当前格式"
            case .mic: return "相机 LiveView 双声道电平"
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

    /// Whether an individual HUD module is visible in the 辅助监看 sense. This is independent
    /// from the coarse Settings → 画面元素 grouping (overlayShown(.bottomTiles/.topBar/...)).
    func hudShown(_ item: OverlayItem) -> Bool { overlayShown(item) }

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
    /// Completion of the current photo-shutter job. Only `.active` blocks another exposure.
    @Published var photoExportStage: PhotoExportStage = .idle
    @Published var flashOn = false
    /// nil = not queried yet, true = flash mode writable, false = body has no flash setting.
    @Published var flashSupported: Bool?
    @Published var flashBusy = false
    @Published var flashChoices: [NikonCamera.FlashChoice] = []
    @Published var flashRaw: Int64?
    @Published var flashStatus = "尚未读取"
    /// Microphone adjustment popup, opened by tapping the 麦克风信息 HUD tile. Controls are
    /// populated only from the camera's writable descriptors (movie microphone properties).
    @Published var micControls: [MicrophoneControlDisplay] = []
    @Published var micControlBusy = false
    @Published var micControlNotice = ""
    struct MicrophoneChoice: Identifiable, Equatable { let raw: Int64; let label: String; var id: Int64 { raw } }
    struct MicrophoneControlDisplay: Identifiable, Equatable {
        let control: MicrophoneControl
        let label: String
        let current: Int64
        let choices: [MicrophoneChoice]
        var id: String { control.id }
    }

    /// Right-rail focus popup (对焦模式) controls: mode and AF area, descriptor-driven.
    @Published var focusModeOptions: [String] = []
    @Published var focusModeCurrent: String?
    @Published var focusAreaOptions: [String] = []
    @Published var focusAreaCurrent: String?
    @Published var focusControlBusy = false
    @Published var focusControlStatus = "尚未读取"
    @Published var focusControlEditable = false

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
    // The former 2× magnification switch is removed (its only effect was a magnification label).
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
        /// JPEG bytes ready for the system share sheet / Photos save. For a RAW this is the
        /// decoded embedded JPEG preview, not the raw sensor data.
        var shareData: Data?
        var shareFilename: String?
    }
    @Published var mediaItems: [Ptp.ObjectInfo] = []
    @Published var mediaThumbnails: [UInt32: CGImage] = [:]
    @Published var mediaLoading = false
    @Published var mediaNotice = ""
    @Published var mediaPreview: MediaPreview?
    /// A temporary image file chosen for the system share sheet (AirDrop / Files / Mail …).
    @Published var mediaShareURL: URL?
    @Published var mediaSaveRunning = false
    /// Storage slots the body reports as inserted (one per card; two on a dual-slot body).
    @Published var mediaStorages: [NikonCamera.StorageSlot] = []
    /// The card the media page is listing; nil means "all cards" (before any enumeration, or
    /// a single-slot body where there is nothing to switch).
    @Published var mediaStorageId: UInt32?

    // Scopes / focus overlay
    @Published var scopes: ScopeAnalyzer.Snapshot?
    @Published var focusGeometry: LiveFrame.Focus?
    /// Camera live-view header state, published with each decoded frame. The virtual horizon
    /// and stereo sound meter come from the camera itself (not the phone), in the same header
    /// the app already reads for the AF box; no extra PTP traffic is sent for them.
    @Published var cameraMetadata: NikonLiveMetadata?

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

    enum Phase { case idle, connected, streaming }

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
    /// User-visible camera label for gyroscope records; set on connection.
    static var sharedCameraLabel: String = "Nikon"
    private var gyroLastRecording: Bool = false
    private var targetFps = MonitorModel.defaultFps
    private var nextFrame: Int64 = 0
    private var lastEvents: Int64 = 0
    private var lastScopeAt: Int64 = 0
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
    /// The body was in video (CAMERA_MODE remote control was held) and the lever is back
    /// on photo. Clear CAMERA_MODE[0] until the body accepts it — retried by each mode probe.
    private var pendingBodyControlRestore = false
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
        previewSizeRAW = max(0, min(3, d.integer(forKey: "preview.sizeRaw")))
        #if DEBUG
        // Screenshot aid only: seed the connected-camera preview-size picker on the simulator.
        if ProcessInfo.processInfo.arguments.contains("-debugPreviewSize") {
            previewSizeOptions = NikonCamera.liveViewSizeChoices
            previewSizeCurrent = 2
            previewSizeApplied = true
        }
        #endif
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

    var canStartPreview: Bool { connected && !busy && !monitoring }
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
                                message: "请到 \(UIDevice.current.userInterfaceIdiom == .pad ? "iPad" : "iPhone")「设置 > 隐私与安全性 > 相机」中打开 Nikon Monitor 的开关，然后回到这里重新连接。")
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
                        // Read the preview-size descriptor before the first live-view start; the
                        // chosen value (if any) is written after the body accepted body control.
                        let sizeDescriptor = cam.liveViewSizeDescriptor()
                        // Only the choices the camera's descriptor actually advertises — never
                        // a made-up ladder (a body may allow only QVGA/VGA, or none).
                        let sizeChoices: [(raw: Int64, label: String)] = NikonCamera.liveViewSizeChoices.filter { choice in
                            guard let d = sizeDescriptor else { return false }
                            if !d.choices.isEmpty { return d.choices.contains(choice.raw) }
                            if d.range { return choice.raw >= d.min && choice.raw <= d.max }
                            return false
                        }
                        let sizeCurrent = cam.currentLiveViewSize()
                        let sizeWritable = sizeDescriptor?.writable ?? false
                        Task { @MainActor in
                            guard g == self.generation, self.foreground else { return }
                            self.transport = t; self.session = s; self.camera = cam; self.monitorProbe = probe
                            self.connected = true; self.connecting = false
                            self.cameraModel = cam.info.model
                            MonitorModel.sharedCameraLabel = cam.info.model
                            self.cameraManufacturer = cam.info.manufacturer
                            self.cameraFirmwareVersion = cam.info.version
                            self.cameraPtpOperations = cam.info.operations
                            self.cameraPtpProperties = cam.properties
                            self.cameraTransportName = "USB"
                            self.cameraConnectedAt = Date()
                            self.setStatus("\(cam.info.model) 已连接", "拍照／视频请在机身切换")
                            self.notice = "相机已连接"
                            self.phase = .connected
                            self.videoMode = false; self.appModeKnown = false; self.liveFps = 0; self.wbKelvin = nil
                            self.movieSpecLabel = nil; self.movieFormatLabel = nil; self.movieToneLabel = nil
                            self.photoPictureLabel = nil
                            self.wbTuneAvailable = false; self.wbTuneValue = nil
                            self.cardFreeImages = nil; self.cardFreeBytes = nil; self.cardTotalBytes = nil
                            self.autoConnectFailures = 0
                            self.previewSizeOptions = sizeWritable ? sizeChoices : []
                            self.previewSizeCurrent = sizeCurrent
                            self.previewSizeApplied = sizeWritable
                            self.scheduleTick(100)
                            self.refreshFlash()
                            self.refreshFocusControls()
                            self.applyPreviewSizeOnConnect()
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
        connected = false; connecting = false; cameraDenied = false; busy = false
        cameraManufacturer = ""; cameraFirmwareVersion = ""
        cameraPtpOperations = []; cameraPtpProperties = []
        cameraTransportName = ""; cameraConnectedAt = nil
        busyToken &+= 1
        streaming = false; monitoring = false; phase = .idle
        frameStalledSeconds = nil
        recording = .unknown; recordingSince = nil; pendingSince = nil
        focalLengthMM = nil; cardFreeBytes = nil; cardTotalBytes = nil; cardFreeImages = nil
        photoExportStage = .idle
        photoSavedDismissToken &+= 1
        isoAutoAvailable = false; isoAutoOn = false; isoAutoProperty = nil
        driveRawProbes = []; driveExtras = []; currentReleaseRaw = nil
        flashOn = false; flashSupported = nil; flashBusy = false
        flashChoices = []; flashRaw = nil; flashStatus = "尚未读取"
        focusModeOptions = []; focusModeCurrent = nil; focusAreaOptions = []; focusAreaCurrent = nil
        focusControlBusy = false; focusControlStatus = "尚未读取"; focusControlEditable = false
        previewSizeOptions = []; previewSizeCurrent = 0; previewSizeBusy = false; previewSizeApplied = false
        micControls = []; micControlBusy = false; micControlNotice = ""
        videoMode = false; appModeKnown = false; liveFps = 0; wbKelvin = nil; movieSpecLabel = nil
        mediaItems = []; mediaThumbnails = [:]; mediaLoading = false; mediaNotice = ""
        if let url = mediaShareURL { try? FileManager.default.removeItem(at: url) }
        mediaShareURL = nil
        mediaPreviewRequest &+= 1
        mediaPreviewCache.removeAll()
        mediaPreview = nil
        mediaStorages = []; mediaStorageId = nil; mediaGeneration &+= 1
        enterStandby()
        notice = "\(title)\n\(detail)"
        setStatus(title, detail)
    }

    private func fatal(_ error: Error, g: Int) {
        log.add("连接中止 \(describe(error))")
        let s = session
        worker.async { s?.abort() }
        session = nil; camera = nil; monitorProbe = nil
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

    // MARK: - Busy ownership

    /// Takes exclusive ownership of the command gate on the main thread. Returns the new token;
    /// the completion must call `releaseBusy(token:)`, so a stale completion cannot release a
    /// newer operation's gate.
    private func claimBusy() -> UInt64 {
        busyToken &+= 1
        busy = true
        return busyToken
    }

    /// Releases the gate only if `token` still owns it. On the main thread.
    private func releaseBusy(token: UInt64) {
        guard token == busyToken else { return }
        busy = false
    }

    // MARK: - Actions (generic "run on worker, report" wrapper = MainActivity.action)

    private func action(_ label: String, _ op: @escaping (NikonCamera) throws -> Void, onSuccess: (() -> Void)? = nil,
                        quiet: Bool = false) {
        guard connected, !busy else { return }
        let g = generation
        let token = claimBusy()
        worker.async { [weak self] in
            guard let self, g == self.generation, let cam = self.camera else { return }
            do {
                try op(cam)
                let rec = cam.recording
                DispatchQueue.main.async {
                    guard g == self.generation else { return }
                    self.releaseBusy(token: token)
                    self.setStatus(label, "拍照／视频请在机身切换")
                    self.recording = rec
                    onSuccess?()
                }
            } catch {
                let closed = self.session?.isClosed ?? true
                DispatchQueue.main.async {
                    guard g == self.generation else { return }
                    if closed { self.fatal(error, g: g); return }
                    self.releaseBusy(token: token)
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
                self.log.add("操作错误 \(label): \(self.describe(error))")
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

    /// Writes the persisted preview size (if the user chose one and the body accepts it) at
    /// connection time. Runs on the worker so it never blocks the main thread.
    private func applyPreviewSizeOnConnect() {
        guard previewSizeRAW > 0, previewSizeApplied else { return }
        let g = generation
        let want = previewSizeRAW
        worker.async { [weak self] in
            guard let self, g == self.generation, let cam = self.camera else { return }
            do {
                _ = try cam.setLiveViewImageSize(Int64(want))
                self.log.add("预览分辨率: 请求 \(want) 已写入")
            } catch {
                self.log.add("预览分辨率: 写入失败 \(error)")
            }
        }
    }

    /// Settings → 监看显示 → 预览分辨率. Applies immediately (headless live view restart not
    /// needed: the next GetLiveViewImage returns the new frame size) and persists.
    func setPreviewSize(_ raw: Int) {
        guard previewSizeApplied, let cam = camera else { return }
        let g = generation
        let want = Int64(raw)
        previewSizeBusy = true
        worker.async { [weak self] in
            guard let self, g == self.generation else { return }
            do {
                _ = try cam.setLiveViewImageSize(want)
                DispatchQueue.main.async {
                    self.previewSizeCurrent = want
                    self.previewSizeRAW = raw
                    self.previewSizeBusy = false
                    self.log.add("预览分辨率: 已切换为 \(raw)")
                }
            } catch {
                DispatchQueue.main.async {
                    self.previewSizeBusy = false
                    self.alert = CameraAlert(title: "无法设置预览分辨率", message: self.describe(error))
                }
            }
        }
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
        guard connected, !busy else {
            log.add("触控对焦: 未发出 · 相机忙或连接不可用")
            return
        }
        let area = readings[.afArea] ?? CameraReadout.unavailable
        guard FocusTouchPolicy.isMovablePoint(area: area) else {
            let message = "当前对焦区域「\(area)」不支持点按移动对焦点，请在机身或对焦区域菜单选择可移动的区域"
            log.add("触控对焦: 未发出 · \(message)")
            toast = message
            return
        }
        let px = geometry.cameraX(x), py = geometry.cameraY(y)
        log.add("触控对焦: 发送 (\(px), \(py)) · 当前区域 \(area)")
        action("对焦点已移动并完成对焦") { try $0.focusAt(x: px, y: py) }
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
        guard !busy, connected || standby else { return }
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
                // First show the primary dial as soon as its own descriptor is in. The extra
                // descriptor probes below (drive speed/count, ISO Auto, WB extras, picture
                // names) used to run before this main-queue hop: opening 连拍 or 防抖 showed
                // only "正在读取…" for several PTP round trips, and a bad descriptor could
                // stretch that into seconds. Now the panel appears after one round trip and
                // fills in its extra column when the probes finish.
                DispatchQueue.main.async {
                    guard g == self.generation, edit == self.exposureRevision else { return }
                    if field == .iso {
                        self.isoAutoAvailable = false; self.isoAutoOn = false; self.isoAutoProperty = nil
                    }
                    if field == .release { self.driveRawProbes = [] }
                    // Picture Control writability depends on the current tone mode. Skip its
                    // first publish until that check has completed so a locked dial is never
                    // offered and then withdrawn.
                    if field != .picture {
                        self.showProperty(field, movie: movie, edit: edit, property: prop, prefix: "机身 ")
                    }
                }
                if edit != self.exposureRevision { return }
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
                // Continuous-drive extra: only the speed setting (BurstInterval 0x5019 and
                // Nikon continuous-speed custom properties 0xD068 / 0xD186). The former
                // 连拍张数 setting is intentionally not read or offered: a held shutter is
                // stopped by finger-up, not by a frame count.
                var driveProbes: [(UInt16, Ptp.Property)] = []
                if field == .release {
                    for code in [UInt16(0x5019), 0xD068, 0xD186, 0xD1B4] {
                        // The operator may have closed or switched the panel while these serial
                        // probes were running: stop instead of occupying the worker queue for a
                        // description nobody will see.
                        if edit != self.exposureRevision { return }
                        if let p = try? cam.describe(code) {
                            driveProbes.append((code, p))
                            self.log.add("连拍附加: \(Ptp.hex(code)) 可写=\(p.writable) 当前=\(p.value) 范围=\(p.range) \(p.min)...\(p.max)/\(p.step) 选项=\(p.choices.count)")
                        } else {
                            self.log.add("连拍附加: \(Ptp.hex(code)) 不可读")
                        }
                    }
                }
                DispatchQueue.main.async {
                    guard g == self.generation, edit == self.exposureRevision else { return }
                    var refresh = false
                    if let pictureNames {
                        if movie { self.moviePictureNames = pictureNames }
                        else { self.stillPictureNames = pictureNames }
                        self.log.add("优化校准名称: 照片 \(self.stillPictureNames.names.count) · 视频 \(self.moviePictureNames.names.count)")
                        refresh = true
                    }
                    if field == .iso {
                        self.isoAutoProperty = isoAutoProbe
                        self.isoAutoAvailable = isoAutoProbe != nil
                        self.isoAutoOn = (isoAutoProbe?.value ?? 0) != 0
                        if isoAutoProbe != nil {
                            self.updateReading(.autoIso, self.isoAutoOn ? "开" : "关")
                        }
                        refresh = true
                    }
                    if field == .release {
                        self.driveRawProbes = driveProbes
                        // Rebuild the base dial with the freshly probed speed/count column.
                        refresh = true
                    }
                    if refresh {
                        // Only the late extra properties re-render here. The primary descriptor
                        // was published above; re-applying pictureLock after this refresh would
                        // hide a dial the user may already be adjusting.
                        self.showProperty(field, movie: movie, edit: edit, property: prop, prefix: "机身 ",
                                          lockReason: field == .picture ? pictureLock : nil,
                                          isoAutoOverride: field == .iso ? self.isoAutoOn : nil)
                    }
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
        if field == .release {
            currentReleaseRaw = property.value
            // Clear before every mode/re-read decision. If this descriptor is read-only or the
            // new drive mode has no writable speed, no stale speed column remains on screen.
            driveExtras = []
        }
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
        guard connected, !busy, let field = editingField, let property = editingProperty,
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
        let token = claimBusy()
        exposureStatus = "正在写入"
        worker.async { [weak self] in
            guard let self, g == self.generation, let cam = self.camera else { return }
            guard edit == self.exposureRevision else {
                DispatchQueue.main.async { self.releaseBusy(token: token) }
                return
            }
            do {
                try cam.setProperty(property, value)
                self.readAppliedProperty(g, field, movie, edit, value, 0, token: token)
            } catch {
                let closed = self.session?.isClosed ?? true
                DispatchQueue.main.async {
                    guard g == self.generation else { return }
                    if closed { self.fatal(error, g: g); return }
                    self.finishPropertyWrite(field, movie: movie, edit: edit, actual: nil, error: error, result: "写入失败", token: token)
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
        let token = claimBusy()
        exposureStatus = "正在写入"
        worker.async { [weak self] in
            guard let self, g == self.generation, let cam = self.camera else { return }
            guard edit == self.exposureRevision else {
                DispatchQueue.main.async { self.releaseBusy(token: token) }
                return
            }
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
                    self.releaseBusy(token: token)
                    guard self.videoMode == movie else { return }
                    let autoOn = actualAuto.map { $0.value != 0 } ?? wantAuto
                    self.isoAutoOn = autoOn
                    self.isoAutoProperty = actualAuto ?? autoProp
                    self.isoAutoAvailable = self.isoAutoProperty != nil
                    self.updateReading(.autoIso, autoOn ? "开" : "关")
                    if let actualIso {
                        self.showProperty(field, movie: movie, edit: edit, property: actualIso,
                                          prefix: "",
                                          isoAutoOverride: autoOn)
                        if wantAuto {
                            self.exposureStatus = "自动"
                            self.exposureHelp = "已同步机身自动 ISO"
                        }
                    } else if edit == self.exposureRevision {
                        self.exposureOptions = wantAuto ? ["自动"] : self.exposureOptions
                        self.exposureSelected = wantAuto ? 0 : index
                        self.exposureStatus = wantAuto ? "自动" : label
                    }
                }
            } catch {
                let closed = self.session?.isClosed ?? true
                DispatchQueue.main.async {
                    guard g == self.generation else { return }
                    if closed { self.fatal(error, g: g); return }
                    self.finishPropertyWrite(field, movie: movie, edit: edit, actual: nil, error: error, result: "写入失败", token: token)
                }
            }
        }
    }

    // MARK: - Continuous-drive extra settings (速度设置 / 连拍张数)

    private func refreshDriveExtras(releaseRaw: Int64?) {
        guard let raw = releaseRaw,
              DriveSpeedAvailability.allowed(releaseRaw: raw, editable: editingField == .release && exposureEditable),
              let speed = driveSpeedSelection(releaseRaw: raw) else {
            if !driveExtras.isEmpty { driveExtras = [] }
            return
        }
        driveExtras = [speed]
    }

    /// Returns only a burst-speed setting the camera currently advertises as writable for the
    /// selected continuous release mode. If the body exposes no writable speed for that mode
    /// (e.g. C15/C30/C60/C120 or single/self-timer), nil is returned and the whole second column
    /// and its "释放模式" label are hidden rather than showing a misleading/disabled control.
    private func driveSpeedSelection(releaseRaw: Int64) -> DriveExtra? {
        let rawU16 = UInt16(truncatingIfNeeded: releaseRaw)
        let speedOrder: [UInt16]
        switch rawU16 {
        case 0x8010: speedOrder = [0xD068, 0x5019, 0xD186]
        case 0x0002, 0x8019: speedOrder = [0xD186, 0x5019, 0xD068]
        default: speedOrder = [0x5019]
        }
        for code in speedOrder {
            guard let p = driveRawProbes.first(where: { $0.code == code })?.property, p.writable,
                  let options = Self.driveExtraOptions(code: code, property: p),
                  options.values.count > 1 else { continue }
            return DriveExtra(id: Ptp.hex(code), code: code, title: "速度设置",
                              labels: options.labels, values: options.values,
                              selected: options.values.firstIndex(of: p.value) ?? -1)
        }
        // No camera-advertised, writable burst speed -> caller hides the whole speed column.
        // 连拍张数 (0x5018 / D069) remains intentionally unexposed; the photographer chooses the file count on the body.
        return nil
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
        guard connected, !busy, editingField == .release, camera != nil else { return }
        guard let extra = driveExtras.first(where: { $0.code == code }), index >= 0, index < extra.values.count,
              let probeProperty: Ptp.Property = driveRawProbes.first(where: { $0.code == code })?.property
        else { return }
        let probe = (code: code, property: probeProperty)
        let value = extra.values[index]
        let label = extra.labels[index]
        let movie = videoMode
        let g = generation
        log.add("写入 \(extra.title): \(Ptp.hex(code)) = \(value)（\(label)）")
        let token = claimBusy()
        exposureStatus = "正在写入"
        worker.async { [weak self] in
            guard let self, g == self.generation, let cam = self.camera else { return }
            do {
                try cam.setProperty(probe.property, value)
                Thread.sleep(forTimeInterval: 0.1)
                let actual = try? cam.describe(code)
                DispatchQueue.main.async {
                    guard g == self.generation else { return }
                    self.releaseBusy(token: token)
                    guard self.videoMode == movie else { return }
                    if let actual {
                        if let i = self.driveRawProbes.firstIndex(where: { $0.code == code }) {
                            self.driveRawProbes[i] = (code, actual)
                        }
                        self.refreshDriveExtras(releaseRaw: self.currentReleaseRaw)
                        self.exposureStatus = label
                        self.exposureHelp = "滑动选择，松手应用"
                        self.log.add("连拍设置已写: \(Ptp.hex(code)) = \(actual.value)")
                    } else {
                        self.exposureStatus = label
                    }
                }
            } catch {
                let closed = self.session?.isClosed ?? true
                DispatchQueue.main.async {
                    guard g == self.generation else { return }
                    self.releaseBusy(token: token)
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

    private func readAppliedProperty(_ g: Int, _ field: CameraReadout, _ movie: Bool, _ edit: Int,
                                     _ requested: Int64, _ attempt: Int, token: UInt64) {
        guard g == generation, let cam = camera else { return }
        do {
            let actual = try cam.describe(field.code(movie: movie))
            if actual.value != requested && attempt < 4 {
                worker.asyncAfter(deadline: .now() + 0.18) { [weak self] in
                    self?.readAppliedProperty(g, field, movie, edit, requested, attempt + 1, token: token)
                }
            } else {
                DispatchQueue.main.async {
                    self.finishPropertyWrite(field, movie: movie, edit: edit, actual: actual, error: nil,
                                             result: "", token: token)
                }
            }
        } catch {
            let closed = session?.isClosed ?? true
            if closed { DispatchQueue.main.async { self.fatal(error, g: g) }; return }
            if case PtpSession.Failure.camera = error, attempt < 4 {
                worker.asyncAfter(deadline: .now() + 0.18) { [weak self] in
                    self?.readAppliedProperty(g, field, movie, edit, requested, attempt + 1, token: token)
                }
            } else {
                DispatchQueue.main.async {
                    self.finishPropertyWrite(field, movie: movie, edit: edit, actual: nil, error: error, result: "", token: token)
                }
            }
        }
    }

    private func finishPropertyWrite(_ field: CameraReadout, movie: Bool, edit: Int,
                                     actual: Ptp.Property?, error: Error?, result: String, token: UInt64) {
        releaseBusy(token: token)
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
        guard connected, !busy, editingField == .whiteBalance, camera != nil else { return }
        let movie = videoMode
        let g = generation
        let token = claimBusy()
        exposureStatus = "正在写入色温 \(kelvin)K"
        exposureHelp = ""
        worker.async { [weak self] in
            guard let self, g == self.generation, let cam = self.camera else { return }
            do {
                try cam.setColorTemperature(kelvin, movie: movie)
                let extras = cam.whiteBalanceExtras(movie: movie)
                let actual = extras.kelvin ?? kelvin
                DispatchQueue.main.async {
                    guard g == self.generation else { return }
                    self.releaseBusy(token: token)
                    if self.videoMode == movie {
                        self.applyWhiteBalanceExtras(extras, movie: movie)
                        self.exposureStatus = "\(actual)K"
                        self.exposureHelp = ""
                        self.log.add("白平衡色温: \(actual)K")
                    }
                }
            } catch {
                let closed = self.session?.isClosed ?? true
                DispatchQueue.main.async {
                    guard g == self.generation else { return }
                    self.releaseBusy(token: token)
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
        guard connected, !busy, editingField == .whiteBalance, camera != nil else { return }
        let movie = videoMode
        let g = generation
        let token = claimBusy()
        exposureStatus = "正在写入偏移…"
        exposureHelp = ""
        worker.async { [weak self] in
            guard let self, g == self.generation, let cam = self.camera else { return }
            do {
                try cam.setWhiteBalanceTune(ab: ab, gm: gm, movie: movie)
                let extras = cam.whiteBalanceExtras(movie: movie)
                DispatchQueue.main.async {
                    guard g == self.generation else { return }
                    self.releaseBusy(token: token)
                    if self.videoMode == movie {
                        self.applyWhiteBalanceExtras(extras, movie: movie)
                        let text = extras.tuneValue.map { NikonCamera.whiteBalanceTuneText($0) } ?? "\(ab), \(gm)"
                        self.exposureStatus = text
                        self.exposureHelp = "A–B 每格 0.5 · G–M 每格 0.25，各 ±6 格，Neutral 为居中"
                        self.log.add("白平衡偏移: \(text)")
                    }
                }
            } catch {
                let closed = self.session?.isClosed ?? true
                DispatchQueue.main.async {
                    guard g == self.generation else { return }
                    self.releaseBusy(token: token)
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
        guard connected, !busy, editingField == .whiteBalance, camera != nil else { return }
        guard kelvin != nil || (ab != nil && gm != nil) else { return }
        let movie = videoMode
        let g = generation
        let token = claimBusy()
        exposureStatus = "正在写入色温 / 偏移…"
        exposureHelp = ""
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
                    self.releaseBusy(token: token)
                    guard self.videoMode == movie else { return }
                    self.applyWhiteBalanceExtras(extras, movie: movie)
                    var parts = [String]()
                    if let k = kelvin { parts.append("色温 \(extras.kelvin ?? k)K") }
                    if let ab, let gm {
                        let tuneText = extras.tuneValue.map { NikonCamera.whiteBalanceTuneText($0) } ?? "\(ab), \(gm)"
                        parts.append("偏移 \(tuneText)")
                    }
                    let text = parts.joined(separator: " · ")
                    self.exposureStatus = text
                    self.exposureHelp = "调整色温或网格后松手即自动写入"
                    self.wbWriteRevision &+= 1
                    self.log.add("白平衡写入: \(text)")
                }
            } catch {
                let closed = self.session?.isClosed ?? true
                DispatchQueue.main.async {
                    guard g == self.generation else { return }
                    self.releaseBusy(token: token)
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
        let changed = readings[field] != value
        readings[field] = value
        if changed {
            if field == .afArea { focusAreaCurrent = value == CameraReadout.unavailable ? nil : value }
            if field == .focus { focusModeCurrent = value == CameraReadout.unavailable ? nil : value }
        }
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
        // Never sleep in a loop on the worker. On a body whose frame transfer takes longer than
        // the 60 fps ceiling (e.g. 25 ms > 16 ms) the old `remaining <= 8` path slept 1 ms and
        // immediately pulled the next frame again, monopolising the serial queue: user taps
        // (shutter, touch focus, opening a drive/VR panel) waited indefinitely and their busy
        // flag could sit set. Always yielding through asyncAfter lets queued control blocks run
        // first while frame pacing remains a deadline rather than a blocking sleep.
        let remaining = tickOnWorker()
        if remaining < 0 { setTickScheduled(false); return }
        worker.asyncAfter(deadline: .now() + .milliseconds(max(1, Int(remaining)))) { [weak self] in
            self?.tickLoop()
        }
    }

    /// Runs on the worker queue. Returns the next delay in ms, or -1 to stop scheduling.
    private func tickOnWorker() -> Int64 {
        if !foreground || camera == nil { return -1 }
        let g = generation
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
        let metadata = NikonLiveMetadata.parse(header: header)
        var focus = LiveFrame.focusGeometry(header: header, jpegLength: jpegBytes.count,
                                            jpegWidth: px.width, jpegHeight: px.height)
        // C1/C2 custom wide areas can omit/change the legacy AF block while NikonLiveMetadata
        // still lists real boxes in its sensor coordinates. Derive the same movable Focus from
        // box 0 only when the primary geometry failed: the overlay and touch-target mapping stay
        // available in these modes, with no invented box if neither header field is valid.
        if focus == nil, let info = metadata?.focus, let first = info.boxes.first {
            focus = LiveFrame.Focus(metadata: info.coordinateWidth, height: info.coordinateHeight,
                                     boxCenterX: first.centerX, boxCenterY: first.centerY,
                                     boxWidth: first.width, boxHeight: first.height,
                                     focused: info.focused)
        }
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
            self.applyFrame(image, pixels: px, focus: focus, metadata: metadata, scopes: snapshot)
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
        pendingBodyControlRestore = false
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
        guard camera != nil else { return }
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
                let returningFromMovie = appModeKnown && lastAppMode == 1 && !movie
                lastAppMode = flag
                // Property availability depends on the mode: drop codes rejected in the
                // other mode and re-read the extras (movie spec, WB Kelvin, format) right away.
                monitorProbe?.resetAfterModeChange()
                // Video-mode monitoring holds CAMERA_MODE[1] (remote control). The body
                // keeps its dials/buttons locked in that mode and refuses CHANGE_AF_AREA
                // until it is returned to body control, so a video → photo lever flip must
                // release it (or touch focus stays dead until the camera is restarted).
                if returningFromMovie { pendingBodyControlRestore = true }
                lastExtrasAt = 0
                extrasUnsupportedMovieSpec = false; movieSpecMisses = 0
                extrasUnsupportedWbTemp = false; wbTempMisses = 0
                movieFormatMisses = 0; lastToneDiag = ""
                DispatchQueue.main.async {
                    guard g == self.generation else { return }
                    self.appModeKnown = true
                    if self.videoMode != movie {
                        self.videoMode = movie
                        if movie { self.photoExportStage = .idle; self.photoSavedDismissToken &+= 1 }
                        self.readings = [:]
                        self.focusModeOptions = []; self.focusAreaOptions = []
                        self.focusModeCurrent = nil; self.focusAreaCurrent = nil
                        self.refreshFocusControls()
                        if self.micControls.isEmpty == false { self.refreshMicControls() }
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
            // Retry until the body accepts CAMERA_MODE[0]: a release/AF/cleaning can refuse
            // the switch for a beat. Without this the body keeps its dials locked (remote
            // control) and CHANGE_AF_AREA stays refused after a video detour.
            if !movie, pendingBodyControlRestore, let cam = camera {
                do {
                    if try cam.restoreBodyControlAfterMovie() { pendingBodyControlRestore = false }
                } catch {
                    log.add("监看：视频切回照片，恢复机身控制失败 \(error)")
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
                    let details = try? cam.flashDetails()
                    DispatchQueue.main.async {
                        guard g == self.generation, !self.flashBusy else { return }
                        self.flashSupported = state.writable
                        if let details {
                            self.flashChoices = details.choices
                            self.flashRaw = details.current
                            self.flashOn = NikonCamera.flashOn(details.current)
                            self.flashStatus = details.writable ? "机身可调" : "机身当前只读"
                        } else if self.flashOn != state.on { self.flashOn = state.on }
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

    /// Reads the body's microphone controls from descriptors. 2-byte standard props use
    /// describe(); the 4-byte movie sensitivity property uses the Ex descriptor. We never invent
    /// an option: if the camera lacks/refuses the descriptor, that control is simply absent.
    func refreshMicControls() {
        guard connected, camera != nil else { micControls = []; micControlNotice = ""; return }
        let g = generation
        micControlNotice = ""
        worker.async { [weak self] in
            guard let self, g == self.generation, let cam = self.camera else { return }
            var list: [MonitorModel.MicrophoneControlDisplay] = []
            for control in MicrophoneControl.allCases {
                let low = UInt16(control.code & 0xFFFF)
                let prop: Ptp.Property?
                if control.code <= 0xFFFF {
                    prop = try? cam.describe(low)
                } else if let d = try? cam.describeExtended(control.code) {
                    prop = d.property
                } else {
                    prop = nil
                }
                guard let p = prop, p.writable else { continue }
                var choices: [MicrophoneChoice] = p.selectableValues().map { .init(raw: $0, label: control.label($0)) }
                if choices.isEmpty, control == .windNoise, p.range { choices = [.init(raw: 0, label: "关闭"), .init(raw: 1, label: "开启")] }
                guard !choices.isEmpty else { continue }
                list.append(.init(control: control, label: control.title, current: p.value, choices: choices))
            }
            let available = list
            DispatchQueue.main.async {
                guard g == self.generation else { return }
                self.micControls = available
                if available.isEmpty {
                    self.micControlNotice = self.videoMode ? "相机未提供可调麦克风属性" : "请将相机切到视频模式"
                }
            }
        }
    }

    /// Writes an advertised microphone control value then rereads the descriptor. Extended
    /// mic sensitivity goes through Nikon's 4-byte Ex write; standard mic level/wind props use
    /// the ordinary PTP SetDevicePropValue. Refusals restore/refresh the picker with no noise.
    func setMicControl(_ control: MicrophoneControl, raw: Int64) {
        guard connected, !micControlBusy, camera != nil else { return }
        guard let visible = micControls.first(where: { $0.control == control }),
              visible.choices.contains(where: { $0.raw == raw }) else { return }
        micControlBusy = true
        let g = generation
        worker.async { [weak self] in
            guard let self, g == self.generation, let cam = self.camera else { return }
            do {
                if control.code <= 0xFFFF {
                    let p = try cam.describe(UInt16(control.code & 0xFFFF))
                    guard control.accepts(raw, descriptor: p) else { throw PtpSession.Failure.io("不支持该值") }
                    try cam.setProperty(p, raw)
                } else {
                    try cam.setExtendedProperty(control.code, raw)
                }
                DispatchQueue.main.async {
                    guard g == self.generation else { return }
                    self.micControlBusy = false
                    self.refreshMicControls()
                }
            } catch {
                let closed = self.session?.isClosed ?? true
                DispatchQueue.main.async {
                    guard g == self.generation else { return }
                    self.micControlBusy = false
                    if closed { self.fatal(error, g: g); return }
                    self.micControlNotice = self.describe(error)
                    self.refreshMicControls()
                }
            }
        }
    }

    private func activeFocusProperties(movie: Bool) -> (mode: UInt16, areas: [UInt16]) {
        movie ? (Ptp.Props.movieFocusMode, [Ptp.Props.movieFocusArea])
              : (Ptp.Props.focusMode, [Ptp.Props.focusArea, Ptp.Props.focusAreaLegacy])
    }

    /// Reads the active side's FocusMode and AF-area descriptors. Only writable enumerated
    /// modes the camera actually returns are shown. This drives 设置/右侧「对焦模式」and never
    /// assumes a mode exists by hardware model.
    func refreshFocusControls() {
        guard connected, camera != nil else {
            focusModeOptions = []; focusAreaOptions = []
            focusModeCurrent = nil; focusAreaCurrent = nil
            focusControlEditable = false; focusControlStatus = "未连接相机"
            return
        }
        let g = generation
        let movie = videoMode
        focusControlStatus = "正在读取对焦设置…"
        worker.async { [weak self] in
            guard let self, g == self.generation, let cam = self.camera else { return }
            let codes = self.activeFocusProperties(movie: movie)
            let mp = try? cam.describe(codes.mode)
            let ap = codes.areas.compactMap { code -> Ptp.Property? in
                guard let p = try? cam.describe(code) else { return nil }
                return p.writable ? p : nil
            }.first
            let modeLabels = (mp?.writable ?? false) ? FocusControls.focusModeLabels(choices: mp?.selectableValues() ?? [], movie: movie) : []
            let areaLabels = (ap?.writable ?? false) ? FocusControls.areaLabels(choices: ap?.selectableValues() ?? [], movie: movie) : []
            let modeCurrent = mp.flatMap { p in p.selectableValues().contains(p.value) ? CameraReadout.focusModeLabel(p.value, movie: movie) : nil }
            let areaCurrent = ap.map { CameraReadout.focusAreaLabel($0.value, movie: movie) }
            DispatchQueue.main.async {
                guard g == self.generation, self.videoMode == movie else { return }
                self.focusModeOptions = modeLabels
                self.focusAreaOptions = areaLabels
                self.focusModeCurrent = modeCurrent
                self.focusAreaCurrent = areaCurrent
                self.focusControlEditable = !modeLabels.isEmpty || !areaLabels.isEmpty
                self.focusControlStatus = self.focusControlEditable ? "机身可调" : "机身未提供可写对焦设置"
            }
        }
    }

    /// Writes one focus mode or AF area the active descriptor advertised, then reads it back.
    /// No unadvertised value is ever sent. The camera validates the pairing (some modes allow
    /// only some areas); a refusal is shown instead of silently changing the picker.
    func setFocusChoice(label: String, isArea: Bool) {
        guard connected, !focusControlBusy, camera != nil else { return }
        let movie = videoMode
        let g = generation
        focusControlBusy = true
        focusControlStatus = "正在写入…"
        worker.async { [weak self] in
            guard let self, g == self.generation, let cam = self.camera else { return }
            let codes = self.activeFocusProperties(movie: movie)
            do {
                if isArea {
                    var chosen: (Ptp.Property, Int64)?
                    for code in codes.areas {
                        guard let p = try? cam.describe(code), p.writable else { continue }
                        if let value = FocusControls.areaCode(label, choices: p.selectableValues(), movie: movie) {
                            chosen = (p, value); break
                        }
                    }
                    guard let (p, value) = chosen else { throw PtpSession.Failure.io("机身当前未提供该对焦区域") }
                    try cam.setProperty(p, value)
                } else {
                    let p = try cam.describe(codes.mode)
                    guard p.writable, let value = FocusControls.focusModeCode(label, movie: movie),
                          p.selectableValues().contains(value) else {
                        throw PtpSession.Failure.io("机身当前不允许该对焦模式")
                    }
                    try cam.setProperty(p, value)
                }
                // Re-read before confirming to the user. The body may narrow choices (e.g. AF-C).
                let mp = try? cam.describe(codes.mode)
                let ap = codes.areas.compactMap { code -> Ptp.Property? in try? cam.describe(code) }.first
                let actualMode = mp.flatMap { p in p.selectableValues().contains(p.value) ? CameraReadout.focusModeLabel(p.value, movie: movie) : nil }
                let actualArea = ap.map { CameraReadout.focusAreaLabel($0.value, movie: movie) }
                DispatchQueue.main.async {
                    guard g == self.generation else { return }
                    self.focusControlBusy = false
                    if let actualMode { self.focusModeCurrent = actualMode }
                    if let actualArea { self.focusAreaCurrent = actualArea }
                    self.focusControlStatus = ""
                    self.log.add("对焦设置: \(isArea ? "区域" : "模式") → \(label)")
                    self.toast = "对焦\(isArea ? "区域" : "模式")：\(label)"
                }
                DispatchQueue.main.async { self.refreshFocusControls() }
            } catch {
                let closed = self.session?.isClosed ?? true
                DispatchQueue.main.async {
                    guard g == self.generation else { return }
                    self.focusControlBusy = false
                    if closed { self.fatal(error, g: g); return }
                    let msg = self.describe(error)
                    self.focusControlStatus = "写入失败：\(msg)"
                    self.toast = "对焦设置失败：\(msg)"
                    self.log.add("对焦设置失败: \(msg)")
                    self.refreshFocusControls()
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
                // Read the full descriptor on the worker, never from the main-queue closure.
                let details = try? cam.flashDetails()
                DispatchQueue.main.async {
                    guard g == self.generation, !self.flashBusy else { return }
                    self.flashSupported = state.writable
                    if let details {
                        self.flashChoices = details.choices
                        self.flashRaw = details.current
                        self.flashOn = NikonCamera.flashOn(details.current)
                        self.flashStatus = details.writable ? "机身可调" : "机身当前只读"
                    } else {
                        self.flashOn = state.on
                        self.flashStatus = state.writable ? "机身可调（未读取模式列表）" : "机身当前只读"
                    }
                }
            } catch {
                DispatchQueue.main.async { if g == self.generation { self.flashSupported = false } }
            }
        }
    }

    /// Writes one exact FlashMode choice returned by the body descriptor (0x500C); reads the
    /// property back. The picker in Settings exposes every mode the camera advertises (Off,
    /// Fill, Rear, Slow, Red-eye, Red-eye slow and any body-specific codes), never an invented
    /// flash-compensation value because Nikon's standard flash power property is not available
    /// in OpenCine or this PTP vocabulary.
    func setFlashMode(_ raw: Int64) {
        guard connected, !flashBusy, flashSupported != false else { return }
        guard flashChoices.contains(where: { $0.raw == raw }) else { return }
        let previous = flashRaw
        flashBusy = true
        flashStatus = "正在写入闪光灯模式…"
        let g = generation
        worker.async { [weak self] in
            guard let self, g == self.generation, let cam = self.camera else { return }
            do {
                try cam.setFlashMode(raw)
                let actual = try cam.flashDetails()
                DispatchQueue.main.async {
                    guard g == self.generation else { return }
                    self.flashBusy = false
                    self.flashChoices = actual.choices
                    self.flashRaw = actual.current
                    self.flashOn = NikonCamera.flashOn(actual.current)
                    self.flashSupported = actual.writable
                    let label = NikonCamera.flashModeLabel(actual.current)
                    self.flashStatus = ""
                    self.log.add("闪光灯模式: \(label)")
                    self.setStatus("", "")
                }
            } catch {
                let closed = self.session?.isClosed ?? true
                DispatchQueue.main.async {
                    guard g == self.generation else { return }
                    self.flashBusy = false
                    self.flashRaw = previous
                    if closed { self.fatal(error, g: g); return }
                    let msg = self.describe(error)
                    self.flashStatus = "写入失败：\(msg)"
                    self.log.add("闪光灯模式设置失败: \(msg)")
                    self.toast = "闪光灯模式写入失败：\(msg)"
                    self.refreshFlash()
                }
            }
        }
    }

    /// Simple off ↔ previous-on switch kept for programmatic callers. It picks the body's
    /// front-curtain fill (0x8010) only when its descriptor offers that mode.
    func toggleFlash() {
        if flashOn {
            setFlashMode(0x0002)
        } else if flashChoices.contains(where: { $0.raw == 0x8010 }) {
            setFlashMode(0x8010)
        } else if let first = flashChoices.first(where: { $0.isOn }) {
            setFlashMode(first.raw)
        }
    }

    /// Settings → 闪光灯 displays the body's authoritative descriptor (label and exact raw value).
    var flashCurrentLabel: String {
        guard let raw = flashRaw else { return flashOn ? "已开启" : "关闭" }
        return NikonCamera.flashModeLabel(raw)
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

    // MARK: - Photo shutter: single RAW → LUT → JPEG → Photos; movie shutter stays untouched

    /// Centre shutter: video starts/stops recording exactly as before. In photo mode a single tap
    /// is ONE RAW exposure, then the new NEF is downloaded, truly demosaiced, graded with the
    /// current LUT and exported as a JPEG to Photos. No hold, burst or monitor-frame fallback.
    func shutterTapped() {
        if videoMode { toggleMovieRecording(); return }
        captureGradedRawToPhotos()
    }

    private func toggleMovieRecording() {
        let recording = self.recording == .recording || self.recording == .startAccepted || self.recording == .stopAccepted
        if recording { stopMovie() } else { startMovie() }
    }

    private var photoSavedDismissToken: UInt64 = 0

    /// The successful confirmation is transient: hide it automatically after a short read time.
    /// A repeated export, a newer saved job, disconnect, or mode switch cannot be dismissed by
    /// an older timer because every state change bumps the token.
    #if DEBUG
    /// Screenshot/fixture hook only: exercise the same transient saved banner as production.
    func debugPhotoSavedBanner() { announcePhotoSaved() }
    #endif
    private func announcePhotoSaved(thenDismissAfter seconds: Double = 3.5) {
        photoSavedDismissToken &+= 1
        let token = photoSavedDismissToken
        photoExportStage = .saved
        DispatchQueue.main.asyncAfter(deadline: .now() + seconds) { [weak self] in
            guard let self, token == self.photoSavedDismissToken,
                  self.photoExportStage == .saved else { return }
            self.photoExportStage = .idle
        }
    }

    /// Called on the main actor. Failures are surfaced in the capture status chip (not `toast`,
    /// which has no persistent view on the monitor page). The RAW stays on the card on any later
    /// failure; the UI never claims a JPEG was saved unless PhotoKit confirmed the write.
    func captureGradedRawToPhotos() {
        guard photoExportStage.active == false else { return }
        guard !videoMode else { failPhotoExport(.notPhotoMode); return }
        guard connected, let cam = camera else { failPhotoExport(.notConnected); return }
        guard !busy, recording != .recording, recording != .startAccepted, recording != .stopAccepted else { failPhotoExport(.busy); return }
        closeExposure()
        let g = generation
        let token = claimBusy()
        // Capture the grade and naming inputs at finger-down. Changing the LUT while the card is
        // downloading does not alter the photo already requested.
        let currentLut = (lutEnabled && activeLut?.id != LutPreset.identityID) ? activeLut : nil
        let grade = currentLut?.lut
        let strength = Float(lutStrength) / 100
        let applyGrade = PhotoExportPolicy.appliesLut(entryID: activeLut?.id, strength: lutStrength, enabled: lutEnabled)
        let lutName = activeLut?.name ?? ""
        photoSavedDismissToken &+= 1
        photoExportStage = .preparing
        log.add("RAW→JPEG: 开始单张拍摄，LUT \(applyGrade ? lutName : "无")，强度 \(lutStrength)%")
        worker.async { [weak self] in
            guard let self, g == self.generation, let cam = self.camera else { return }
            var restore: (quality: Int64, release: Int64)?
            var stage = PhotoExportStage.preparing
            func update(_ next: PhotoExportStage) {
                stage = next
                DispatchQueue.main.async { if g == self.generation { self.photoExportStage = next } }
            }
            func finish(_ error: PhotoCaptureError, detail: String? = nil) {
                DispatchQueue.main.async {
                    guard g == self.generation else { return }
                    self.releaseBusy(token: token)
                    self.failPhotoExport(error, detail: detail)
                }
            }
            do {
                // 1. Read a baseline first, so every new handle belongs to this exposure (also
                //    when a body never sends ObjectAdded). Use the same raw-only quality switch
                //    for all drive modes; this is a single card exposure, never a burst bracket.
                let baseline = try Set(cam.objectHandles())
                let quality = try cam.describe(CameraReadout.quality.code(movie: false))
                let release = try cam.describe(CameraReadout.release.code(movie: false))
                restore = (quality.value, release.value)
                if quality.value != 7 {
                    guard let target = PhotoExportPolicy.rawQuality(descriptor: quality) else {
                        throw PhotoCaptureError.qualityUnavailable
                    }
                    try cam.setProperty(quality, target)
                }
                let actualQuality = try cam.describe(CameraReadout.quality.code(movie: false))
                guard actualQuality.value == 7 else { throw PhotoCaptureError.qualityUnavailable }
                if release.value != 1 {
                    guard let target = PhotoExportPolicy.singleRelease(descriptor: release) else {
                        throw PhotoCaptureError.singleDriveUnavailable
                    }
                    try cam.setProperty(release, target)
                }
                let actualRelease = try cam.describe(CameraReadout.release.code(movie: false))
                guard actualRelease.value == 1 else { throw PhotoCaptureError.singleDriveUnavailable }
                guard g == self.generation else { return }
                update(.releasing)
                // A plain one-frame release. No ShutterHoldState, hold gate, chained release or
                // Begin/End burst bracket. If the body is in CH the selected RAW quality matters;
                // never claim burst continues. Poll the exact OpenCine response codes.
                try self.releaseOnePhoto(cam, g: g)
                update(.waitingFile)
                let raw = try self.waitForNewRaw(cam, baseline: baseline, g: g, update: update)
                update(.decoding)
                let data = try self.downloadRaw(raw, cam: cam, g: g, update: update)
                try self.exportRawPhoto(data, info: raw, grade: applyGrade ? grade : nil,
                                         strength: strength, g: g, update: update) { ok in
                    DispatchQueue.main.async {
                        guard g == self.generation else { return }
                        self.releaseBusy(token: token)
                        self.photoSavedDismissToken &+= 1
                        if ok { self.announcePhotoSaved() }
                        else { self.failPhotoExport(.photoSaveFailed) }
                    }
                }
            } catch {
                // Always restore the original camera still format, even after a capture/download
                // error. On cancellation just best-effort restore; no UI from a stale job.
                if let restore { self.restorePhotoSettings(cam, quality: restore.quality, release: restore.release, g: g) }
                guard g == self.generation else { return }
                if error is CancellationError { return }
                let mapped: PhotoCaptureError
                if let e = error as? PhotoCaptureError { mapped = e }
                else if case .preparing = stage { mapped = .captureSetupFailed }
                else if case .releasing = stage { mapped = .releaseTimedOut }
                else if case .downloading = stage { mapped = .rawTransferInvalid }
                else if case .saving = stage { mapped = .photoSaveFailed }
                else { mapped = .rawDecodeFailed }
                self.log.add("RAW→JPEG: 失败 \(self.describe(error))")
                finish(mapped, detail: self.describe(error))
                return
            }
            // Normal return: restore before declaring saved so the top bar and next shot use the
            // original JPEG setting, never our temporary RAW-only mode.
            if let restore { self.restorePhotoSettings(cam, quality: restore.quality, release: restore.release, g: g) }
        }
    }
    private func restorePhotoSettings(_ cam: NikonCamera, quality original: Int64, release originalRelease: Int64, g: Int) {
        // Restore release first: the body is single-frame while restoring the user's original
        // continuous mode, so no capture can remain latched from this job. Quality then goes
        // back to the original JPEG / RAW+JPEG setting. Each writes only if the readback differs.
        if let r = try? cam.describe(CameraReadout.release.code(movie: false)), r.value != originalRelease {
            do { try cam.setProperty(r, originalRelease) }
            catch { log.add("RAW→JPEG: 恢复释放模式失败 \(describe(error))") }
        }
        if let q = try? cam.describe(CameraReadout.quality.code(movie: false)), q.value != original {
            do { try cam.setProperty(q, original) }
            catch { log.add("RAW→JPEG: 恢复画质失败 \(describe(error))") }
        }
        DispatchQueue.main.async { [weak self] in
            guard g == self?.generation else { return }
            self?.refreshPhotoQualityAfterRestore()
        }
    }
    private func refreshPhotoQualityAfterRestore() {
        guard let cam = camera, !videoMode else { return }
        if let p = try? cam.describe(CameraReadout.quality.code(movie: false)) {
            updateReading(.quality, formatProperty(.quality, p.value, movie: false))
        }
    }
    private func failPhotoExport(_ error: PhotoCaptureError, detail: String? = nil) {
        let text = detail ?? error.errorDescription ?? "拍摄失败"
        photoSavedDismissToken &+= 1
        photoExportStage = .failed(text)
        log.add("RAW→JPEG: \(text)")
    }

    /// One release via the camera's capture op; no automatic retry after an ambiguous transport
    /// result (repeating a release can duplicate a photo on the card). Poll DeviceReady until
    /// OpenCine's .complete. A busy response during capture can be retried before the send only.
    private func releaseOnePhoto(_ cam: NikonCamera, g: Int) throws {
        var sent = false
        for attempt in 0..<4 {
            guard g == generation else { return }
            do { try cam.capture(); sent = true; break }
            catch let e as PtpSession.Failure {
                if case .camera(let code) = e, (code == Ptp.BUSY || code == 0xA004), attempt < 3 {
                    Thread.sleep(forTimeInterval: 0.12); continue
                }
                throw e
            }
        }
        guard sent else { throw PhotoCaptureError.releaseTimedOut }
        let start = Date()
        while g == generation {
            switch cam.stillReleaseState() {
            case .complete: return
            case .openShutter, .inProgress:
                if Date().timeIntervalSince(start) > 180 { throw PhotoCaptureError.releaseTimedOut }
                Thread.sleep(forTimeInterval: 0.15)
            case .failed:
                if Date().timeIntervalSince(start) > 2 { throw PhotoCaptureError.releaseTimedOut }
                Thread.sleep(forTimeInterval: 0.15)
            }
        }
    }

    /// Diff card listings against the baseline. ObjectAdded is not guaranteed on every body or
    /// channel, so diffing is authoritative. A late RAW object first appears with size 0 or the
    /// wrong object info: retry until its RAW suffix and positive size have settled (bounded 90s
    /// = a slow UHS card at full RAW+JPEG can take many seconds). The new object must be RAW;
    /// a JPEG/HEIF is never used as a substitute for the requested RAW.
    private func waitForNewRaw(_ cam: NikonCamera, baseline: Set<UInt32>, g: Int,
                               update: (PhotoExportStage) -> Void) throws -> Ptp.ObjectInfo {
        let deadline = Date().addingTimeInterval(90)
        var poll = 0
        while g == generation, Date() < deadline {
            poll += 1
            // Unfiltered GetObjectHandles lists objects on every card. Using one consistent
            // all-card listing for baseline and diff avoids misclassifying an old file as new
            // when one card's storage-filtered listing fails transiently.
            guard let handles = try? cam.objectHandles() else {
                Thread.sleep(forTimeInterval: 0.20); continue
            }
            var seen = Set<UInt32>()
            let fresh = PhotoExportPolicy.newObjects(before: baseline, after: handles).filter { seen.insert($0).inserted }
            for handle in fresh {
                guard g == generation else { throw CancellationError() }
                guard let info = try? cam.objectInfo(handle), PhotoExportPolicy.isRawObject(info),
                      info.size > 8192 else { continue }
                return info
            }
            if poll % 4 == 0 { update(.waitingFile) }
            Thread.sleep(forTimeInterval: 0.20 + Double(min(poll, 5)) * 0.03)
        }
        if g != generation { throw CancellationError() }
        throw PhotoCaptureError.noNewRaw
    }

    /// Full RAW transfer (not the embedded JPEG that the browser can show cheaply). The download
    /// is explicitly counted; a short read is an error, never silently flagged as decoded data.
    /// Retry only a failed transfer of the SAME new object, never the camera release.
    private func downloadRaw(_ info: Ptp.ObjectInfo, cam: NikonCamera, g: Int,
                             update: (PhotoExportStage) -> Void) throws -> Data {
        guard info.size > 0, info.size <= 256 * 1024 * 1024 else { throw PhotoCaptureError.rawTransferInvalid }
        let expected = Int(info.size)
        var lastError: Error = PhotoCaptureError.rawTransferInvalid
        for attempt in 0..<3 {
            guard g == generation else { break }
            update(.downloading(retries: attempt))
            var bytes = [UInt8]()
            bytes.reserveCapacity(expected)
            do {
                try cam.copyMedia(info) { bytes.append(contentsOf: $0) }
                if PhotoExportPolicy.transferIsComplete(expected: Int64(expected), received: bytes.count) { return Data(bytes) }
                lastError = PhotoCaptureError.rawTransferInvalid
            } catch { lastError = error }
        }
        log.add("RAW→JPEG: 下载失败 \(describe(lastError))")
        throw PhotoCaptureError.rawTransferInvalid
    }

    /// Actually decode the NEF with Apple's system RAW processor, not ImageIO's embedded JPEG
    /// thumbnail. If iOS doesn't support this body/compression, fail with an explanation; never
    /// label a preview-only output as a processed RAW or publish a lower-resolution substitute.
    /// Core Image demosaic is followed by a full-resolution offscreen Metal pass using the exact
    /// monitor LUT atlas, strength and trilinear lookup, then JPEG → PhotoKit.
    private func exportRawPhoto(_ data: Data, info: Ptp.ObjectInfo, grade: CubeLut?, strength: Float,
                                g: Int, update: (PhotoExportStage) -> Void,
                                completion: @escaping (Bool) -> Void) throws {
        let url = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString + ".nef")
        try data.write(to: url, options: .atomic)
        defer { try? FileManager.default.removeItem(at: url) }
        // Preserve the camera-authored TIFF/EXIF/ExifAux/GPS/IPTC tags from this very RAW. No
        // monitor readings or guessed settings are substituted for absent file metadata.
        let sourceMetadata = PhotoExif.read(source: url)
        guard let decoded = MonitorModel.decodeRawNef(url) else {
            log.add("RAW→JPEG: 系统 RAW 解码器不支持此机型/压缩 \(info.name)")
            throw PhotoCaptureError.rawDecodeFailed
        }
        update(.applyingLut)
        let output: CGImage
        if let grade {
            guard let graded = MonitorRenderer.render(cgImage: decoded, lut: grade, strength: strength) else {
                throw PhotoCaptureError.lutFailed
            }
            output = graded
        } else { output = decoded }
        let properties = PhotoExif.exportProperties(from: sourceMetadata, appVersion: MonitorModel.appVersionString)
        guard let jpeg = MonitorModel.jpegData(output, quality: 0.95, properties: properties),
              PhotoExif.verify(jpeg) else { throw PhotoCaptureError.exportFailed }
        update(.saving)
        let name = PhotoExportPolicy.exportName(rawName: info.name)
        completion(MonitorModel.saveMediaToPhotosData(jpeg, name: name))
    }

    // MARK: - Frame application (MonitorScreen.showFrame)

    private func applyFrame(_ image: CGImage, pixels: (pixels: [UInt8], width: Int, height: Int),
                            focus: LiveFrame.Focus?, metadata: NikonLiveMetadata?,
                            scopes: ScopeAnalyzer.Snapshot?) {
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
        if self.cameraMetadata != metadata { self.cameraMetadata = metadata }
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
    /// after EndLive, so the app always opens straight into the
    /// main monitor UI with a populated frame instead of an empty idle screen.
    private func enterStandby() {
        if standbyImage == nil { standbyImage = loadStandbyImage() }
        guard let img = standbyImage else {
            standby = false; hasFrame = false
            currentImage = nil; currentPixels = nil; focusGeometry = nil; scopes = nil
            cameraMetadata = nil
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
        cameraMetadata = nil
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

    // MARK: - Media page (存储卡中的图像)

    /// Bumped whenever the displayed card changes or the library is reset, so a listing that is
    /// still reading the previous card is discarded instead of overwriting the new card's grid.
    private var mediaGeneration: UInt64 = 0
    /// Separate cancellation token for the full-screen preview read. It is NOT the camera
    /// connection generation (closing the viewer never affects the camera session). Raising it
    /// makes queued/completed reads for the previous photo no-ops, so rapid swipes never paint a
    /// stale image or allow a late close to be overwritten by its earlier async completion.
    private var mediaPreviewRequest: UInt64 = 0
    /// A deliberately tiny in-memory window (current + two neighbours) for the full-screen pager.
    private var mediaPreviewCache: [UInt32: MediaPreview] = [:]

    /// Reads the camera card's object list and embedded thumbnails on the serial worker. Only
    /// JPEG/HEIF thumbnails are decoded; videos and RAW keep their name/kind card. Refuses
    /// gracefully (notice) while disconnected, recording or busy.
    ///
    /// On a dual-slot body the storage IDs are enumerated first (`NikonCamera.storages()`), the
    /// currently selected card is kept if it is still inserted, otherwise the first card is used,
    /// and only that card's handles are listed (`objectHandles(storage:)`).
    func refreshMediaLibrary() {
        guard connected, camera != nil else {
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
        mediaItems = []; mediaThumbnails = [:]; mediaNotice = ""
        if let url = mediaShareURL { try? FileManager.default.removeItem(at: url) }
        mediaShareURL = nil
        mediaPreviewRequest &+= 1
        mediaPreviewCache.removeAll()
        mediaPreview = nil
        refreshMediaLibrary()
    }

    /// Loads the image for one tapped media item into `mediaPreview`. JPEG/HEIF are decoded with
    /// ImageIO. NEF/NRW first read only the RAW head, locate the largest embedded JPEG using
    /// OpenCine's `NikonRawPreviewLocator` TIFF walk (shared in `Core/NikonRawPreview.swift`),
    /// then fetch just that byte range. The embedded preview is a JPEG, so no raw demosaicer is
    /// used and no GitHub dependency is required. Videos report their size.
    func loadMediaPreview(_ info: Ptp.ObjectInfo) {
        mediaPreviewRequest &+= 1
        let request = mediaPreviewRequest
        if let cached = mediaPreviewCache[info.handle] {
            mediaPreview = cached
            return
        }
        mediaPreview = MediaPreview(info: info, image: mediaThumbnails[info.handle], loading: true, message: nil,
                                    shareData: nil, shareFilename: nil)
        guard connected, camera != nil else {
            mediaPreview?.loading = false
            mediaPreview?.message = "相机未连接"
            return
        }
        let g = generation
        worker.async { [weak self] in
            guard let self, g == self.generation, request == self.mediaPreviewRequest, let cam = self.camera else { return }
            let lower = info.name.lowercased()
            let isRaw = lower.hasSuffix(".nef") || lower.hasSuffix(".nrw")
            do {
                if isRaw {
                    // Read the TIFF head (up to 1 MB) carrying the directories and embedded preview.
                    var head = [UInt8]()
                    var previewRange: (offset: UInt32, length: UInt32)?
                    let fileSize = info.size
                    if fileSize > 0 {
                        try cam.copyMediaRange(info, offset: 0, length: min(fileSize, NikonRawPreviewLocator.defaultHeadLength)) { chunk in
                            if head.count < Int(NikonRawPreviewLocator.defaultHeadLength) {
                                let take = min(chunk.count, Int(NikonRawPreviewLocator.defaultHeadLength) - head.count)
                                head.append(contentsOf: chunk.prefix(take))
                            }
                        }
                    }
                    if let found = NikonRawPreviewLocator.largestPreview(inHead: head, objectSize: fileSize) {
                        previewRange = (found.offset, found.length)
                    }
                    guard let previewRange else {
                        DispatchQueue.main.async {
                            guard g == self.generation, request == self.mediaPreviewRequest, self.mediaPreview?.id == info.handle else { return }
                            self.mediaPreview?.loading = false
                            self.mediaPreview?.message = "无法读取预览"
                        }
                        return
                    }
                    var jpeg = [UInt8]()
                    jpeg.reserveCapacity(Int(previewRange.length))
                    try cam.copyMediaRange(info, offset: previewRange.offset, length: previewRange.length) { jpeg.append(contentsOf: $0) }
                    guard let decoded = MonitorModel.decodeImage(jpeg, maxPixel: 4096) else {
                        DispatchQueue.main.async {
                            guard g == self.generation, request == self.mediaPreviewRequest, self.mediaPreview?.id == info.handle else { return }
                            self.mediaPreview?.loading = false
                            self.mediaPreview?.message = "无法读取预览"
                        }
                        return
                    }
                    let data = Data(jpeg)
                    let name = info.name.replacingOccurrences(of: ".NEF", with: ".jpg", options: .caseInsensitive)
                        .replacingOccurrences(of: ".NRW", with: ".jpg", options: .caseInsensitive)
                    DispatchQueue.main.async {
                        guard g == self.generation, request == self.mediaPreviewRequest, self.mediaPreview?.id == info.handle else { return }
                        self.mediaPreview?.image = decoded
                        self.mediaPreview?.loading = false
                        self.mediaPreview?.message = nil
                        self.mediaPreview?.shareData = data
                        self.mediaPreview?.shareFilename = name
                        if let value = self.mediaPreview { self.cacheMediaPreview(value) }
                    }
                    return
                }
                var data = [UInt8]()
                try cam.copyMedia(info) { data.append(contentsOf: $0) }
                let isImage = info.mimeType?.hasPrefix("image/") ?? false
                if isImage, let image = MonitorModel.decodeImage(data, maxPixel: 4096) {
                    let shared = Data(data)
                    DispatchQueue.main.async {
                        guard g == self.generation, request == self.mediaPreviewRequest, self.mediaPreview?.id == info.handle else { return }
                        self.mediaPreview?.image = image
                        self.mediaPreview?.loading = false
                        self.mediaPreview?.message = nil
                        self.mediaPreview?.shareData = shared
                        self.mediaPreview?.shareFilename = info.name
                        if let value = self.mediaPreview { self.cacheMediaPreview(value) }
                    }
                } else {
                    let size = MonitorModel.byteText(Int64(data.count))
                    let message = info.isVideo
                        ? "视频文件 · \(size)（请在机身或系统相册中播放）"
                        : "该格式无法在 App 内解码预览 · \(size)"
                    DispatchQueue.main.async {
                        guard g == self.generation, request == self.mediaPreviewRequest, self.mediaPreview?.id == info.handle else { return }
                        self.mediaPreview?.loading = false
                        self.mediaPreview?.message = message
                    }
                }
            } catch {
                DispatchQueue.main.async {
                    guard g == self.generation, request == self.mediaPreviewRequest, self.mediaPreview?.id == info.handle else { return }
                    self.mediaPreview?.loading = false
                    self.mediaPreview?.message = "读取失败：\(self.describe(error))"
                }
            }
        }
    }

    /// Cache only complete, successfully decoded photos while the viewer is showing. Keep one
    /// current and the two adjacent positions so a quick back/forward swipe is instant; all other
    /// entries are dropped. This is a small bound regardless of the card size.
    private func cacheMediaPreview(_ value: MediaPreview) {
        guard mediaPreview?.id == value.id else { return }
        mediaPreviewCache[value.id] = value
        let neighbours = Set([mediaPreviewIndex ?? 0, (mediaPreviewIndex ?? 0) - 1, (mediaPreviewIndex ?? 0) + 1])
            .filter { mediaItems.indices.contains($0) }
            .map { mediaItems[$0].handle }
        let keep = Set(neighbours).union([mediaPreview?.id].compactMap { $0 })
        mediaPreviewCache = mediaPreviewCache.filter { keep.contains($0.key) }
    }

    /// Saves the image currently displayed in the media preview into Photos. For NEF/NRW this
    /// is the embedded JPEG preview shown on screen (the RAW itself is not converted). Works for
    /// JPEG, HEIF and RAW previews, and reports the outcome in the app's toast.
    func quickSaveMediaPreview() {
        guard let preview = mediaPreview, let data = preview.shareData, !mediaSaveRunning else { return }
        mediaSaveRunning = true
        let ext = (preview.shareFilename ?? "image.jpg").lowercased().hasSuffix(".heic") ? "heic" : "jpg"
        let name = "NikonMonitor-\(Int(Date().timeIntervalSince1970 * 1000)).\(ext)"
        let success: (Bool) -> Void = { [weak self] ok in
            DispatchQueue.main.async {
                self?.mediaSaveRunning = false
                self?.toast = ok ? "已保存到系统相册" : "无法保存到相册，请在系统设置中允许照片访问"
            }
        }
        DispatchQueue.global(qos: .userInitiated).async {
            MonitorModel.saveToPhotos(data, name: name, completion: success)
        }
    }

    /// Opens the system share sheet for the image currently in the media preview: use it for
    /// AirDrop, Files/Photos, Mail or any installed app that accepts images. JPEG and HEIF are
    /// shared in original encoding; NEF shares its embedded JPEG preview (same image on screen).
    func shareMediaPreview() {
        guard let preview = mediaPreview, let data = preview.shareData else { return }
        let rawName = preview.shareFilename ?? "image.jpg"
        let name = rawName.contains(".") ? rawName : rawName + ".jpg"
        let ext = (name as NSString).pathExtension.lowercased()
        let existing = mediaShareURL
        let url = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString + "-" + name)
        do {
            try data.write(to: url, options: .atomic)
            mediaShareURL = url
            if let existing, existing != url { try? FileManager.default.removeItem(at: existing) }
        } catch {
            toast = "无法准备共享文件：\(error.localizedDescription)"
        }
    }

    /// Calls after the system share sheet closes: removes the temporary export file.
    func discardMediaShareFile() {
        if let url = mediaShareURL { try? FileManager.default.removeItem(at: url) }
        mediaShareURL = nil
    }

    func closeMediaPreview() {
        mediaPreviewRequest &+= 1
        discardMediaShareFile()
        mediaPreview = nil
    }

    /// Index of the current media preview inside the displayed card order. Nil when no preview.
    var mediaPreviewIndex: Int? {
        guard let id = mediaPreview?.id else { return nil }
        return mediaItems.firstIndex { $0.handle == id }
    }

    /// Image for the neighbour page (delta ±1) used while a horizontal swipe is in flight:
    /// full-resolution cached image when present, else the grid thumbnail. Nil at the ends.
    func mediaPreviewNeighbourImage(_ delta: Int) -> CGImage? {
        guard let index = mediaPreviewIndex else { return nil }
        let target = index + delta
        guard mediaItems.indices.contains(target) else { return nil }
        let handle = mediaItems[target].handle
        return mediaPreviewCache[handle]?.image ?? mediaThumbnails[handle]
    }

    /// Move to the neighbouring photo/video inside the current card listing, preserving order.
    /// Used by the full-screen viewer's swipe and previous/next buttons. Returns false at an end.
    @discardableResult
    func stepMediaPreview(_ delta: Int) -> Bool {
        guard let index = mediaPreviewIndex else { return false }
        let target = index + delta
        guard mediaItems.indices.contains(target) else { return false }
        loadMediaPreview(mediaItems[target])
        return true
    }

    /// Decodes JPEG/HEIF bytes into a downsampled `CGImage` (thumbnails 360 px, preview up to 4096 px).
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

    /// Phone gyro capture follows the camera's own REC state (OpenCine GyroTakeSession):
    /// the body decides when a take starts/stops; the recorder writes GCSV around it. No PTP
    /// command is sent and the main live-view path is untouched.
    private func syncGyroRecording() {
        let rec = recording == .recording || recording == .startAccepted
        guard rec != gyroLastRecording else { return }
        gyroLastRecording = rec
        GyroRecorder.shared.recordingChanged(rec)
    }

    /// Called after Settings toggles 陀螺仪记录 on; if the body is already recording, open a
    /// take for the current state instead of waiting for the next REC transition.
    func gyroSettingChanged(_ on: Bool) {
        GyroRecorder.shared.setEnabled(on)
        gyroLastRecording = false
        if on { syncGyroRecording() }
    }

    func appDidEnterBackground() {
        foreground = false
        GyroRecorder.shared.setEnabled(false)
        if !pickingDocument, connected || connecting {
            disconnect(title: "监看已暂停", detail: "返回后可重新连接，录像状态请查看机身")
        }
    }

    func appWillEnterForeground() {
        foreground = true
        // Gyroscope logging is opt-in from Settings → 陀螺仪记录. If already enabled, resume the
        // sensor stream and re-arm take observation after the foreground transition.
        if UserDefaults.standard.bool(forKey: "gyro.logging.enabled") {
            GyroRecorder.shared.setEnabled(true)
        }
        gyroLastRecording = false
        if GyroRecorder.shared.enabled { syncGyroRecording() }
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

    /// Full RGB sensor demosaic via Apple's Core Image RAW engine (CIRAWFilter, iOS 15+).
    /// Deliberately NOT ImageIO thumbnail decoding: a NEF contains a camera-generated JPEG that
    /// is not the RAW data we were asked to develop. Returns nil when the system has no RAW
    /// decoder for this camera/compression or when the decoded result is blank / malformed.
    /// Native filter with draft off and scale 1; no third-party RAW library is bundled.
    static func decodeRawNef(_ url: URL) -> CGImage? {
        guard let raw = CIRAWFilter(imageURL: url) else { return nil }
        raw.isDraftModeEnabled = false
        raw.scaleFactor = 1
        guard let image = raw.outputImage, image.extent.width > 0, image.extent.height > 0 else { return nil }
        let nativeW = Int(raw.nativeSize.width.rounded()), nativeH = Int(raw.nativeSize.height.rounded())
        guard nativeW >= 640, nativeH >= 640, nativeW <= 20000, nativeH <= 20000,
              nativeW * nativeH <= 200_000_000 else { return nil }
        let extent = image.extent.integral
        guard extent.width >= CGFloat(nativeW) * 0.99, extent.height >= CGFloat(nativeH) * 0.99 else { return nil }
        let ctx = CIContext(options: [.cacheIntermediates: false])
        guard let cg = ctx.createCGImage(image, from: extent, format: .RGBA8,
                                          colorSpace: CGColorSpace(name: CGColorSpace.sRGB)!) else { return nil }
        // An unsupported/corrupt RAW can still return an extent with all-zero pixels. Never send
        // a black frame to Photos as a completed RAW export.
        guard !isBlank(cg) else { return nil }
        return cg
    }

    /// Check a subsampling of pixels for at least two nonzero channels; low-cost validation for
    /// real decoded photos while rejecting zero-filled / broken system RAW results.
    static func isBlank(_ image: CGImage) -> Bool {
        let w = image.width, h = image.height
        guard w > 0, h > 0 else { return true }
        guard let ctx = CGContext(data: nil, width: 96, height: 96, bitsPerComponent: 8, bytesPerRow: 96 * 4,
                                  space: CGColorSpace(name: CGColorSpace.sRGB)!,
                                  bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue) else { return true }
        ctx.interpolationQuality = .low
        ctx.draw(image, in: CGRect(x: 0, y: 0, width: 96, height: 96))
        guard let data = ctx.data else { return true }
        let px = data.bindMemory(to: UInt8.self, capacity: 96 * 96 * 4)
        var lit = 0
        for i in stride(from: 0, to: 96 * 96 * 4, by: 4) {
            if px[i] > 3 || px[i + 1] > 3 || px[i + 2] > 3 { lit += 1; if lit >= 24 { return false } }
        }
        return true
    }

    static func image(fromRGBA pixels: [UInt8], width: Int, height: Int) -> CGImage? {
        var px = pixels
        guard let ctx = CGContext(data: &px, width: width, height: height, bitsPerComponent: 8, bytesPerRow: width * 4,
                                  space: CGColorSpace(name: CGColorSpace.sRGB)!,
                                  bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue) else { return nil }
        return ctx.makeImage()
    }

    static func jpegData(_ image: CGImage, quality: CGFloat, properties: [CFString: Any] = [:]) -> Data? {
        let data = NSMutableData()
        guard let dst = CGImageDestinationCreateWithData(data, "public.jpeg" as CFString, 1, nil) else { return nil }
        var opts: [CFString: Any] = [kCGImageDestinationLossyCompressionQuality: quality]
        for (k, v) in properties { opts[k] = v }
        CGImageDestinationAddImage(dst, image, opts as CFDictionary)
        return CGImageDestinationFinalize(dst) ? data as Data : nil
    }

    static func tempFile(name: String) -> URL? {
        let url = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString + "-" + name)
        return url
    }

    /// Writes into the Photos library (requires NSPhotoLibraryAddUsageDescription). Album name "Z30 监看".
    /// Blocking form used on the worker only (PhotoKit participates on its own queue).
    static func saveMediaToPhotosData(_ data: Data, name: String) -> Bool {
        guard let url = tempFile(name: name) else { return false }
        do { try data.write(to: url) } catch { return false }
        let ok = saveMediaToPhotos(url, isVideo: false)
        try? FileManager.default.removeItem(at: url)
        return ok
    }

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

    /// GCSV gyroscope takes in Documents/陀螺仪记录, newest first.
#if DEBUG
    /// Debug-only UI fixture: representative descriptor data without a camera. It does not
    /// send PTP and is compiled out of Release builds.
    func debugSeedFocusFlash() {
        flashSupported = true
        flashChoices = [0x0002, 0x0004, 0x8010, 0x8011, 0x8012, 0x8013].map { NikonCamera.FlashChoice(raw: $0, label: NikonCamera.flashModeLabel($0)) }
        flashRaw = 0x8010; flashOn = true; flashStatus = "机身可调"; flashBusy = false
        focusModeOptions = ["AF-A", "AF-C", "AF-S", "MF"]; focusModeCurrent = "AF-A"
        focusAreaOptions = ["单点", "宽区域 S", "宽区域 L", "宽区域 C1", "宽区域 C2", "自动区域"]
        focusAreaCurrent = "宽区域 C1"; focusControlEditable = true; focusControlStatus = "机身可调"; focusControlBusy = false
        readings[.focus] = "AF-A"; readings[.afArea] = "宽区域 C1"
    }

    /// DEBUG-only screenshot fixture for the mic controls popup. These are sample labels
    /// (not hardware readings); exact labels in a real camera come from its descriptors.
    func debugSeedMicControls() {
        micControls = [
            .init(control: .sensitivity, label: MicrophoneControl.sensitivity.title, current: 0xFF,
                  choices: [.init(raw: 0xFF, label: "自动"), .init(raw: 5, label: "5"), .init(raw: 10, label: "10"), .init(raw: 20, label: "20")]),
            .init(control: .inputLevel, label: MicrophoneControl.inputLevel.title, current: 10,
                  choices: [.init(raw: 0, label: "0"), .init(raw: 5, label: "5"), .init(raw: 10, label: "10"), .init(raw: 15, label: "15"), .init(raw: 20, label: "20")]),
            .init(control: .cameraMicrophone, label: MicrophoneControl.cameraMicrophone.title, current: 2,
                  choices: [.init(raw: 0, label: "自动"), .init(raw: 1, label: "高"), .init(raw: 2, label: "中"), .init(raw: 3, label: "低"), .init(raw: 4, label: "关闭")]),
            .init(control: .windNoise, label: MicrophoneControl.windNoise.title, current: 0,
                  choices: [.init(raw: 0, label: "关闭"), .init(raw: 1, label: "开启")])
        ]
        micControlBusy = false
        micControlNotice = ""
    }

    #if DEBUG
    /// Test seam for the real post-download pipeline: a NEF file from disk (selected by an
    /// explicit DEBUG launch flag) is decoded by the same Core Image path, graded through the
    /// same Metal kernel and JPEG encoded, writing the result and a machine-readable report to
    /// /tmp. Used to validate a real camera sample in the simulator; no release code invokes it.
    func debugRawExportFixture(path: String) {
        guard photoExportStage.active == false else { return }
        photoSavedDismissToken &+= 1
        photoExportStage = .applyingLut
        worker.async { [weak self] in
            var report: String
            do {
                guard let raw = MonitorModel.decodeRawNef(URL(fileURLWithPath: path)) else {
                    throw PhotoCaptureError.rawDecodeFailed
                }
                let name = "nlog-to-rec709.cube"
                let base = (name as NSString).deletingPathExtension
                guard let lutURL = Bundle.main.url(forResource: base, withExtension: "cube"),
                      let lut = try? CubeLut.read(String(contentsOf: lutURL, encoding: .utf8)) else {
                    throw PhotoCaptureError.lutFailed
                }
                guard let graded = MonitorRenderer.render(cgImage: raw, lut: lut, strength: 1) else {
                    throw PhotoCaptureError.lutFailed
                }
                // Same EXIF/JPEG encoding path as the real photo export, before writing the
                // validation artifact. Ensures the fixture validates metadata, not only pixels.
                let props = PhotoExif.exportProperties(from: PhotoExif.read(source: URL(fileURLWithPath: path)),
                                                         appVersion: MonitorModel.appVersionString)
                guard let jpg = MonitorModel.jpegData(graded, quality: 0.95, properties: props),
                      PhotoExif.verify(jpg) else { throw PhotoCaptureError.exportFailed }
                try jpg.write(to: URL(fileURLWithPath: "/tmp/z30_raw_export_fixture.jpg"), options: .atomic)
                report = "PASS raw=\(raw.width)x\(raw.height) graded=\(graded.width)x\(graded.height) jpeg=\(jpg.count) exif=verified"
                let saveToLibrary = ProcessInfo.processInfo.arguments.contains("-debugSaveRawExport")
                if saveToLibrary {
                    let saved = MonitorModel.saveMediaToPhotosData(jpg, name: PhotoExportPolicy.exportName(rawName: (path as NSString).lastPathComponent))
                    report += " photos=\(saved ? "saved" : "FAILED")"
                }

                DispatchQueue.main.async { self?.announcePhotoSaved(); self?.log.add("DEBUG fixture: " + report) }
            } catch {
                report = "FAIL \(error)"
                DispatchQueue.main.async { self?.photoExportStage = .failed("测试失败"); self?.log.add("DEBUG fixture: " + report) }
            }
            try? report.write(to: URL(fileURLWithPath: "/tmp/z30_raw_export_result.txt"), atomically: true, encoding: .utf8)
        }
    }
    #endif

    /// Debug-only visual fixture for the full-screen media viewer. Never used in Release.
    func debugSeedMediaPreview() {
        guard mediaPreview == nil, let img = loadStandbyImage() else { return }
        func makeInfo(_ handle: UInt32, _ name: String) -> Ptp.ObjectInfo? {
            func str(_ s: String) -> [UInt8] {
                let u = Array(s.utf16)
                var b: [UInt8] = [UInt8(truncatingIfNeeded: u.count + 1)]
                for c in u { b.append(UInt8(truncatingIfNeeded: c)); b.append(UInt8(truncatingIfNeeded: c >> 8)) }
                b += [0, 0]
                return b
            }
            var data = Ptp.ints([0x0001_0001])
            data += Ptp.shorts([0x3801, 0])
            data += Ptp.ints([1000])
            data += [UInt8](repeating: 0, count: 40)
            data += str(name)
            data += str("20261218T000000")
            data += [0, 0]
            return try? Ptp.ObjectInfo(handle: handle, data)
        }
        mediaItems = [makeInfo(101, "Z30_0001.JPG"), makeInfo(102, "Z30_0002.NEF"),
                      makeInfo(103, "Z30_0003.JPG")].compactMap { $0 }
        mediaThumbnails = Dictionary(uniqueKeysWithValues: mediaItems.map { ($0.handle, img) })
        if let info = mediaItems.first {
            mediaPreview = MediaPreview(info: info, image: img, loading: false,
                                        message: "左右滑动切换照片", shareData: nil, shareFilename: nil)
        }
    }

    /// Debug-only multi-slot/grid fixture for screenshots (not compiled in Release).
    func debugSeedMediaLibrary(slots: Int = 2) {
        guard mediaStorages.isEmpty, let img = loadStandbyImage() else { return }
        func str(_ s: String) -> [UInt8] {
            let u = Array(s.utf16)
            var b: [UInt8] = [UInt8(truncatingIfNeeded: u.count + 1)]
            for c in u { b.append(UInt8(truncatingIfNeeded: c)); b.append(UInt8(truncatingIfNeeded: c >> 8)) }
            b += [0, 0]
            return b
        }
        func obj(_ h: UInt32, _ name: String) -> Ptp.ObjectInfo {
            var d = Ptp.ints([0x0001_0001]) + Ptp.shorts([0x3801, 0]) + Ptp.ints([2048]) + [UInt8](repeating: 0, count: 40)
            d += str(name) + str("20261218T000000") + [0, 0]
            return try! Ptp.ObjectInfo(handle: h, d)
        }
        var cards: [NikonCamera.StorageSlot] = []
        for i in 0..<max(1, slots) {
            let cap = Int64(256 - i * 64)
            let empty = Int64(84 - i * 30)
            let info = NikonCamera.StorageInfo(totalBytes: cap * 1_073_741_824,
                                               freeBytes: empty * 1_073_741_824,
                                               freeImages: 964 - i * 120,
                                               label: "NIKON Z \(cap)GB")
            cards.append(NikonCamera.StorageSlot(id: UInt32(0x10 + i), info: info))
        }
        mediaStorages = cards; mediaStorageId = cards.first?.id
        mediaNotice = ""
        var list: [Ptp.ObjectInfo] = []
        for i in 0..<8 {
            let name = String(format: "Z30_%04d.%@", i + 1, i == 1 ? "NEF" : "JPG")
            list.append(obj(UInt32(200 + i), name))
        }
        mediaItems = list
        mediaThumbnails = Dictionary(uniqueKeysWithValues: mediaItems.map { ($0.handle, img) })
    }
#endif


    static func gyroLogFiles() -> [URL] {
        let docs = FileManager.default.urls(for: .documentDirectory, in: .userDomainMask)[0]
        let dir = docs.appendingPathComponent("陀螺仪记录", isDirectory: true)
        let urls = (try? FileManager.default.contentsOfDirectory(at: dir, includingPropertiesForKeys: [.contentModificationDateKey])) ?? []
        return urls.filter { $0.pathExtension == "gcsv" }.sorted { a, b in
            let da = (try? a.resourceValues(forKeys: [.contentModificationDateKey]).contentModificationDate) ?? .distantPast
            let db = (try? b.resourceValues(forKeys: [.contentModificationDateKey]).contentModificationDate) ?? .distantPast
            return da > db
        }
    }
}

import Photos
import UIKit
