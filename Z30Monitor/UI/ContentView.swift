import SwiftUI
import MetalKit
import Photos
import UniformTypeIdentifiers

/// Root screen — landscape only, rebuilt from "Nikon monitor UI设计规范" + 画板 1.
/// Three pages behind the left rail: 画面 (live monitor), 媒体 (card browser), 设置 (app settings).
struct ContentView: View {
    @EnvironmentObject var model: MonitorModel
    @Environment(\.scenePhase) private var scenePhase
    @ObservedObject private var orientation = OrientationManager.shared
    @ObservedObject private var gyro = GyroRecorder.shared
    @StateBox private var renderer: MonitorRenderer?
    @StateBox private var page: MonitorPage = .picture
    @StateBox private var pickingLut = false
    @StateBox private var showDiagnostics = false
    @StateBox private var showReadings = false
    @StateBox private var confirmDisconnect = false
    @StateBox private var confirmRemote = false
    @Namespace private var mediaZoomNamespace

    var body: some View {
        ZStack {
            MonitorUI.bg.ignoresSafeArea()
            // The live page stays in the hierarchy while 媒体 / 设置 is shown (hidden) so the
            // single Metal view keeps rendering and no second MTKView is created per page.
            ZStack {
                LandscapeMonitorView(page: $page, renderer: renderer)
                    .opacity(page == .picture ? 1 : 0)
                    .allowsHitTesting(page == .picture)
                if page != .picture {
                    HStack(spacing: 0) {
                        pageRail
                        switch page {
                        case .media: LandscapeMediaView()
                        case .settings: settingsEnvironment(SettingsPage(page: $page))
                        case .picture: EmptyView()
                        }
                    }
                    .background(MonitorUI.bg.ignoresSafeArea())
                    .transition(.opacity)
                    .zIndex(5)
                }
            }
            alerts
            // Full-screen camera-media viewer above every page (including the left rail), like
            // OpenZCine's root-level MediaStillPager/MediaPhotoViewer. Root placement is what
            // makes it physically full-screen in landscape; the transition is a horizontal
            // slide + cross-fade between items (and a matching slide when closing).
            if model.mediaPreview != nil {
                MediaPreviewOverlay(onClose: { withAnimation(.spring(response: 0.34, dampingFraction: 0.86)) { model.closeMediaPreview() } },
                                    onSave: { model.quickSaveMediaPreview() },
                                    onShare: { model.shareMediaPreview() })
                    .environmentObject(model)
                    // No .id here and no implicit root animation on mediaPreview.id! Both used
                    // to replace the overlay on every photo and leave the old instance on top,
                    // causing duplicated popups and a dead close button. The viewer is ONE stable
                    // instance across all photos; only its inner photo layer animates.
                    .zIndex(100)
                    .transition(.opacity)
            }
        }
        // iPad: the system status bar (time / date / battery) is a hard boundary. The layout
        // stays full-bleed (rails keep their width, the picture fills its column), but an opaque
        // strip covers the status-bar band above EVERY page and the photo viewer so no app UI —
        // rail, live picture, scopes, chrome, settings dock — shows beneath the clock / battery.
        .overlay(alignment: .top) { TopBoundaryStrip() }
        // Root animation only for page changes. Never animate mediaPreview identity here:
        // that recreates the modal and breaks the pager. Media transitions live inside the pager.
        .animation(.easeInOut(duration: 0.2), value: page)
        .background(MonitorUI.bg.ignoresSafeArea())
        .preferredColorScheme(.dark)
        .environment(\.mediaZoomNamespace, mediaZoomNamespace)
        .onAppear {
            model.appWillEnterForeground()
            let logModel = model
            #if DEBUG
            // Screenshot aids for UI work (simctl cannot synthesise touches). Debug builds only.
            //   -debugPage settings|media      opens that page ~1 s after launch
            //   -debugOpenEditPopup iso        opens that top-bar cell's edit popup ~1.5 s after launch
            let args = ProcessInfo.processInfo.arguments
            if let i = args.firstIndex(of: "-debugPage"), i + 1 < args.count,
               let target = MonitorPage(rawValue: args[i + 1]) {
                DispatchQueue.main.asyncAfter(deadline: .now() + 1.0) { page = target }
            }
            if let i = args.firstIndex(of: "-debugOpenEditPopup"),
               i + 1 < args.count,
               let field = CameraReadout.allCases.first(where: { String(describing: $0) == args[i + 1] }) {
                DispatchQueue.main.asyncAfter(deadline: .now() + 1.5) { model.loadProperty(field) }
            }
            if let i = args.firstIndex(of: "-debugRawExport"), i + 1 < args.count {
                let path = args[i + 1]
                DispatchQueue.main.asyncAfter(deadline: .now() + 1.5) { model.debugRawExportFixture(path: path) }
            }
            if args.contains("-debugMediaPreview") {
                DispatchQueue.main.asyncAfter(deadline: .now() + 1.3) {
                    page = .media
                    model.debugSeedMediaPreview()
                }
            }
            // UI test triggers: exercise the exact same model methods the real controls use.
            if args.contains("-debugMediaStepNext") {
                DispatchQueue.main.asyncAfter(deadline: .now() + 2.5) { _ = model.stepMediaPreview(1) }
                DispatchQueue.main.asyncAfter(deadline: .now() + 3.5) { _ = model.stepMediaPreview(1) }
            }
            if args.contains("-debugMediaClose") {
                DispatchQueue.main.asyncAfter(deadline: .now() + 3.5) { model.closeMediaPreview() }
            }
            if args.contains("-debugMediaLibrary") {
                DispatchQueue.main.asyncAfter(deadline: .now() + 1.1) {
                    model.debugSeedMediaLibrary()
                    model.mediaNotice = ""
                }
            }
            #endif
            orientation.logHandler = { [weak logModel] text in
                DispatchQueue.main.async { logModel?.log.add(text) }
            }
            // The landscape spec is the only layout: lock the interface to landscape on launch.
            if orientation.mode != .landscape { orientation.set(.landscape) } else { DispatchQueue.main.async { orientation.apply() } }
            if renderer == nil {
                let v = MTKView(frame: .zero, device: MonitorRenderer.device)
                if let r = MonitorRenderer(view: v) { renderer = r; model.renderer = r }
                else { model.log.add("Metal 渲染器初始化失败：着色器编译或 GPU 不可用") }
            }
        }
        .onChange(of: scenePhase) { phase in
            if phase == .background { model.appDidEnterBackground() }
            else { model.appWillEnterForeground() }
        }
        .fileImporter(isPresented: $pickingLut, allowedContentTypes: [.data], allowsMultipleSelection: false) { result in
            model.pickingDocument = false
            if case .success(let urls) = result, let url = urls.first { model.importLut(from: url) }
        }
        .sheet(isPresented: $showDiagnostics) { DiagnosticsSheet().environmentObject(model) }
        // A sheet can only be presented from a view that is in the hierarchy. The readings
        // request was wired to an `EmptyView().sheet` inside an `if page == .picture` branch,
        // so the Settings button flipped the flag with nothing on screen to present it.
        // Present it beside diagnostics from the root, where it is always mounted.
        .sheet(isPresented: $showReadings) { ReadingsSheet().environmentObject(model) }
    }

