import SwiftUI
import Photos

/// Landscape monitor page (画面) rebuilt from "Nikon monitor UI设计规范" + 画板 1 (812 × 375 pt).
///   • top red glass bar: VIDEO/PHOTO · shutter · aperture · ISO · WB · timecode · 设定优化校准 · codec
///     (the shutter / aperture / ISO / WB / picture-control cells open the adjustment dial);
///   • left rail: three slots at 25 % / 50 % / 75 % of the height — 画面 (icon) · 快门 (shutter key) · 设置 (icon);
///   • bottom cyan glass tiles: 波形图 (left) · 视频格式 / 照片格式 (centre) · 直方图 (right) · 监看;
///   • right rail: 对焦辅助 · 斑马纹 · 伪色 · 画幅 · 防抖 · 曝光 · LUT · 监看 — each opens a glass panel.
import SwiftUI
import Photos

/// Landscape monitor page (画面) rebuilt from "Nikon monitor UI设计规范" + the latest wireframe.
///   • top red glass bar: 焦距 · 快门 · 光圈 · ISO · WB · 设定优化校准 · timecode · VIDEO/PHOTO · PASM;
///   • left rail: 画面 / 媒体 / 设置 icon tabs at 25 % / 50 % / 75 % of the height;
///   • bottom cyan glass tiles: 波形图 (top-left) · 直方图 (bottom-left) · 预计剩余录制时间 /
///     剩余存储 progress tile (bottom-centre) · 视频/照片格式 (top-right) · 麦克风信息 (bottom-right);
///   • right rail: 辅助监看 · 构图辅助 · 画幅参考 · 录制/拍摄 (red key at 50 %) · 防抖 · 曝光补偿 · LUT.
struct LandscapeMonitorView: View {
    @EnvironmentObject var model: MonitorModel
    @Binding var page: MonitorPage
    let renderer: MonitorRenderer?
    @StateBox private var panel: AssistPanelKind? = nil
    @StateBox private var enlarged: ScopeKind? = nil
    /// Toggled by tapping the active 画面 tab again: hides the top readout bar, the bottom info
    /// tiles (波形图 / 直方图 / 存储 / 格式 / 麦克风) and the status badges for an unobstructed
    /// picture. Monitoring overlays (grid, peaking, zebra…) stay as they are.
    @StateBox private var chromeHidden = false
    /// The window's own safe-area insets. Read from the key window because the full-bleed root
    /// ignores the safe area and SwiftUI then reports zero insets inside it. This is the same
    /// inset the system uses for the notch / Dynamic Island and the home indicator.
    @StateBox private var windowSafeInsets = EdgeInsets()
    /// The 辅助监看 panel opens a dedicated HUD submenu rather than listing its controls inline.
    @StateBox private var hudSubmenu = false

    enum AssistPanelKind: String, Identifiable {
        case assist, composition, aspect, lut, flash, focus, microphone
        var id: String { rawValue }
        var title: String {
            switch self {
            case .assist: return "辅助监看"
            case .composition: return "构图辅助"
            case .aspect: return "画幅参考"
            case .lut: return "LUT"
            case .flash: return "闪光控制"
            case .focus: return "对焦模式"
            case .microphone: return "麦克风"
            }
        }
    }

    var body: some View {
        GeometryReader { proxy in
            // Full-screen canvas. Both side rails take the same outer width (right rail + one
            // safe-area gutter), so the preview is horizontally centred on the display. Controls
            // keep their previous sizes; only the dark rail backgrounds extend into the safe
            // gutter, and the interactive rail content is inset away from the notch / island.
            let gutter = max(windowSafeInsets.leading, windowSafeInsets.trailing)
            let railOuter = max(MonitorAdapt.railWidth, MonitorAdapt.rightRailWidth) + gutter
            HStack(spacing: 0) {
                // Same outer width as the 媒体 / 设置 page rail, so switching pages never
                // changes the rail's width. iPhone keeps its 14 pt leftward preview nudge.
                leftRail(insets: windowSafeInsets, outerWidth: MonitorAdapt.leftRailOuter(gutter: gutter))
                ZStack {
                    MonitorUI.voidBlack
                    liveFrame
                    chrome(insets: windowSafeInsets)
                    // p1-style quick-menu popup: full-height column docked at the trailing edge of
                    // the preview (left of the right rail). Tapping the preview closes it.
                    if let kind = panel {
                        ZStack(alignment: .trailing) {
                            // Full-preview transparent scrim. A tap anywhere outside the popup card
                            // closes it. HUD visibility is derived from the panel's state, so it
                            // returns in the same transaction that removes the panel.
                            Color.black.opacity(0.001)
                                .contentShape(Rectangle())
                                .onTapGesture { closeRightOverlay() }
                            // 辅助监看 primary stays at the right; its child (HUD / 构图辅助 /
                            // 画幅参考) appears directly to its left as a second glass card.
                            HStack(alignment: .center, spacing: 8) {
                                if kind == .assist, let sub = assistSubmenu {
                                    assistSubPanel(sub)
                                }
                                popupContent(kind)
                            }
                            // Both cards share the same symmetric vertical inset and are centred
                            // on the screen's horizontal centre line.
                            .padding(.vertical, popupVerticalInset)
                            .padding(.trailing, 10)
                            .padding(.leading, 10)
                        }
                        .zIndex(20)
                        .transition(.move(edge: .trailing).combined(with: .opacity))
                    }
                    // p1-style top-bar edit popup (快门 / 光圈 / ISO / 白平衡 / 优化校准 / 连拍):
                    // same full-height trailing column; tap the preview to dismiss.
                    if let field = model.editingField {
                        ZStack(alignment: .trailing) {
                            Color.black.opacity(0.001)
                                .contentShape(Rectangle())
                                .onTapGesture { closeRightOverlay() }
                            TopBarEditPopup(field: field)
                                // Every top-bar / rail dial is the same card style and inset as 画幅参考:
                                // system Liquid Glass with rounded corners, 10 pt from the edges and
                                // clear of the notch and the home indicator.
                                .padding(.vertical, popupVerticalInset)
                                .padding(.trailing, 10)
                                .padding(.leading, 10)
                        }
                        .zIndex(25)
                        .transition(.move(edge: .trailing).combined(with: .opacity))
                    }
                }
                .frame(maxWidth: .infinity, maxHeight: .infinity)
                .clipped()
                rightRail(insets: windowSafeInsets, outerWidth: railOuter)
            }
            .frame(width: proxy.size.width, height: proxy.size.height)
            .onAppear {
                windowSafeInsets = Self.readSafeAreaInsets()
                #if DEBUG
                let args = ProcessInfo.processInfo.arguments
                if args.contains("-debugPanelComposition") { panel = .composition }
                if args.contains("-debugPanelAssist") { panel = .assist }
                if args.contains("-debugPanelFlash") { panel = .flash }
                if args.contains("-debugPanelFocus") { panel = .focus }
                if args.contains("-debugFocusData") { model.debugSeedFocusFlash() }
                if args.contains("-debugPhotoExport") { model.photoExportStage = .downloading(retries: 0) }
                if args.contains("-debugPhotoSaved") { model.debugPhotoSavedBanner() }
                if let i = args.firstIndex(of: "-debugScope"), i + 1 < args.count {
                    enlarged = args[i + 1] == "histogram" ? .histogram : (args[i + 1] == "waveform" ? .waveform : nil)
                }
                if args.contains("-debugPanelMic") { model.debugSeedMicControls(); panel = .microphone }
                if let i = args.firstIndex(of: "-debugAssistSub"), i + 1 < args.count,
                   let sub = AssistSubmenu(rawValue: args[i + 1]) {
                    panel = .assist
                    assistSubmenu = sub
                }
                if args.contains("-debugClosePanelAfter") {
                    DispatchQueue.main.asyncAfter(deadline: .now() + 3.5) { closeRightOverlay() }
                }
                #endif
            }
            .onChange(of: windowSafeInsets) { _ in }
            .overlay {
                if let kind = enlarged {
                    // Enlarged scopes are monitor HUD too: use native Liquid Glass behind the
                    // chart for legibility over any frame, with clear margins inside the safe
                    // area. The plot itself keeps its transparent trace/grid.
                    EnlargedScopeView(kind: kind, snapshot: model.scopes) { enlarged = nil }
                        .padding(.top, windowSafeInsets.top + 4)
                        .padding(.bottom, windowSafeInsets.bottom + 4)
                        .padding(.horizontal, 10)
                        .zIndex(30)
                }
            }
        }
        // The canvas itself spans the full display; the controls above read the real window
        // insets explicitly instead of using the zero insets SwiftUI reports here.
        .ignoresSafeArea()
        .animation(.easeInOut(duration: 0.18), value: panel)
        .animation(.easeInOut(duration: 0.18), value: model.editingField)
        .animation(.easeInOut(duration: 0.16), value: enlarged)
        .onChange(of: page) { newPage in
            enlarged = nil
            closeRightOverlay()
        }
        .onChange(of: panel) { newPanel in
            if newPanel != .assist { hudSubmenu = false }
        }
    }