    /// Environment actions for the inline 设置 page (same actions the settings sheet receives).
    private func settingsEnvironment<V: View>(_ view: V) -> some View {
        view
            .environment(\.openDiagnostics, { showDiagnostics = true })
            .environment(\.openHomepage, { MonitorModel.openProjectHomepage() })
            .environment(\.openReadings, { showReadings = true })
            .environment(\.askDisconnect, { confirmDisconnect = true })
            .environment(\.askRemote, { confirmRemote = true })
    }

    /// Standalone left rail for the 媒体 / 设置 pages (identical slots to the 画面 page):
    /// 画面 / 连拍 / 媒体 / 设置, enlarged and evenly distributed. 连拍 jumps back to 画面 and opens
    /// the drive-mode popup.
    private var pageRail: some View {
        LeftRailTabs(page: $page, driveActive: model.editingField == .release,
                     outerWidth: MonitorAdapt.pageRailWidth) {
            if page != .picture { page = .picture }
            if model.editingField == .release {
                model.closeExposure()
            } else {
                model.loadProperty(.release)
            }
        }
    }

    // MARK: - Alerts & menus (split into small builders so type-checking stays tractable)

    @ViewBuilder private var alerts: some View {
        disconnectAlert
        remoteAlert
        cameraAlert
    }

    private var disconnectAlert: some View {
        EmptyView().alert("断开手机监看？", isPresented: $confirmDisconnect) {
            Button("返回", role: .cancel) {}
            Button("断开", role: .destructive) {
                model.userDisconnect()
            }
        } message: { Text("不会发送停止录像指令。若机身正在录像，请在相机上确认录制和保存状态。") }
    }

    private var remoteAlert: some View {
        EmptyView().alert("远程控制监看", isPresented: $confirmRemote) {
            Button("返回", role: .cancel) {}
            Button("开启") { model.startMonitoring(remoteControl: true) }
        } message: { Text("此模式用于普通监看无法出画时。连接期间机身快门可能不可用。") }
    }

    private var cameraAlert: some View {
        EmptyView().alert("相机提示", isPresented: Binding(get: { model.alert != nil }, set: { if !$0 { model.alert = nil } })) {
            Button("知道了") { model.alert = nil }
        } message: { Text(model.alert?.message ?? "") }
    }

}

/// "查看全部参数读数" list (CameraHud.details()).
struct ReadingsSheet: View {
    @EnvironmentObject var model: MonitorModel
    @Environment(\.dismiss) private var dismiss
    private var title: String {
        !model.connected ? "示例参数" : model.videoMode ? "视频参数（机身回报）" : "拍照参数（机身回报）"
    }
    var body: some View {
        NavigationStack {
            List(CameraReadout.all.filter { $0.code(movie: model.videoMode) != 0 }) { field in
                ReadingRow(field: field, value: model.readings[field] ?? CameraReadout.unavailable)
            }
            .scrollContentBackground(.hidden).background(MonitorUI.bg)
            .navigationTitle(title).navigationBarTitleDisplayMode(.inline)
            .toolbar { ToolbarItem(placement: .confirmationAction) { Button("关闭") { dismiss() } } }
        }
        .preferredColorScheme(.dark)
    }
}

private struct ReadingRow: View {
    let field: CameraReadout
    let value: String
    var body: some View {
        let shown = field == .card && value.isEmpty ? "未报告存储卡异常" : value
        HStack {
            Text(field.label).foregroundColor(MonitorUI.secondaryText)
            Spacer()
            Text(shown).foregroundColor(MonitorUI.text)
        }
    }
}

// MARK: - Settings (iOS Settings-style grouped list)

/// Environment actions so the sheet can trigger root-level alerts/sheets without owning them.
private struct OpenDiagnosticsKey: EnvironmentKey { static let defaultValue: (() -> Void)? = nil }
private struct OpenHomepageKey: EnvironmentKey { static let defaultValue: (() -> Void)? = nil }
private struct OpenReadingsKey: EnvironmentKey { static let defaultValue: (() -> Void)? = nil }
private struct AskDisconnectKey: EnvironmentKey { static let defaultValue: (() -> Void)? = nil }
private struct AskRemoteKey: EnvironmentKey { static let defaultValue: (() -> Void)? = nil }
extension EnvironmentValues {
    var openDiagnostics: (() -> Void)? { get { self[OpenDiagnosticsKey.self] } set { self[OpenDiagnosticsKey.self] = newValue } }
    var openHomepage: (() -> Void)? { get { self[OpenHomepageKey.self] } set { self[OpenHomepageKey.self] = newValue } }
    var openReadings: (() -> Void)? { get { self[OpenReadingsKey.self] } set { self[OpenReadingsKey.self] = newValue } }
    var askDisconnect: (() -> Void)? { get { self[AskDisconnectKey.self] } set { self[AskDisconnectKey.self] = newValue } }
    var askRemote: (() -> Void)? { get { self[AskRemoteKey.self] } set { self[AskRemoteKey.self] = newValue } }
}