    /// Right-side popup/field editor is open. While it is visible the picture HUD (top info
    /// bar, bottom glass tiles, status badges, AF brackets and tool overlays) is hidden so it
    /// does not compete with the translucent menu. HUD visibility is derived, never persisted:
    /// the user's `hudEnabled` and individual module switches are untouched, and closing the
    /// menu (blank tap, panel button, rail button, page change) restores exactly the HUD that
    /// was configured before opening.
    private var rightOverlayOpen: Bool { panel != nil || model.editingField != nil }
    /// Left shift of the preview picture + its HUD as one unit. The actual display has a wider
    /// right tool rail than left menu plus asymmetric notch gutters; subtracting this from the
    /// left rail's outer footprint moves the preview and HUD straight left by the same amount
    /// while the right rail stays docked. It also turns a small gray strip at the left of the
    /// picture into usable image area. Controls stay full-size and inside the safe area.
    static let previewLeftShift: CGFloat = 14

    /// Right-side submenu state inside 辅助监看: nil = primary 辅助监看 panel, otherwise its
    /// child menu appears as a second glass card immediately to the LEFT of the primary card.
    @StateBox private var assistSubmenu: AssistSubmenu? = nil
    enum AssistSubmenu: String { case hud, composition, aspect }

    /// Vertical inset shared by BOTH ends of every right-side popup (right rail panels AND
    /// top-bar/numeric field editors). A single value guarantees the card's geometric centre
    /// equals the screen's horizontal centre line. The previous top = safeTop + 10 and bottom =
    /// max(12, safeBottom + 10) differed whenever the notch-side top inset and Home-indicator
    /// bottom inset were unequal, shifting the whole panel upward or downward.
    private var popupVerticalInset: CGFloat {
        max(windowSafeInsets.top, windowSafeInsets.bottom) + 10
    }

    /// One close path for the scrim, right-rail background and any explicit close buttons.
    private func closeRightOverlay() {
        panel = nil
        hudSubmenu = false
        assistSubmenu = nil
        if model.editingField != nil { model.closeExposure() }
    }

    /// Reads the key window's UIKit safe-area insets, including the horizontal notch / Dynamic
    /// Island gutter in landscape and the bottom home-indicator strip.
    private static func readSafeAreaInsets() -> EdgeInsets {
        let windows = UIApplication.shared.connectedScenes
            .compactMap { $0 as? UIWindowScene }
            .flatMap { $0.windows }
        guard let window = windows.first(where: { $0.isKeyWindow }) ?? windows.first else { return EdgeInsets() }
        let i = window.safeAreaInsets
        // Top: never trust UIKit's inset alone on iPad — it can fall back to 10 pt after launch
        // while the system status bar (time / battery) stays 32 pt tall. MonitorAdapt uses the
        // larger of the window inset, the scene's status-bar frame and the 32 pt iPad bar so no
        // app control / chrome can enter the status-bar strip.
        return EdgeInsets(top: max(i.top, MonitorAdapt.windowTopInset),
                          leading: i.left, bottom: i.bottom, trailing: i.right)
    }

    // MARK: - Left rail

    /// Left rail: 画面 / 连拍 / 媒体 / 设置 — enlarged icon-over-caption tabs evenly distributed in
    /// four equal bands. 连拍 opens the drive-mode popup (photo mode only).
    private func leftRail(insets: EdgeInsets, outerWidth: CGFloat) -> some View {
        ZStack(alignment: .leading) {
            MonitorGlass.railSurface
            LeftRailTabs(page: $page, driveActive: model.editingField == .release,
                         onReselect: {
                // 画面 tapped again: if a right-side menu is open it closes and the HUD returns;
                // only when no menu is open does this toggle the user's manual HUD visibility.
                if rightOverlayOpen || enlarged != nil {
                    enlarged = nil
                    closeRightOverlay()
                } else {
                    chromeHidden.toggle()
                }
            }, outerWidth: outerWidth, leadingInset: insets.leading) {
                panel = nil
                if model.editingField == .release {
                    model.closeExposure()
                } else {
                    model.loadProperty(.release)
                }
            }
            .frame(width: outerWidth)
        }
        .frame(width: outerWidth, alignment: .leading)
    }

    // MARK: - Live frame + overlays

    private var liveFrame: some View {
        GeometryReader { proxy in
            ZStack {
                if let r = renderer {
                    MonitorMetalView(renderer: r, effects: effects)
                    let rect = fittedFrameRect(in: proxy.size)
                    ZStack {
                        FrameOverlay(geometry: model.focusGeometry, image: model.currentImage, grid: model.grid,
                                     mirror: model.mirror,
                                     focusVisible: MonitorHudPolicy.itemVisible(userEnabled: model.hudEnabled, rightMenuOpen: rightOverlayOpen) && model.overlayShown(.afBrackets),
                                     falseColor: model.falseColor,
                                     splitVisible: splitVisible && model.overlayShown(.splitHandle), splitPos: $model.lutSplitPos,
                                     hudVisible: !rightOverlayOpen, aspectFill: fillPreview,
                                     onSplitFinished: { model.saveLutSettings() })
                        // Composition guides are not HUD chrome. Keep the grid / aspect frame /
                        // horizon visible while their own right-side menu is open, so each change
                        // can be previewed immediately behind the translucent card.
                        // In aspect-fill the frame rect extends past the preview column; the
                        // guide shade must only cover the VISIBLE picture area.
                        CompositionOverlay(rect: rect.intersection(CGRect(origin: .zero, size: proxy.size)),
                                           aspect: model.aspectGuide, level: model.levelEnabled,
                                           rollDegrees: model.cameraMetadata?.angles?.rollDegrees,
                                           pitchDegrees: model.cameraMetadata?.angles?.pitchDegrees,
                                           crosshair: model.crosshair, centerDot: model.centerDot)
                    }
                    .contentShape(Rectangle())
                    .onTapGesture { location in
                        guard model.touchEnabled, let f = model.focusGeometry, model.currentImage != nil,
                              model.connected, model.hasFrame, !model.busy else { return }
                        let r = rect
                        guard r.width > 0, r.height > 0 else { return }
                        let x = Float((location.x - r.minX) / r.width), y = Float((location.y - r.minY) / r.height)
                        guard x >= 0, x <= 1, y >= 0, y <= 1 else { return }
                        model.touchFocus(geometry: f, x: model.mirror ? 1 - x : x, y: y)
                    }
                }
            }
        }
        .animation(.easeInOut(duration: 0.25), value: model.hasFrame)
    }

    private func fittedFrameRect(in size: CGSize) -> CGRect {
        guard let img = model.currentImage, img.width > 0, img.height > 0 else { return .zero }
        // iPad uses aspect-fill (same rule as the Metal kernel's `aspectFill`) so the preview
        // has no black letterbox bands; overlays, grid, AF brackets and touch focus all use the
        // same (slightly oversized) frame rect, clipped by the preview column.
        let s = fillPreview
            ? max(size.width / CGFloat(img.width), size.height / CGFloat(img.height))
            : min(size.width / CGFloat(img.width), size.height / CGFloat(img.height))
        let w = CGFloat(img.width) * s, h = CGFloat(img.height) * s
        return CGRect(x: (size.width - w) / 2, y: (size.height - h) / 2, width: w, height: h)
    }

    /// iPad's preview fills its column (no black letterbox bands) unless the user turns the
    /// 「预览画面充满屏幕」 switch off in 设置 → 监看显示. iPhone always keeps aspect-fit.
    private var fillPreview: Bool { MonitorAdapt.isPad && model.aspectFillPreview }

    private var splitVisible: Bool {
        model.hasDisplay && model.lutEnabled && model.activeLut != nil && model.lutStrength > 0 && model.lutSplit && !model.falseColor
    }