/// 设置 page (left rail 设置): the same grouped list as before, hosted inline in landscape.
/// "完成" returns to the 画面 page; sheets for diagnostics / help / readings still present modally.
struct SettingsSheet: View {
    @EnvironmentObject var model: MonitorModel
    @ObservedObject private var gyro = GyroRecorder.shared
    @Environment(\.dismiss) private var dismiss
    @Environment(\.openDiagnostics) private var openDiagnostics
    @Environment(\.openHomepage) private var openHomepage
    @Environment(\.openReadings) private var openReadings
    @Environment(\.askDisconnect) private var askDisconnect
    @Environment(\.askRemote) private var askRemote
    /// Set when hosted inline (设置 page): "完成" navigates back to 画面 instead of dismissing.
    var inline = false
    var onDone: (() -> Void)? = nil
    private var gridNext: Int { model.grid == 0 ? 3 : model.grid == 3 ? 4 : 0 }

    var body: some View {
        NavigationStack {
            settingsContent
        }
        .preferredColorScheme(.dark)
        .presentationDetents([.large])
        .presentationDragIndicator(.visible)
    }

    #if DEBUG
    /// Screenshot aid: `-debugPage settings -debugScrollBottom` starts the list scrolled to its end
    /// so the lower sections can be captured without a swipe. Debug builds only. The reader has to
    /// wrap the list itself (a proxy from a `.background` does not see the scroll container).
    private var settingsContent: some View {
        ScrollViewReader { proxy in
            settingsList.onAppear {
                // Anchors: `-debugScrollBottom` → end of the list, `-debugScrollTo <id>` → that id.
                let args = ProcessInfo.processInfo.arguments
                var target: String? = args.contains("-debugScrollBottom") ? "settings.end" : nil
                if let i = args.firstIndex(of: "-debugScrollTo"), i + 1 < args.count { target = args[i + 1] }
                if let target = target {
                    // The list has no height yet at onAppear; wait for layout.
                    DispatchQueue.main.asyncAfter(deadline: .now() + 0.6) {
                        withAnimation { proxy.scrollTo(target, anchor: .center) }
                    }
                }
            }
        }
    }
    #else
    private var settingsContent: some View { settingsList }
    #endif

    private var settingsList: some View {
        List {
                Section("监看显示") {
                    Toggle("镜像显示", isOn: $model.mirror)
                    Toggle("触控对焦", isOn: $model.touchEnabled)
                    Picker("构图网格", selection: Binding(get: { model.grid }, set: { model.grid = $0 })) {
                        Text("关闭").tag(0); Text("三分").tag(3); Text("四分").tag(4)
                    }
                    if MonitorAdapt.isPad {
                        Toggle("预览充满屏幕", isOn: $model.aspectFillPreview)
                    }
                    if model.previewSizeApplied && !model.previewSizeOptions.isEmpty {
                        Picker("预览分辨率", selection: Binding(
                            get: { Int(model.previewSizeCurrent) },
                            set: { model.setPreviewSize(Int($0)) })) {
                            ForEach(model.previewSizeOptions, id: \.raw) { opt in
                                Text(opt.label).tag(Int(opt.raw))
                            }
                        }
                        .disabled(model.previewSizeBusy)
                    }
                }
                Section("辅助监看") {
                    Toggle("波形图", isOn: $model.waveform)
                    Toggle("直方图", isOn: $model.histogram)
                    Toggle("峰值对焦", isOn: $model.peaking)
                    Toggle("斑马纹", isOn: $model.zebra)
                    Picker("斑马纹阈值", selection: Binding(get: { model.zebraThreshold }, set: { model.zebraThreshold = $0; model.zebra = true; model.saveLutSettings() })) {
                        ForEach([85, 90, 95, 100], id: \.self) { Text("\($0)%").tag($0) }
                    }
                    Toggle("伪色", isOn: $model.falseColor)
                }
                Section {
                    // Each switch removes the whole item from the live picture (not rendered at all);
                    // independent of the 画面 tab's tap-to-hide, which only blanks them temporarily.
                    ForEach(MonitorModel.OverlayItem.allCases) { item in
                        Toggle(isOn: Binding(get: { model.overlayShown(item) }, set: { _ in model.toggleOverlay(item) })) {
                            VStack(alignment: .leading, spacing: 2) {
                                Text(item.title)
                                Text(item.subtitle).font(.system(size: 11)).foregroundColor(MonitorUI.secondaryText)
                            }
                        }
                    }
                } header: {
                    Text("画面元素").id("settings.overlays")
                } footer: {
                    Text("关闭后该项不再绘制在监看画面上。出图后再次点按“画面”页可临时隐藏全部元素。")
                }
                Section {
                    if model.connected {
                        HStack(spacing: 10) {
                            Image(systemName: model.flashOn ? "bolt.fill" : "bolt.slash")
                                .font(.system(size: 17, weight: .semibold))
                                .foregroundColor(model.flashOn ? Color.yellow : MonitorUI.secondaryText)
                                .frame(width: 26)
                            VStack(alignment: .leading, spacing: 2) {
                                Text(model.flashSupported == false ? "相机未提供闪光灯控制" : "当前闪光灯模式")
                                    .font(.system(size: 13, weight: .semibold))
                                Text(model.flashStatus).font(.system(size: 11)).foregroundColor(MonitorUI.secondaryText)
                            }
                            Spacer(minLength: 0)
                            if model.flashSupported != false && !model.flashChoices.isEmpty {
                                Text(model.flashCurrentLabel).font(.system(size: 13, weight: .semibold)).monospacedDigit()
                                    .foregroundColor(MonitorUI.cyan)
                            }
                        }
                        if model.flashSupported == false {
                            Text("机身未报告可选闪光模式").font(.system(size: 12)).foregroundColor(MonitorUI.secondaryText)
                        } else if model.flashChoices.isEmpty {
                            Text("正在读取闪光灯模式…").font(.system(size: 12)).foregroundColor(MonitorUI.secondaryText)
                        } else {
                            ForEach(model.flashChoices) { choice in
                                Button {
                                    model.setFlashMode(choice.raw)
                                } label: {
                                    HStack {
                                        Text(choice.label)
                                        Spacer()
                                        if model.flashRaw == choice.raw {
                                            Image(systemName: "checkmark").font(.system(size: 12, weight: .semibold)).foregroundColor(MonitorUI.cyan)
                                        }
                                    }
                                }
                                .disabled(model.flashBusy || model.flashSupported == false)
                            }
                        }
                        Text("模式来自机身闪光灯描述符（0x500C），每次选择后读取回确认；相机未提供闪光输出补偿 / 光比等属性。").font(.system(size: 11)).foregroundColor(MonitorUI.secondaryText)
                    } else if model.connecting {
                        HStack(spacing: 8) {
                            ProgressView().controlSize(.small)
                            Text("连接后读取闪光灯模式…").foregroundColor(MonitorUI.secondaryText)
                        }
                    } else {
                        Text("连接相机后读取闪光灯模式").foregroundColor(MonitorUI.secondaryText)
                    }
                } header: {
                    Text("闪光灯").id("settings.flash")
                }
                Section {
                    if model.connected {
                        LabeledContent("相机", value: "\(model.cameraManufacturer) \(model.cameraModel)")
                        LabeledContent("固件版本", value: model.cameraFirmwareVersion.isEmpty ? "—" : model.cameraFirmwareVersion)
                        LabeledContent("连接方式") {
                            Text(model.cameraTransportName.isEmpty ? "USB · PTP" : "\(model.cameraTransportName) · PTP")
                        }
                        LabeledContent("连接状态") {
                            Text(model.monitoring ? "已连接 · 实时取景" : "已连接")
                        }
                        if let at = model.cameraConnectedAt {
                            LabeledContent("连接时间") {
                                Text(at, format: .dateTime.hour().minute().second())
                            }
                        }
                        LabeledContent("PTP 能力", value: "操作 \(model.cameraPtpOperations.count) · 属性 \(model.cameraPtpProperties.count)")
                    } else if model.connecting {
                        HStack(spacing: 8) {
                            ProgressView().controlSize(.small)
                            Text("正在读取相机连接信息…").foregroundColor(MonitorUI.secondaryText)
                        }
                    } else {
                        Text("未连接相机").foregroundColor(MonitorUI.secondaryText)
                    }
                } header: {
                    Text("相机连接信息").id("settings.connection")
                } footer: {
                    Text("型号、固件和能力集由相机通过 USB PTP 报告；监看画面本身不会上传到网络。")
                }
                Section("相机") {
                    if model.connected {
                        Button("查看全部参数读数") { close(); openReadings?() }
                        if !model.monitoring { Button("远程控制监看…") { close(); askRemote?() } }
                        Button("断开相机", role: .destructive) { close(); askDisconnect?() }
                    } else if model.connecting {
                        HStack(spacing: 8) {
                            ProgressView().controlSize(.small)
                            Text("正在连接相机…").foregroundColor(MonitorUI.secondaryText)
                        }
                    } else {
                        Button("连接相机") { close(); model.connectTapped() }
                        if model.cameraDenied {
                            Button("打开系统设置") { close(); model.openSystemSettings() }
                        }
                    }
                    if model.hasDisplay && model.lutEnabled && model.activeLut != nil && model.lutStrength > 0 {
                        Button("存原始帧（不含 LUT）") { close(); model.saveMonitorFrame(includeLut: false) }
                    }
                }
                Section {
                    Toggle("陀螺仪记录", isOn: Binding(get: { GyroRecorder.shared.enabled }, set: { model.gyroSettingChanged($0) }))
                    if GyroRecorder.shared.enabled {
                        Text(GyroRecorder.shared.status).font(.system(size: 11)).foregroundColor(MonitorUI.secondaryText)
                    }
                    if let err = GyroRecorder.shared.errorText {
                        Text(err).font(.system(size: 11)).foregroundColor(MonitorUI.warning)
                    }
                    let files = MonitorModel.gyroLogFiles()
                    if let last = files.first {
                        LabeledContent("最近记录", value: last.lastPathComponent)
                        ShareLink(item: last) { Label("共享陀螺仪记录（\(files.count) 份）", systemImage: "square.and.arrow.up") }
                        Text("GCSV 1.3 · 约 100 Hz 手机陀螺角速度，与录像同步").font(.system(size: 11)).foregroundColor(MonitorUI.secondaryText)
                    }
                } header: {
                    Text("陀螺仪记录").id("settings.gyro")
                } footer: {
                    Text("开启后在相机开始录像时记录手机陀螺仪，结束录像后保留录制前后各 2 秒。文件位于 我的 \(UIDevice.current.userInterfaceIdiom == .pad ? "iPad" : "iPhone") › Nikon Monitor › 陀螺仪记录，可通过共享按钮导出。陀螺仪记录不会控制相机。")
                }
                Section("帮助与诊断") {
                    Button("连接帮助") { openHomepage?() }
                    Button("查看诊断记录") { openDiagnostics?() }
                }
                Section {
                    Text("Nikon Monitor \(MonitorModel.appVersionString) · iOS\n部分逻辑参考 zhangyule0/z30monitor\n部分代码引用 OpenZCine")
                        .font(.system(size: 12)).foregroundColor(MonitorUI.secondaryText)
                        .id("settings.end")
                }
        }
        .scrollContentBackground(.hidden)
        // iPad: keep the grouped form at a comfortable reading width instead of stretching a
        // toggle row across the whole 1090 pt canvas (HIG: cap content width on regular width).
        // The page background is applied after the frame so the side margins stay the page bg.
        .frame(maxWidth: MonitorAdapt.isPad ? 860 : .infinity)
        .frame(maxWidth: .infinity, alignment: .center)
        .background(MonitorUI.bg)
        // UIKit's inline scroll-host otherwise places its scroll safe-area region above the
        // SwiftUI inset, letting a row scroll under the dock. Disable automatic content-inset
        // adjustment so the inset reserves real, opaque space above the list in both directions.
        // iPhone has no status bar in landscape, so the fixed 36 pt dock can sit at the
        // physical top. iPad keeps its status bar (time / battery), so the dock must stay
        // below that safe-area inset or the title and Done overlap the system clock.
        .ignoresSafeArea(edges: MonitorAdapt.isPad ? [] : .top)
        .onAppear { model.refreshFlash() }
        // Native controls with a 36 pt top dock: a little shorter than the standard ~44 pt nav bar
        // but roomy enough that the larger 19 pt title and Done control do not feel cramped.
        // The title is centred; Done has a full 44 pt hit target overlapping the dock's height
        // without increasing layout height. The List is the only scrolling content beneath it.
        .toolbar(.hidden, for: .navigationBar)
        .safeAreaInset(edge: .top, spacing: 0) {
            ZStack {
                Text("设置")
                    .font(.system(size: 19, weight: .semibold))
                    .foregroundColor(.white)
                    .frame(maxWidth: .infinity)
                    .accessibilityAddTraits(.isHeader)
                HStack {
                    Spacer()
                    Button("完成") { close() }
                        .buttonStyle(.borderless)
                        .foregroundColor(MonitorUI.cyan)
                        .controlSize(.regular)
                        .frame(minWidth: 44, minHeight: 44)
                        .contentShape(Rectangle())
                }
                .padding(.horizontal, 9)
            }
            .frame(height: 36)
            // iPad keeps a system status bar; keep the dock (title + Done) below it instead of
            // drawing under the clock / battery. iPhone landscape has no status bar.
            .padding(.top, MonitorAdapt.isPad ? MonitorAdapt.windowTopInset : 0)
            // Opaque so scrolled list rows never show through behind the title/Done. The fixed
            // inset reserves its 36 pt above the List; top safe-area gutter stays the system bg.
            .background(MonitorUI.bg.ignoresSafeArea(edges: .top))
            .zIndex(3)
        }
    }