    private var effects: MonitorRenderer.Effects {
        var e = MonitorRenderer.Effects()
        e.lut = model.lutEnabled ? model.activeLut?.lut : nil
        e.strength = Float(model.lutStrength) / 100
        e.split = model.lutSplit
        e.splitPos = model.lutSplitPos
        e.mirror = model.mirror
        e.zebra = model.zebra ? Float(model.zebraThreshold) / 100 : 0
        e.zebraDirection = model.zebraDirection.shaderValue
        e.peaking = model.peaking
        e.peakingColor = SIMD3(model.peakingColor.rgb.r, model.peakingColor.rgb.g, model.peakingColor.rgb.b)
        e.peakingStrength = Float(model.peakingStrength) / 100
        e.falseColor = model.falseColor
        e.aspectFill = fillPreview
        return e
    }

    // MARK: - Chrome

    private func chrome(insets: EdgeInsets) -> some View {
        // Hidden by a second tap on the 画面 tab: nothing is drawn so gestures fall through to the
        // live frame (touch focus etc.). The connection prompt stays until a frame arrives.
        // Independently of that, each of the three overlay items can be switched off for good in
        // 设置 → 辅助监看; a switched-off item is not rendered at all (not blanked in place).
        // `hudEnabled` is the single screen-HUD switch controlled from 辅助监看 → HUD 监看.
        // It must actually gate the top readout bar, bottom glass tiles and status badges; tying
        // it only to the AF bracket and the readout polling left visible HUD chrome on screen
        // after switching it off. Hidden chrome also stops taking touches (allowHitTesting).
        let hidden = MonitorHudPolicy.hidden(userEnabled: model.hudEnabled, rightMenuOpen: rightOverlayOpen,
                                              chromeHidden: chromeHidden, hasFrame: model.hasFrame)
        let showTop = model.overlayShown(.topBar)
        let showTiles = model.overlayShown(.bottomTiles)
        let showBadges = model.overlayShown(.statusBadges)
        return VStack(spacing: 0) {
            if !hidden && showTop { topBar }
            if !model.hasFrame && !rightOverlayOpen {
                connectionPrompt.padding(.top, hidden ? 0 : 6)
            } else if !hidden && showBadges && (model.frameStalledSeconds != nil || recordingText != nil) {
                HStack(spacing: 6) {
                    if let stalled = model.frameStalledSeconds { stalledBadge(stalled) }
                    if let rec = recordingText { recBadge(rec) }
                    Spacer(minLength: 0)
                }
                .padding(.top, 6)
            }
            Spacer(minLength: 0)
            if enlarged == nil && !hidden && showTiles { bottomTiles }
        }
        .padding(.horizontal, 6)
        .padding(.top, hidden ? insets.top : insets.top + 6)
        // Measured against the PHYSICAL screen edges: the top readout bar sits insets.top + 6
        // from the top. The lower HUD previously added insets.bottom + 6 while the top often had
        // zero safe inset in landscape, leaving it ~20 pt higher than the top HUD. Use the same
        // top-inset + 6 value at the bottom (the full-screen canvas is edge-to-edge). This is the
        // operator's explicit request for equal top/bottom distances; the lower tiles now enter
        // the Home indicator region as far as necessary to achieve that equal margin.
        .padding(.bottom, insets.top + 6)
        .overlay(alignment: .top) {
            if !model.videoMode && model.photoExportStage != .idle && !hidden {
                photoExportStatusChip
                    .padding(.top, insets.top + 58)
            }
        }
        .allowsHitTesting(!(hidden && model.hasFrame))
        .animation(.easeInOut(duration: 0.18), value: chromeHidden)
        .animation(.easeInOut(duration: 0.16), value: model.hudEnabled)
    }

    /// Photo shutter feedback. This is a native status capsule (not a modal) so the operator
    /// can keep seeing live view. It never says "saved" until PhotoKit confirmed the JPEG write.
    private var photoExportStatusChip: some View {
        let stage = model.photoExportStage
        return HStack(spacing: 6) {
            if stage.active { ProgressView().controlSize(.mini).tint(MonitorUI.cyan) }
            else if case .saved = stage { Image(systemName: "checkmark.circle.fill").foregroundColor(MonitorUI.live) }
            else { Image(systemName: "exclamationmark.triangle.fill").foregroundColor(MonitorUI.warning) }
            Text(stage.title).font(.system(size: MonitorAdapt.font(11), weight: .semibold)).foregroundColor(.white)
                .lineLimit(2).minimumScaleFactor(0.8)
        }
        .padding(.horizontal, 11).padding(.vertical, 6)
        .background(Capsule().fill(Color.black.opacity(0.72)))
        .overlay(Capsule().stroke(MonitorGlass.border, lineWidth: 0.7))
        .accessibilityElement(children: .combine)
        .accessibilityLabel(stage.title)
        .transition(.opacity)
    }

    /// Top readout bar, wireframe order: 焦距 · 快门 · 光圈 · ISO · WB · 设定优化校准 ·
    /// timecode · PHOTO/VIDEO · PASM. Every cell has a fixed width so changing digits never move
    /// the neighbours; the active cell turns p1 blue while its edit popup is open.
    private var topBar: some View {
        let wb: String = model.whiteBalanceTopDisplay
        let focal: String = model.focalLengthMM.map { "\($0)mm" } ?? CameraReadout.unavailable
        return GeometryReader { geo in
            let s = MonitorAdapt.scale
            let rightW: CGFloat = 168 * s
            let usable = max(240, geo.size.width - 16)
            let width = max(44, min(64 * s, (usable - rightW - 24) / 6))
            HStack(spacing: 4) {
                TopBarCell(label: "焦距", value: focal, field: nil, width: width, onTap: { _ in })
                cell(label: "快门", value: model.readings[.shutter] ?? CameraReadout.unavailable, field: .shutter, width: width)
                cell(label: "光圈", value: model.readings[.aperture] ?? CameraReadout.unavailable, field: .aperture, width: width)
                cell(label: "ISO", value: model.isoTopDisplay, field: .iso, width: width)
                cell(label: "WB", value: wb, field: .whiteBalance, width: width)
                cell(label: "设定优化校准", value: model.pictureControlDisplay, field: .picture, width: width)
                Spacer(minLength: 2)
                HStack(spacing: 6) {
                    timecode.frame(width: 84 * s, alignment: .trailing)
                    // PHOTO / VIDEO badge: large heavy letter in a filled capsule, so it reads
                    // as a mode marker and never blends into the PASM text right next to it
                    // (which can itself be a "P" for Program).
                    Text(model.videoMode ? "V" : "P")
                        .font(.system(size: 22 * s, weight: .heavy, design: .rounded))
                        .foregroundColor(.white)
                        .frame(width: 30 * s, height: 30 * s)
                        .background(Capsule().fill(model.videoMode ? MonitorGlass.red : MonitorGlass.popupBlue))
                    Text(pasmText)
                        .font(.system(size: 15 * s, weight: .semibold)).foregroundColor(.white.opacity(0.82))
                        .lineLimit(1).minimumScaleFactor(0.7)
                        .frame(width: 30 * s, alignment: .trailing)
                }
                .padding(.trailing, 2)
            }
            .padding(.horizontal, 8 * MonitorAdapt.scale).padding(.vertical, 5 * MonitorAdapt.scale)
            .frame(width: geo.size.width, alignment: .leading)
        }
        .frame(height: 46 * MonitorAdapt.scale)
        // Native iOS 26 Liquid Glass, fully transparent (`.clear`, no tint / base colour).
        .liquidGlass(cornerRadius: 14)
    }

    /// Every top-bar cell shares one computed width so labels and values render at the same size
    /// and changing digits never shift neighbouring cells.
    private func cell(label: String, value: String, field: CameraReadout, width: CGFloat) -> some View {
        TopBarCell(label: label, value: value, field: field, width: width,
                   selected: model.editingField == field) { tapped in
            guard let f = tapped else { return }
            panel = nil
            if model.editingField == f { model.closeExposure() } else { model.loadProperty(f) }
        }
    }

    /// "VIDEO / PHOTO" is drawn as plain text; the PASM dial position follows the camera.
    private var pasmText: String {
        let raw = model.readings[.program] ?? CameraReadout.unavailable
        switch raw {
        case "M", "P", "A", "S", "AUTO": return raw
        case let other where other.hasPrefix("U"): return other
        default: return CameraReadout.unavailable
        }
    }

    private var timecode: some View {
        TimelineView(.periodic(from: Date(), by: 0.2)) { context in
            let recording = model.recording == .recording
            Text(timecode(at: context.date))
                .font(.system(size: 16 * MonitorAdapt.scale, weight: .bold, design: .monospaced)).monospacedDigit()
                .foregroundColor(.white.opacity(recording ? 1 : 0.78))
                .lineLimit(1).minimumScaleFactor(0.7)
                .animation(.easeInOut(duration: 0.2), value: recording)
        }
        .accessibilityLabel("录制时间码")
    }

    private func timecode(at date: Date) -> String {
        guard model.recording == .recording, let since = model.recordingSince else { return "00:00:00:00" }
        let elapsed = max(0, date.timeIntervalSince(since))
        let whole = Int(elapsed)
        let raw = Int(model.liveFps.rounded())
        let fps = (raw >= 12 && raw <= 120) ? raw : 30
        let frames = min(fps - 1, Int((elapsed - Double(whole)) * Double(fps)))
        return String(format: "%02d:%02d:%02d:%02d", whole / 3600, (whole / 60) % 60, whole % 60, frames)
    }

    // MARK: - Bottom cyan tiles

    private var bottomTiles: some View {
        let tileH: CGFloat = MonitorAdapt.tileHeight
        let tileW: CGFloat = MonitorAdapt.tileWidth
        return HStack(alignment: .bottom, spacing: 8) {
            if model.hudShown(.waveform) || model.hudShown(.histogram) {
                VStack(spacing: 8) {
                    if model.hudShown(.waveform) { scopeTile(.waveform, "波形图").frame(width: tileW, height: tileH) }
                    if model.hudShown(.histogram) { scopeTile(.histogram, "直方图").frame(width: tileW, height: tileH) }
                }
            }
            Spacer(minLength: 4)
            if model.hudShown(.storage) { storageTile.frame(width: tileW, height: tileH) }
            Spacer(minLength: 4)
            if model.hudShown(.format) || model.hudShown(.mic) {
                VStack(spacing: 8) {
                    if model.hudShown(.format) { formatTile.frame(width: tileW, height: tileH) }
                    if model.hudShown(.mic) { micTile.frame(width: tileW, height: tileH) }
                }
            }
        }
        .animation(.easeInOut(duration: 0.16), value: model.hiddenOverlays)
    }

    private func scopeTile(_ kind: ScopeKind, _ title: String) -> some View {
        let on = kind == .waveform ? model.waveform : model.histogram
        return ZStack(alignment: .topLeading) {
            if on, let s = model.scopes, (kind == .waveform ? s.hasWaveform : s.hasHistogram) {
                ScopePlotView(snapshot: s, kind: kind)
                    .padding(4)
                    .opacity(0.9)
                    .clipShape(RoundedRectangle(cornerRadius: 9, style: .continuous))
            }
            Text(title).font(.system(size: MonitorAdapt.font(10), weight: .bold)).foregroundColor(.white.opacity(on ? 1 : 0.5))
                .padding(6)
                .background(
                    RoundedRectangle(cornerRadius: 6, style: .continuous)
                        .fill(Color.black.opacity(on ? 0.26 : 0.12))
                )
                .padding(3)
        }
        .frame(maxWidth: .infinity, maxHeight: .infinity, alignment: .topLeading)
        .liquidGlass(cornerRadius: 14)
        .contentShape(Rectangle())
        .onTapGesture {
            if on { enlarged = kind } else { cycleScope(to: kind) }
        }
        .accessibilityElement(children: .ignore)
        .accessibilityLabel("\(title)，\(on ? "已开启，点按放大" : "点按开启")")
    }

    /// Both scopes stay on together: tapping an off tile turns it on without closing the other.
    private func cycleScope(to kind: ScopeKind) {
        if kind == .waveform { model.waveform = true } else { model.histogram = true }
    }

    /// Storage tile. Photo mode shows the body's real remaining-shots count (`FreeSpaceInImages`
    /// from GetStorageInfo, else ExposureRemaining) as 「预计剩余张数」; video mode shows the real
    /// estimated remaining recording time from free bytes + the active codec/resolution/fps.
    /// Progress bar and the free/total capacity line stay at the bottom.
    private var storageTile: some View {
        let free = model.cardFreeBytes
        let total = model.cardTotalBytes
        let frac: CGFloat = {
            guard let f = free, let t = total, t > 0 else { return free != nil ? 1 : 0 }
            return CGFloat(min(1, max(0, Double(f) / Double(t))))
        }()
        let capacityLine: String
        if let f = free, let t = total, t > 0 {
            capacityLine = "剩余 \(CardStorageBadge.bytes(f)) / 总 \(CardStorageBadge.bytes(t))"
        } else if let f = free {
            capacityLine = "剩余 \(CardStorageBadge.bytes(f))"
        } else {
            capacityLine = model.connected ? "正在读取存储卡…" : "未连接相机"
        }
        let title = model.videoMode ? "预计剩余录制时间" : "预计剩余张数"
        let value: String = {
            if model.videoMode {
                return model.remainingVideoText ?? "—"
            }
            if let shots = model.remainingShots { return "\(shots) 张" }
            return "—"
        }()
        return VStack(alignment: .leading, spacing: 2) {
            Text(title).font(.system(size: MonitorAdapt.font(9.5), weight: .bold)).foregroundColor(.white)
                .lineLimit(1).minimumScaleFactor(0.75)
            Text(value).font(.system(size: MonitorAdapt.font(15), weight: .bold, design: .rounded)).monospacedDigit()
                .foregroundColor(.white).lineLimit(1).minimumScaleFactor(0.55)
            GeometryReader { geo in
                ZStack(alignment: .leading) {
                    Capsule().fill(Color.white.opacity(0.22))
                    Capsule().fill(Color.white.opacity(0.9)).frame(width: max(2, geo.size.width * frac))
                }
            }
            .frame(height: 4)
            Text(capacityLine).font(.system(size: MonitorAdapt.font(8), weight: .medium)).monospacedDigit()
                .foregroundColor(.white.opacity(0.82)).lineLimit(1).minimumScaleFactor(0.35)
        }
        .frame(maxWidth: .infinity, maxHeight: .infinity, alignment: .topLeading)
        .padding(.horizontal, 6).padding(.vertical, 5)
        .liquidGlass(cornerRadius: 14)
        .accessibilityElement(children: .ignore)
        .accessibilityLabel("\(title)，\(value)，\(capacityLine)")
    }

    /// 视频/照片格式 (PDF "/n" = newline): video → 分辨率 / 帧率 / 编码格式 / 色彩空间 on separate
    /// lines; photo → RAW / JPG 精细 on separate lines. Tap opens the format panel.
    private var formatLines: [String] {
        if model.videoMode {
            var lines: [String] = []
            let spec = model.movieSpecLabel ?? model.readings[.videoFormat] ?? CameraReadout.unavailable
            let parts = spec.split(separator: " ").map(String.init)
            if parts.count >= 2 {
                lines.append(parts[0])
                lines.append(parts.dropFirst().joined(separator: " "))
            } else {
                lines.append(spec)
            }
            lines.append(model.movieFormatLabel ?? CameraReadout.unavailable)
            lines.append(model.movieToneLabel ?? CameraReadout.unavailable)
            return lines.filter { !$0.isEmpty }
        }
        let q = model.readings[.quality] ?? CameraReadout.unavailable
        let normalized = q.replacingOccurrences(of: "JPEG", with: "JPG")
        let parts = normalized.components(separatedBy: "+").map { $0.trimmingCharacters(in: .whitespaces) }.filter { !$0.isEmpty }
        return parts.isEmpty ? [normalized] : parts
    }

    private var formatText: String {
        formatLines.joined(separator: " / ")
    }

    private var formatTile: some View {
        VStack(alignment: .leading, spacing: 0) {
            Text("视频/照片格式").font(.system(size: MonitorAdapt.font(10), weight: .bold)).foregroundColor(.white)
                .padding(.bottom, 2)
            ForEach(Array(formatLines.prefix(4).enumerated()), id: \.offset) { _, line in
                Text(line).font(.system(size: MonitorAdapt.font(8.5), weight: .medium)).monospacedDigit()
                    .foregroundColor(.white.opacity(0.82)).lineLimit(1).minimumScaleFactor(0.7)
                    .frame(height: MonitorAdapt.font(10))
            }
            Spacer(minLength: 0)
        }
        .frame(maxWidth: .infinity, maxHeight: .infinity, alignment: .topLeading)
        .padding(.horizontal, 6).padding(.vertical, 4)
        .liquidGlass(cornerRadius: 14)
        .accessibilityElement(children: .ignore)
        .accessibilityLabel("视频或照片格式 \(formatText)")
    }