    private func close() {
        if inline { onDone?() } else { dismiss() }
    }
}

/// Inline host for the 设置 page: the environment actions come from ContentView.
struct SettingsPage: View {
    @Binding var page: MonitorPage
    var body: some View { SettingsSheet(inline: true, onDone: { page = .picture }) }
}

// MARK: - Reusable styles

struct PillButtonStyle: ButtonStyle {
    var fill: Color; var border: Color; var text: Color = MonitorUI.text
    var height: CGFloat = 42; var size: CGFloat = 12.5; var bold: Bool = false
    func makeBody(configuration: Configuration) -> some View {
        configuration.label
            .font(.system(size: size, weight: bold ? .bold : .regular)).foregroundColor(text)
            .padding(.horizontal, 14).frame(height: height)
            .background(RoundedRectangle(cornerRadius: height / 2).fill(fill.opacity(configuration.isPressed ? 0.7 : 1))
                .overlay(RoundedRectangle(cornerRadius: height / 2).stroke(border, lineWidth: 1)))
    }
}

struct CircleButtonStyle: ButtonStyle {
    var size: CGFloat = 38
    var fontSize: CGFloat = 20
    func makeBody(configuration: Configuration) -> some View {
        configuration.label.font(.system(size: fontSize)).foregroundColor(MonitorUI.text)
            .frame(width: size, height: size)
            .background(Circle().fill(Color(hex: 0x12151D).opacity(0.7))
                .overlay(Circle().stroke(MonitorUI.borderStrong, lineWidth: 1)).opacity(configuration.isPressed ? 0.7 : 1))
    }
}