    /// 麦克风信息: the body's own stereo live-view sound indicator (LiveViewObject header bytes
    /// 824–827, or 388–391 in the version-1.0 header), the same segmented meter the body draws.
    /// No phone microphone access is used: audio is mixed in the camera, not on the monitor.
    private var micTile: some View {
        let audio = model.cameraMetadata?.audio
        return VStack(alignment: .leading, spacing: 2) {
            HStack(spacing: 3) {
                Text("麦克风信息").font(.system(size: MonitorAdapt.font(10), weight: .bold)).foregroundColor(.white)
                Spacer(minLength: 0)
                Text(audio == nil ? "—" : "相机").font(.system(size: MonitorAdapt.font(7.5), weight: .semibold)).foregroundColor(.white.opacity(0.55))
            }
            if let audio {
                ForEach(0..<2, id: \.self) { i in
                    let segment = i == 0 ? audio.currentLeft : audio.currentRight
                    let peak = i == 0 ? audio.peakLeft : audio.peakRight
                    let db = NikonLiveMetadata.Audio.decibels(segment: segment)
                    HStack(spacing: 3) {
                        Text(i == 0 ? "L" : "R").font(.system(size: MonitorAdapt.font(8), weight: .semibold)).monospacedDigit()
                            .foregroundColor(.white.opacity(0.65)).frame(width: 7 * MonitorAdapt.scale, alignment: .leading)
                        GeometryReader { geo in
                            ZStack(alignment: .leading) {
                                Capsule().fill(Color.white.opacity(0.22))
                                Capsule().fill(CameraAudioMeterColour.colour(decibels: db))
                                    .frame(width: max(2, geo.size.width * CGFloat(max(0, min(1, CGFloat(segment) / CGFloat(NikonLiveMetadata.Audio.maximumSegment))))))
                                Capsule().fill(Color.white.opacity(0.92))
                                    .frame(width: 1.2)
                                    .offset(x: max(0, geo.size.width * CGFloat(peak) / CGFloat(NikonLiveMetadata.Audio.maximumSegment) - 1))
                            }
                        }
                        .frame(height: 5 * MonitorAdapt.scale)
                        Text("\(Int(db.rounded()))").font(.system(size: MonitorAdapt.font(7.5), weight: .medium)).monospacedDigit()
                            .foregroundColor(.white.opacity(0.72)).frame(width: 18 * MonitorAdapt.scale, alignment: .trailing)
                    }
                    .frame(height: 9 * MonitorAdapt.scale)
                }
            } else {
                Text(model.hasFrame ? "相机未报告音频" : "等待相机画面")
                    .font(.system(size: MonitorAdapt.font(8.5), weight: .medium)).foregroundColor(.white.opacity(0.75))
                    .lineLimit(2).minimumScaleFactor(0.7)
                Spacer(minLength: 0)
            }
        }
        .frame(maxWidth: .infinity, maxHeight: .infinity, alignment: .topLeading)
        .padding(6)
        .liquidGlass(cornerRadius: 14)
        .contentShape(Rectangle())
        .onTapGesture {
            hudSubmenu = false
            assistSubmenu = nil
            panel = .microphone
        }
        .accessibilityElement(children: .ignore)
        .accessibilityAddTraits(.isButton)
        .accessibilityHint("打开麦克风调节")
        .accessibilityLabel(audio.map { a in
            "相机麦克风信息，左声道 \(Int(a.leftLevelDB.rounded())) 分贝，右声道 \(Int(a.rightLevelDB.rounded())) 分贝"
        } ?? "相机麦克风信息，相机未报告")
    }

    // MARK: - Connection prompt / status badges

    private var connectionPrompt: some View {
        HStack(spacing: 7) {
            promptStatus
            Spacer(minLength: 6)
            promptAction
        }
        .padding(.horizontal, 9).padding(.vertical, 6)
        .background(Capsule().fill(MonitorGlass.chipSurface).overlay(Capsule().stroke(MonitorGlass.border, lineWidth: 1)))
    }

    @ViewBuilder private var promptStatus: some View {
        if model.connecting {
            ProgressView().controlSize(.small).tint(MonitorGlass.cyan)
            Text("正在连接相机…")
                .font(.system(size: MonitorAdapt.font(11), weight: .medium)).foregroundColor(.white).lineLimit(1)
        } else if model.connected {
            Circle().fill(MonitorUI.live).frame(width: 7, height: 7)
            Text(model.monitoring ? "等待相机画面…" : "\(model.cameraModel) 已连接")
                .font(.system(size: MonitorAdapt.font(11), weight: .medium)).foregroundColor(.white).lineLimit(1)
        } else if model.cameraDenied {
            Circle().fill(MonitorUI.warning).frame(width: 7, height: 7)
            Text("相机权限被拒绝").font(.system(size: MonitorAdapt.font(11), weight: .medium)).foregroundColor(MonitorUI.warning)
        } else {
            Circle().fill(MonitorUI.mutedText).frame(width: 7, height: 7)
            Text("USB 未连接 · 显示示例画面").font(.system(size: MonitorAdapt.font(11), weight: .medium)).foregroundColor(.white)
        }
    }

    @ViewBuilder private var promptAction: some View {
        if model.connecting {
            EmptyView()
        } else if model.connected {
            if !model.monitoring {
                Button("开启监看") { model.startMonitoring(remoteControl: false) }
                    .buttonStyle(PillButtonStyle(fill: MonitorGlass.cyan, border: .clear, text: Color(hex: 0x0A0F12), height: 26, size: 11, bold: true))
                    .disabled(model.busy)
            }
        } else if model.cameraDenied {
            Button("去设置") { model.openSystemSettings() }
                .buttonStyle(PillButtonStyle(fill: MonitorGlass.cyan, border: .clear, text: Color(hex: 0x0A0F12), height: 26, size: 11, bold: true))
        } else {
            Button("连接相机") { model.connectTapped() }
                .buttonStyle(PillButtonStyle(fill: MonitorGlass.cyan, border: .clear, text: Color(hex: 0x0A0F12), height: 26, size: 11, bold: true))
        }
    }

    private func stalledBadge(_ stalled: Int) -> some View {
        Text("画面停留 \(stalled) 秒").font(.system(size: MonitorAdapt.font(10), weight: .bold)).monospacedDigit()
            .foregroundColor(MonitorUI.warning)
            .padding(.horizontal, 8).padding(.vertical, 3)
            .background(Capsule().fill(MonitorGlass.chipSurface).overlay(Capsule().stroke(MonitorUI.warning, lineWidth: 1)))
    }

    private func recBadge(_ rec: String) -> some View {
        Text(rec).font(.system(size: MonitorAdapt.font(10), weight: .bold)).monospacedDigit()
            .foregroundColor(model.recording == .recording ? .white : MonitorUI.warning)
            .padding(.horizontal, 8).padding(.vertical, 3)
            .background(Capsule().fill(model.recording == .recording ? MonitorUI.red.opacity(0.85) : MonitorGlass.chipSurface)
                .overlay(Capsule().stroke(model.recording == .recording ? MonitorUI.red : MonitorUI.warning, lineWidth: 1)))
    }

    private var recordingText: String? {
        switch model.recording {
        case .startAccepted: return "待确认 REC"
        case .recording:
            let since = model.recordingSince ?? Date()
            let s = Int(Date().timeIntervalSince(since))
            return s >= 3600 ? String(format: "● REC %d:%02d:%02d", s / 3600, s / 60 % 60, s % 60)
                             : String(format: "● REC %02d:%02d", s / 60, s % 60)
        case .stopAccepted: return "待确认写卡"
        case .stopped: return "已停止"
        case .unknown: return nil
        }
    }

    // MARK: - Right rail

    /// Right rail per wireframe: 辅助监看 · 构图辅助 · 画幅参考 · 录制/拍摄 (white key at 50 %) ·
    /// 防抖 · 曝光补偿 · LUT, evenly distributed over the rail height. Every item uses the left
    /// rail's tab format (icon above a small caption).
    /// Right rail. The shutter key is centred on the **screen's** vertical middle; the layout
    /// spans the full screen height and safe-area insets only clip the ranges.
    ///
    /// Six items (icon + caption = one element) share the free space above and below the key,
    /// three per side. Everything is sized from the screen height so it always fits: the key is
    /// the iPhone Camera size (70 pt) on tall screens and shrinks, together with the item scale,
    /// on short ones — a 341 pt landscape cannot hold 70 pt + 3 × 52 pt per side.
    private struct RailMetrics {
        let keyOuter: CGFloat      // outer ring diameter
        let itemHeight: CGFloat    // icon tile + gap + caption
        let itemScale: CGFloat
        let top: CGFloat           // centre of the first upper item
        let upperStep: CGFloat     // spacing between upper item centres
        let bottom: CGFloat        // centre of the first lower item (below the key)
        let lowerStep: CGFloat
    }

    private static func railMetrics(screenHeight h: CGFloat, insetsTop: CGFloat, insetsBottom: CGFloat) -> RailMetrics {
        let margin: CGFloat = 4
        let safeTop = insetsTop + margin
        let safeBottom = h - insetsBottom - margin
        let fullItem = RailTab.mediumItemHeight        // 51.5 pt at scale 1, 77.25 pt on iPad
        let minItem = 36 * MonitorAdapt.railScale       // ≈ 0.70 scale: still a readable icon + caption
        let maxKey: CGFloat = MonitorAdapt.shutterKey   // 70 pt on iPhone, scaled on iPad
        // Each side gets three items in the space between the safe edge and the key ring. The
        // smaller side (usually the bottom, under the home indicator) decides the item height,
        // so neither side's items ever overlap each other.
        func sideSpace(key: CGFloat) -> CGFloat {
            min(h / 2 - key / 2 - margin - safeTop, safeBottom - (h / 2 + key / 2 + margin))
        }
        // Priority: keep the full 70 pt key; pay for it by shrinking the six items (down to
        // `minItem`). Only when even that is not enough does the key itself shrink.
        var key = maxKey
        var item = sideSpace(key: key) / 3
        if item < minItem {
            item = minItem
            // Solve sideSpace(key) == 3 * item for key (bottom side is the binding one).
            key = max(44 * MonitorAdapt.railScale, h - 2 * (safeBottom - h / 2 + margin) - 3 * item - 2 * margin)
            key = min(maxKey, key)
        }
        let scale = min(1, (item - 0.5) / (fullItem - 0.5))
        let upperSpan = h / 2 - key / 2 - margin - safeTop
        let lowerSpan = safeBottom - (h / 2 + key / 2 + margin)
        // Items are evenly spread in whatever space each side has (never closer than `item`).
        let upperStep = max(item, upperSpan / 3)
        let lowerStep = max(item, lowerSpan / 3)
        return RailMetrics(keyOuter: key, itemHeight: item, itemScale: scale,
                           top: safeTop + upperStep / 2, upperStep: upperStep,
                           bottom: h / 2 + key / 2 + margin + lowerStep / 2, lowerStep: lowerStep)
    }

    private func rightRail(insets: EdgeInsets, outerWidth: CGFloat) -> some View {
        GeometryReader { proxy in
            let w = MonitorAdapt.rightRailWidth
            let h = proxy.size.height                      // full screen height
            let m = Self.railMetrics(screenHeight: h, insetsTop: insets.top, insetsBottom: insets.bottom)
            ZStack {
                ForEach(Array(rightUpperSlots(m.itemScale).enumerated()), id: \.offset) { index, view in
                    view.position(x: w / 2, y: m.top + m.upperStep * CGFloat(index))
                }
                ForEach(Array(rightLowerSlots(m.itemScale).enumerated()), id: \.offset) { index, view in
                    view.position(x: w / 2, y: m.bottom + m.lowerStep * CGFloat(index))
                }
                recKey(outer: m.keyOuter).position(x: w / 2, y: h / 2)
            }
            // Taps on the right rail's empty background close an open right panel/field popup
            // (and restore the HUD) just like tapping the picture. Buttons above handle their
            // own taps first, so rail selections keep working.
            .background(
                Color.black.opacity(0.001)
                    .contentShape(Rectangle())
                    .onTapGesture { closeRightOverlay() }
            )
            .frame(width: w, height: h)
        }
        .frame(width: MonitorAdapt.rightRailWidth)
        .padding(.trailing, insets.trailing)
        .frame(width: outerWidth, alignment: .trailing)
        .background(MonitorGlass.railSurface)
        .overlay(alignment: .leading) { Rectangle().fill(MonitorGlass.border).frame(width: 1) }
    }

    private func rightUpperSlots(_ k: CGFloat) -> [AnyView] {
        [
            AnyView(rightTab("辅助监看", icon: "eye", kind: .assist, scale: k, on: model.peaking || model.zebra || model.falseColor || model.grid > 0 || model.levelEnabled || model.crosshair || model.centerDot || model.aspectGuide != .none)),
            AnyView(rightTab("闪光控制", icon: "bolt", kind: .flash, scale: k, on: model.flashOn)),
            AnyView(rightTab("对焦模式", icon: "scope", kind: .focus, scale: k, on: model.focusModeCurrent != "AF-S")),
        ]
    }

    private func rightLowerSlots(_ k: CGFloat) -> [AnyView] {
        [
            AnyView(dialTab("防抖", icon: "hand.raised", field: .vr, scale: k)),
            AnyView(dialTab("曝光补偿", icon: "plusminus.circle", field: .ev, scale: k)),
            AnyView(rightTab("LUT", icon: "cube", kind: .lut, scale: k, on: model.activeLut != nil)),
        ]
    }

    private func rightTab(_ title: String, icon: String, kind: AssistPanelKind, scale: CGFloat = 1, on: Bool) -> some View {
        RailTab(title: title, icon: icon, active: panel == kind || on, medium: true, mediumScale: scale) {
            enlarged = nil
            model.closeExposure()
            hudSubmenu = false
            assistSubmenu = nil
            panel = panel == kind ? nil : kind
        }
    }

    /// 防抖 / 曝光补偿 open the p3 / p2 value dial directly (VR mode 0xD138/0xD1F9, EV 0x5010).
    /// Tapping the highlighted item again closes the dial.
    private func dialTab(_ title: String, icon: String, field: CameraReadout, scale: CGFloat = 1) -> some View {
        RailTab(title: title, icon: icon, active: model.editingField == field, medium: true, mediumScale: scale) {
            enlarged = nil
            panel = nil
            assistSubmenu = nil
            if model.editingField == field { model.closeExposure() } else { model.loadProperty(field) }
        }
    }

    /// White circular shutter key at the rail's 50 % slot, no caption inside. Movie mode keeps
    /// the exact one-tap start/stop recording behavior (red square while recording). In photo
    /// mode every tap starts one RAW → current LUT → JPEG → Photos job; there is no long press,
    /// no burst and no monitor-frame capture. While exporting, a spinner replaces the photo icon and only that photo job blocks another exposure.
    private func recKey(outer outerDiameter: CGFloat = 70) -> some View {
        let recording = model.recording == .recording || model.recording == .startAccepted
        let video = model.videoMode
        let exporting = model.photoExportStage.active && !video
        let progress = model.photoExportStage.title
        let disabled = video
            ? (!model.connected || model.recording == .stopAccepted || model.busy)
            : (exporting || !model.connected || model.recording == .stopAccepted || model.busy)
        let outer: CGFloat = outerDiameter
        let inner: CGFloat = outer - 6
        let ring: CGFloat = max(2, 3 * outer / 70)
        let stop: CGFloat = max(16, 26 * outer / 70)
        return ZStack {
            Circle()
                .strokeBorder(Color.white, lineWidth: ring)
                .frame(width: outer, height: outer)
            Circle()
                .fill(Color.white)
                .frame(width: inner, height: inner)
            if recording {
                RoundedRectangle(cornerRadius: stop * 0.2, style: .continuous)
                    .fill(MonitorGlass.red)
                    .frame(width: stop, height: stop)
            } else if exporting {
                ProgressView().tint(MonitorUI.cyan).controlSize(.regular)
                    .accessibilityHidden(true)
            }
        }
        .frame(width: outer, height: outer)
        .contentShape(Circle())
        .opacity(disabled ? 0.45 : 1)
        .animation(.easeInOut(duration: 0.18), value: exporting)
        .onTapGesture { if !disabled { model.shutterTapped() } }
        .accessibilityElement()
        .accessibilityLabel(video ? (recording ? "停止录像" : "开始录像") : (exporting ? progress : "拍摄 RAW 照片并保存 LUT 成片"))
        .accessibilityAddTraits(.isButton)
        .accessibilityAction { if !disabled { model.shutterTapped() } }
        .onDisappear { /* no held button state to clear */ }
    }