struct ToolButtonStyle: ButtonStyle {
    var active: Bool; var gold: Bool
    func makeBody(configuration: Configuration) -> some View {
        configuration.label.font(.system(size: 10, weight: active ? .bold : .regular))
            .foregroundColor(active ? (gold ? MonitorUI.gold : MonitorUI.cyan) : MonitorUI.text)
            .frame(maxWidth: .infinity).frame(height: 42)
            .background(RoundedRectangle(cornerRadius: 10).fill(active ? (gold ? MonitorUI.goldTint : MonitorUI.cyanTint) : .clear)
                .overlay(RoundedRectangle(cornerRadius: 10).stroke(active ? (gold ? MonitorUI.goldBorder : MonitorUI.cyanBorder) : .clear, lineWidth: 1)))
    }
}

struct ReadoutCell: View {
    let field: CameraReadout
    let value: String
    let selected: Bool
    let compact: Bool
    var body: some View {
        VStack(alignment: .leading, spacing: 0) {
            Text(field == .picture && compact ? "校准" : field.label)
                .font(.system(size: 9.5)).foregroundColor(selected ? MonitorUI.gold : MonitorUI.secondaryText)
            Text(value).font(.system(size: 13, weight: .bold)).monospacedDigit()
                .foregroundColor(selected ? MonitorUI.gold : MonitorUI.text).lineLimit(1).minimumScaleFactor(0.7)
        }
        .frame(maxWidth: .infinity, alignment: .leading).padding(.horizontal, 7).padding(.vertical, 5)
        .background(RoundedRectangle(cornerRadius: 9).fill(selected ? MonitorUI.goldTint : .clear)
            .overlay(RoundedRectangle(cornerRadius: 9).stroke(selected ? MonitorUI.goldBorder : .clear, lineWidth: 1)))
        .animation(.easeInOut(duration: 0.16), value: selected)
    }
}