    // MARK: - p1-style quick-menu popups

    /// Every right-rail quick menu opens the same p1-style popup: a full-height translucent column
    /// docked at the trailing edge of the preview. The LUT entry uses the p2 name-list + filmstrip.
    @ViewBuilder
    private func popupContent(_ kind: AssistPanelKind) -> some View {
        switch kind {
        case .assist:
            assistPopup
        case .composition: compositionPopup
        case .aspect: aspectPopup
        case .lut: LutPickerPopup(onClose: { panel = nil })
        case .flash: flashPopup
        case .focus: focusPopup
        case .microphone: microphonePopup
        }
    }

    /// 辅助监看: 峰值对焦 / 斑马纹 / 伪色 plus the monitor toggles (HUD, 触控, 闪光灯, 存帧/相册).
    private var assistPopup: some View {
        RightPopupPanel(title: "辅助监看", onClose: { panel = nil }) {
            PopupOptionRow(title: "HUD 监看", detail: "‹", selected: assistSubmenu == .hud) {
                assistSubmenu = assistSubmenu == .hud ? nil : .hud
            }
            PopupOptionRow(title: "构图辅助", detail: "‹", selected: assistSubmenu == .composition) {
                assistSubmenu = assistSubmenu == .composition ? nil : .composition
            }
            PopupOptionRow(title: "画幅参考", detail: "‹", selected: assistSubmenu == .aspect) {
                assistSubmenu = assistSubmenu == .aspect ? nil : .aspect
            }
            PopupOptionRow(title: "峰值对焦", detail: model.peaking ? "开" : "关", on: model.peaking) {
                model.peaking.toggle()
            }
            PopupOptionRow(title: "峰值颜色", detail: model.peakingColor.title) {
                let all = PeakingColor.allCases
                let i = all.firstIndex(of: model.peakingColor) ?? 0
                model.peakingColor = all[(i + 1) % all.count]
            }
            PopupSliderRow(title: "峰值强度", value: Double(model.peakingStrength), range: 0...100, step: 1,
                           valueText: "\(model.peakingStrength)%",
                           onChange: { model.peakingStrength = Int($0.rounded()) }, onCommit: {})
            PopupOptionRow(title: "斑马纹", detail: model.zebra ? "开" : "关", on: model.zebra) {
                model.zebra.toggle(); model.saveLutSettings()
            }
            PopupSliderRow(title: "斑马阈值", value: Double(model.zebraThreshold), range: 60...100, step: 1,
                           valueText: "\(model.zebraThreshold)%",
                           onChange: { model.zebraThreshold = Int($0.rounded()); model.zebra = true },
                           onCommit: { model.saveLutSettings() })
            PopupOptionRow(title: "斑马方向", detail: model.zebraDirection.title) {
                model.zebraDirection = model.zebraDirection == .rising ? .falling : .rising
            }
            PopupOptionRow(title: "伪色", detail: model.falseColor ? "开" : "关", on: model.falseColor) {
                model.falseColor.toggle()
            }
            PopupOptionRow(title: "触控对焦", detail: model.touchEnabled ? "开" : "关", on: model.touchEnabled) {
                model.touchEnabled.toggle()
            }
            PopupOptionRow(title: "存帧") { model.saveMonitorFrame(includeLut: true) }
            PopupOptionRow(title: "相册") { openPhotoLibrary() }
        }
    }

    /// Child card for 辅助监看: sits left of the primary panel. All three former flat popups
    /// now live here, so the right rail's two removed items are free for flash and focus.
    @ViewBuilder
    private func assistSubPanel(_ sub: AssistSubmenu) -> some View {
        switch sub {
        case .hud: hudPopup
        case .composition: compositionPopup
        case .aspect: aspectPopup
        }
    }

    private var hudPopup: some View {
        RightPopupPanel(title: "HUD 监看", onClose: { panel = nil }) {
            PopupOptionRow(title: "HUD 总开关", detail: model.hudEnabled ? "开" : "关", on: model.hudEnabled) {
                model.hudEnabled.toggle()
            }
            ForEach([MonitorModel.OverlayItem.topBar, .bottomTiles, .statusBadges, .afBrackets,
                     .splitHandle, .waveform, .histogram, .storage, .format, .mic]) { item in
                PopupOptionRow(title: item.title, detail: model.hudShown(item) ? "开" : "关",
                               on: model.hudShown(item)) {
                    model.toggleOverlay(item)
                }
                .accessibilityHint("独立显示或隐藏\(item.title)")
            }
        }
    }

    /// 构图辅助: 三分 / 四分 (mutually exclusive), 水平仪, 中心十字线, 中心点.
    private var compositionPopup: some View {
        RightPopupPanel(title: "构图辅助", onClose: { panel = nil }) {
            PopupOptionRow(title: "关闭", selected: model.grid == 0) { model.grid = 0 }
            PopupOptionRow(title: "三分", selected: model.grid == 3) { model.grid = 3 }
            PopupOptionRow(title: "四分", selected: model.grid == 4) { model.grid = 4 }
            PopupOptionRow(title: "水平仪", detail: model.levelEnabled ? "开" : "关", on: model.levelEnabled) {
                model.levelEnabled.toggle()
            }
            PopupOptionRow(title: "中心十字线", detail: model.crosshair ? "开" : "关", on: model.crosshair) {
                model.crosshair.toggle()
            }
            PopupOptionRow(title: "中心点", detail: model.centerDot ? "开" : "关", on: model.centerDot) {
                model.centerDot.toggle()
            }
        }
    }

    /// 画幅参考: vertical list of aspect-ratio guides (p1 list style).
    private var aspectPopup: some View {
        RightPopupPanel(title: "画幅参考", onClose: { panel = nil }) {
            ForEach(AspectGuide.allCases) { guide in
                PopupOptionRow(title: guide.title, selected: model.aspectGuide == guide) {
                    model.aspectGuide = guide
                }
            }
        }
    }

    /// 闪光控制: ONLY the body-reported flash mode choices. No header, caption, status line,
    /// readback note, settings explanation or reload row. The rows are the selectable FlashMode
    /// values (Off, Fill, Slow, Rear, Red-eye, Red-eye slow as advertised). While the camera has
    /// not answered, a disabled placeholder shows the transient loading state and disappears
    /// once options arrive.
    private var flashPopup: some View {
        RightPopupPanel(title: "", width: 152 * MonitorAdapt.scale, onClose: { panel = nil }) {
            if model.flashChoices.isEmpty {
                PopupOptionRow(title: model.flashSupported == false ? "—" : "…") { }.disabled(true)
            } else {
                ForEach(model.flashChoices) { choice in
                    PopupOptionRow(title: choice.label, selected: model.flashRaw == choice.raw,
                                   enabled: !model.flashBusy && model.flashSupported != false) {
                        model.setFlashMode(choice.raw)
                    }
                }
            }
        }
    }

    /// 对焦模式 and 对焦区域 as TWO parallel columns, each with only its own choices. The popup
    /// width fits both columns side by side inside one Liquid Glass card. Both lists come from
    /// the camera's writable descriptors for the active photo/movie side: AF-A / AF-C / AF-S /
    /// MF (and AF-F on movie bodies that offer it), plus Single / Wide-S / Wide-L / Wide-C1 /
    /// Wide-C2 / Dynamic / Automatic / tracking. No heading, divider, instructions or readback
    /// messages inside the card. Failed/loading states temporarily
    /// replace a column with a single unobtrusive dash so no extra phrases are shown.
    private var focusPopup: some View {
        RightPopupPanel(title: "", width: 268 * MonitorAdapt.scale, onClose: { panel = nil }) {
            HStack(alignment: .top, spacing: 4) {
                optionColumn(options: model.focusModeOptions, current: model.focusModeCurrent,
                             disabled: model.focusControlBusy || !model.connected || !model.focusControlEditable) { label in
                    model.setFocusChoice(label: label, isArea: false)
                }
                    .frame(maxWidth: .infinity)
                Rectangle().fill(Color.white.opacity(0.10)).frame(width: 1)
                    .padding(.vertical, 2)
                optionColumn(options: model.focusAreaOptions, current: model.focusAreaCurrent,
                             disabled: model.focusControlBusy || !model.connected || !model.focusControlEditable) { label in
                    model.setFocusChoice(label: label, isArea: true)
                }
                    .frame(maxWidth: .infinity)
            }
            .padding(.horizontal, 2)
        }
    }