/// Camera readout value chips (portrait 2×3 grid / landscape rail).
struct DiagnosticsSheet: View {
    @EnvironmentObject var model: MonitorModel
    @Environment(\.dismiss) private var dismiss
    var body: some View {
        NavigationStack {
            ScrollView {
                VStack(alignment: .leading, spacing: 8) {
                    Label("日志实时保存至：文件 App → 我的 \(UIDevice.current.userInterfaceIdiom == .pad ? "iPad" : "iPhone") → Nikon Monitor → Nikon Monitor 日志.log", systemImage: "folder")
                        .font(.system(size: 11)).foregroundColor(MonitorUI.secondaryText)
                        .fixedSize(horizontal: false, vertical: true)
                    Text("\(model.connected ? model.cameraModel : "未连接") / iOS\n硬件验证：未完成\n不包含照片或视频内容。\n\n\(model.log.text)")
                        .font(.system(size: 12, design: .monospaced)).foregroundColor(MonitorUI.text)
                        .textSelection(.enabled).frame(maxWidth: .infinity, alignment: .leading)
                }
                .padding(16)
            }
            .background(MonitorUI.bg)
            .navigationTitle("最近诊断记录").navigationBarTitleDisplayMode(.inline)
            .toolbar {
                ToolbarItem(placement: .cancellationAction) { Button("关闭") { dismiss() } }
                ToolbarItem(placement: .confirmationAction) {
                    Button("复制") { UIPasteboard.general.string = model.log.text }
                }
                ToolbarItem(placement: .bottomBar) {
                    Button("导出") {
                        // Share the persisted log file itself (covers history beyond the in-memory ring).
                        exportURL = model.log.fileURL
                    }
                }
            }
            .sheet(isPresented: Binding(get: { exportURL != nil }, set: { if !$0 { exportURL = nil } })) {
                if let url = exportURL { ShareSheet(items: [url]) }
            }
        }
        .preferredColorScheme(.dark)
    }
    @StateBox private var exportURL: URL?
    init() {}
}

struct ShareSheet: UIViewControllerRepresentable {
    let items: [Any]
    func makeUIViewController(context: Context) -> UIActivityViewController { UIActivityViewController(activityItems: items, applicationActivities: nil) }
    func updateUIViewController(_ uiViewController: UIActivityViewController, context: Context) {}
}

/// iPad status-bar safety boundary. Covers only the system status-bar strip (time / date /
/// battery) with the app's page background so no app UI is drawn beneath it; the system's own
/// status bar glyphs are composited above the app by iOS. Height is the robust
/// `MonitorAdapt.windowTopInset` (never below the 32 pt iPad status bar). Not tappable: touches
/// pass through to the system status bar. No-op on iPhone (no landscape status bar).
struct TopBoundaryStrip: View {
    var body: some View {
        let h = MonitorAdapt.windowTopInset
        if MonitorAdapt.isPad && h > 0 {
            Rectangle().fill(MonitorUI.bg)
                .frame(maxWidth: .infinity)
                .frame(height: h)
                .ignoresSafeArea(edges: .top)
                .allowsHitTesting(false)
                .accessibilityHidden(true)
        }
    }
}

// MARK: - Alerts / menus applied at root (kept separate for readability)

extension ContentView {
    func applyRootModifiers<V: View>(_ view: V) -> some View { view }
}