    /// One column of plain option buttons (no labels/captions). A vertical ScrollView keeps long
    /// area lists (up to ~15) reachable while both columns scroll independently. If no camera
    /// descriptor has answered yet, the column contains just a disabled placeholder dash.
    @ViewBuilder
    private func optionColumn(options: [String], current: String?, disabled: Bool,
                              choose: @escaping (String) -> Void) -> some View {
        ScrollView(.vertical, showsIndicators: false) {
            VStack(spacing: 2) {
                if options.isEmpty {
                    PopupOptionRow(title: "…") { }.disabled(true)
                } else {
                    ForEach(options, id: \.self) { option in
                        PopupOptionRow(title: option, selected: option == current, enabled: !disabled) { choose(option) }
                    }
                }
            }
            .padding(.vertical, 2)
        }
        .frame(maxHeight: 330)
    }

    /// Microphone settings opened by tapping the 麦克风信息 HUD tile. Controls come from camera
    /// movie microphone descriptors (movMicrophone/level sensitivity/wind noise) and cycle only
    /// through advertised choices. Tapping a row commits the next supported value; no fake
    /// controls appear on bodies that do not expose these properties.
    private var microphonePopup: some View {
        RightPopupPanel(title: "麦克风", onClose: { panel = nil }) {
            if model.micControls.isEmpty {
                PopupOptionRow(title: model.micControlNotice.isEmpty ? "…" : model.micControlNotice) { }.disabled(true)
            } else {
                ForEach(model.micControls) { control in
                    let current = control.choices.first(where: { $0.raw == control.current })?.label ?? String(control.current)
                    PopupOptionRow(title: control.label, detail: current, enabled: !model.micControlBusy) {
                        let idx = control.choices.firstIndex(where: { $0.raw == control.current }) ?? -1
                        let next = control.choices[(idx + 1) % control.choices.count]
                        model.setMicControl(control.control, raw: next.raw)
                    }
                }
            }
        }
        .onAppear { if model.micControls.isEmpty { model.refreshMicControls() } }
    }

    private func openPhotoLibrary() {
        guard let url = URL(string: "photos-redirect://") else { return }
        UIApplication.shared.open(url, options: [:]) { ok in
            if !ok { DispatchQueue.main.async { model.toast = "无法打开系统相册" } }
        }
    }
}

/// Composition helpers drawn over the live picture: aspect-ratio guide frame, electronic level,
/// centre crosshair and centre dot (spec "构图辅助").
struct CompositionOverlay: View {
    let rect: CGRect
    let aspect: AspectGuide
    let level: Bool
    /// Camera virtual-horizon roll / pitch in degrees (LiveViewObject), nil when unavailable.
    var rollDegrees: Double? = nil
    var pitchDegrees: Double? = nil
    let crosshair: Bool
    let centerDot: Bool

    var body: some View {
        Canvas { ctx, _ in
            let r = rect
            guard r.width > 0, r.height > 0 else { return }
            var lines = Path()
            let stroke = Color.white.opacity(0.75)
            // Aspect guide: the largest rect with the chosen ratio inside the frame.
            if let ratio = aspect.ratio {
                var w = r.width, h = w / ratio
                if h > r.height { h = r.height; w = h * ratio }
                let box = CGRect(x: r.midX - w / 2, y: r.midY - h / 2, width: w, height: h)
                lines.addRect(box)
                ctx.stroke(lines, with: .color(stroke), lineWidth: 1.2)
                // Shade outside the guide so the framed area reads instantly.
                var shade = Path()
                shade.addRect(r)
                shade.addRect(box)
                ctx.fill(shade, with: .color(Color.black.opacity(0.42)), style: FillStyle(eoFill: true))
                lines = Path()
            }
            if crosshair {
                let len: CGFloat = min(26, r.width * 0.08)
                lines.move(to: CGPoint(x: r.midX - len, y: r.midY)); lines.addLine(to: CGPoint(x: r.midX + len, y: r.midY))
                lines.move(to: CGPoint(x: r.midX, y: r.midY - len)); lines.addLine(to: CGPoint(x: r.midX, y: r.midY + len))
            }
            if centerDot {
                lines.addEllipse(in: CGRect(x: r.midX - 2.5, y: r.midY - 2.5, width: 5, height: 5))
            }
            if level, let rollDegrees {
                // Camera virtual horizon, not the phone's accelerometer. SwiftUI/CG has y growing
                // downward, so a positive (counter-clockwise) camera roll must reduce y toward the
                // right. The former positive sin raised the right end instead, visually inverting
                // left/right tilt. Negating the screen angle fixes both the horizon slope and the
                // side to which the indicator leans. Green within ±1°; displayed sign is unchanged.
                let screenRoll = CGFloat(-rollDegrees * .pi / 180)
                let c = CGPoint(x: r.midX, y: r.midY)
                let half = min(70, r.width * 0.18)
                let dx = cos(screenRoll) * half, dy = sin(screenRoll) * half
                let colour = abs(rollDegrees) < 1.0 ? MonitorUI.live : MonitorUI.warning
                var lvl = Path()
                lvl.move(to: CGPoint(x: c.x - dx, y: c.y - dy)); lvl.addLine(to: CGPoint(x: c.x + dx, y: c.y + dy))
                ctx.stroke(lvl, with: .color(colour), lineWidth: 2)
                var gap = Path()
                gap.addEllipse(in: CGRect(x: c.x - 4, y: c.y - 4, width: 8, height: 8))
                ctx.fill(gap, with: .color(Color.black.opacity(0.35)))
                gap.addEllipse(in: CGRect(x: c.x - 2.5, y: c.y - 2.5, width: 5, height: 5))
                ctx.fill(gap, with: .color(colour))
                if let pitchDegrees {
                    let label = Text("\(String(format: "%+.0f°", rollDegrees))  ·  俯仰 \(String(format: "%+.0f°", pitchDegrees))")
                        .font(.system(size: MonitorAdapt.font(10), weight: .semibold, design: .rounded)).monospacedDigit()
                        .foregroundColor(colour)
                    // Canvas text bypasses TextRenderer, so draw a black glyph outline here too.
                    let p = CGPoint(x: c.x, y: c.y + 14)
                    var ink = label
                    ink = ink.foregroundColor(.black)
                    for t in [(-0.5, 0.0), (0.5, 0.0), (0.0, -0.5), (0.0, 0.5),
                              (-0.35, -0.35), (0.35, -0.35), (-0.35, 0.35), (0.35, 0.35)] {
                        ctx.draw(ink, at: CGPoint(x: p.x + t.0, y: p.y + t.1))
                    }
                    ctx.draw(label, at: p)
                }
            } else if level {
                let label = Text(verbatim: "相机未提供水平仪数据")
                    .font(.system(size: MonitorAdapt.font(10), weight: .semibold))
                    .foregroundColor(.white.opacity(0.78))
                let p = CGPoint(x: r.midX, y: r.midY + 14)
                let ink = label.foregroundColor(.black)
                for t in [(-0.5, 0.0), (0.5, 0.0), (0.0, -0.5), (0.0, 0.5),
                          (-0.35, -0.35), (0.35, -0.35), (-0.35, 0.35), (0.35, 0.35)] {
                    ctx.draw(ink, at: CGPoint(x: p.x + t.0, y: p.y + t.1))
                }
                ctx.draw(label, at: p)
            }
            if crosshair || centerDot { ctx.stroke(lines, with: .color(stroke), lineWidth: 1.2) }
        }
        .allowsHitTesting(false)
    }

}

/// Camera sound-indicator zone colours, matching OpenCine `MonitorAudioMeter`.
private enum CameraAudioMeterColour {
    static func colour(decibels: Double) -> Color {
        if decibels >= -6 { return Color(red: 1, green: 92 / 255, blue: 82 / 255) }
        if decibels >= -18 { return Color(red: 245 / 255, green: 208 / 255, blue: 82 / 255) }
        return Color(red: 86 / 255, green: 235 / 255, blue: 132 / 255).opacity(0.9)
    }
}
