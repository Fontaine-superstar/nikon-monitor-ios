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
    @ObservedObject var mic: MicrophoneMeter
    @Binding var page: MonitorPage
    let renderer: MonitorRenderer?
    @StateBox private var panel: AssistPanelKind? = nil
    @StateBox private var enlarged: ScopeKind? = nil
    /// Toggled by tapping the active 画面 tab again: hides the top readout bar, the bottom info
    /// tiles (波形图 / 直方图 / 存储 / 格式 / 麦克风) and the status badges for an unobstructed
    /// picture. Monitoring overlays (grid, peaking, zebra…) stay as they are.
    @StateBox private var chromeHidden = false
    @StateBox private var shutterPressed = false

    enum AssistPanelKind: String, Identifiable {
        case assist, composition, aspect, lut
        var id: String { rawValue }
        var title: String {
            switch self {
            case .assist: return "辅助监看"
            case .composition: return "构图辅助"
            case .aspect: return "画幅参考"
            case .lut: return "LUT"
            }
        }
    }

    var body: some View {
        GeometryReader { proxy in
            HStack(spacing: 0) {
                leftRail(insets: proxy.safeAreaInsets)
                ZStack {
                    MonitorUI.voidBlack
                    liveFrame
                    chrome(insets: proxy.safeAreaInsets)
                    // p1-style quick-menu popup: full-height column docked at the trailing edge of
                    // the preview (left of the right rail). Tapping the preview closes it.
                    if let kind = panel {
                        ZStack(alignment: .trailing) {
                            Color.black.opacity(0.001)
                                .contentShape(Rectangle())
                                .onTapGesture { panel = nil }
                            popupContent(kind)
                        }
                        .zIndex(20)
                        .transition(.move(edge: .trailing))
                    }
                    // p1-style top-bar edit popup (快门 / 光圈 / ISO / 白平衡 / 优化校准 / 连拍):
                    // same full-height trailing column; tap the preview to dismiss.
                    if let field = model.editingField {
                        ZStack(alignment: .trailing) {
                            Color.black.opacity(0.001)
                                .contentShape(Rectangle())
                                .onTapGesture { model.closeExposure() }
                            TopBarEditPopup(field: field)
                        }
                        .zIndex(25)
                        .transition(.move(edge: .trailing))
                    }
                }
                .frame(maxWidth: .infinity, maxHeight: .infinity)
                .clipped()
                rightRail(insets: proxy.safeAreaInsets)
            }
            .overlay {
                if let kind = enlarged {
                    EnlargedScopeView(kind: kind, snapshot: model.scopes) { enlarged = nil }
                        .padding(.top, proxy.safeAreaInsets.top).padding(.bottom, proxy.safeAreaInsets.bottom)
                        .zIndex(30)
                }
            }
        }
        // Span the full screen width. Without this the whole row is inset by the landscape notch
        // safe area on one side only, so the preview sat ~50 pt off centre (measured on the
        // simulator: 345 px left vs 195 px right of content at 3x). Both rails ignore the vertical
        // safe area themselves; here the horizontal one is released so the picture is centred
        // between them. The rails are 54 / 76 pt wide with centred icons, wider than the notch.
        .ignoresSafeArea(.container, edges: .horizontal)
        .animation(.easeInOut(duration: 0.18), value: panel)
        .animation(.easeInOut(duration: 0.18), value: model.editingField)
        .animation(.easeInOut(duration: 0.16), value: enlarged)
        .onChange(of: page) { newPage in
            panel = nil; enlarged = nil
            if newPage != .picture { model.closeExposure() }
        }
    }

    // MARK: - Left rail

    /// Left rail: 画面 / 连拍 / 媒体 / 设置 — enlarged icon-over-caption tabs evenly distributed in
    /// four equal bands. 连拍 opens the drive-mode popup (photo mode only).
    private func leftRail(insets: EdgeInsets) -> some View {
        LeftRailTabs(page: $page, driveActive: model.editingField == .release,
                     onReselect: {
            // 画面 tapped again: toggle the on-screen info (top bar + bottom tiles + badges).
            panel = nil
            enlarged = nil
            chromeHidden.toggle()
        }) {
            panel = nil
            if model.editingField == .release {
                model.closeExposure()
            } else {
                model.loadProperty(.release)
            }
        }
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
                                     focusVisible: model.hudEnabled && model.overlayShown(.afBrackets),
                                     falseColor: model.falseColor,
                                     splitVisible: splitVisible && model.overlayShown(.splitHandle), splitPos: $model.lutSplitPos,
                                     onSplitFinished: { model.saveLutSettings() })
                        CompositionOverlay(rect: rect, aspect: model.aspectGuide, level: model.levelEnabled,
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
                    .onTapGesture(count: 2) { model.zoom2x.toggle() }
                }
            }
        }
        .animation(.easeInOut(duration: 0.25), value: model.hasFrame)
    }

    private func fittedFrameRect(in size: CGSize) -> CGRect {
        guard let img = model.currentImage, img.width > 0, img.height > 0 else { return .zero }
        let s = min(size.width / CGFloat(img.width), size.height / CGFloat(img.height))
        let w = CGFloat(img.width) * s, h = CGFloat(img.height) * s
        return CGRect(x: (size.width - w) / 2, y: (size.height - h) / 2, width: w, height: h)
    }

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
        return e
    }

    // MARK: - Chrome

    private func chrome(insets: EdgeInsets) -> some View {
        // Hidden by a second tap on the 画面 tab: nothing is drawn so gestures fall through to the
        // live frame (touch focus etc.). The connection prompt stays until a frame arrives.
        // Independently of that, each of the three overlay items can be switched off for good in
        // 设置 → 辅助监看; a switched-off item is not rendered at all (not blanked in place).
        let hidden = chromeHidden && model.hasFrame
        let showTop = model.overlayShown(.topBar)
        let showTiles = model.overlayShown(.bottomTiles)
        let showBadges = model.overlayShown(.statusBadges)
        return VStack(spacing: 0) {
            if !hidden && showTop { topBar }
            if !model.hasFrame {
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
        // The root layout already sits inside the vertical safe area; adding insets.bottom again
        // doubled the gap, so the tiles hung ~48 pt above the bottom edge. Keep a 4 pt visual inset.
        .padding(.bottom, 4)
        .allowsHitTesting(!hidden)
        .animation(.easeInOut(duration: 0.18), value: chromeHidden)
    }

    /// Top readout bar, wireframe order: 焦距 · 快门 · 光圈 · ISO · WB · 设定优化校准 ·
    /// timecode · PHOTO/VIDEO · PASM. Every cell has a fixed width so changing digits never move
    /// the neighbours; the active cell turns p1 blue while its edit popup is open.
    private var topBar: some View {
        let wb: String = model.whiteBalanceTopDisplay
        let focal: String = model.focalLengthMM.map { "\($0)mm" } ?? CameraReadout.unavailable
        return GeometryReader { geo in
            let rightW: CGFloat = 168
            let usable = max(240, geo.size.width - 16)
            let width = max(44, min(64, (usable - rightW - 24) / 6))
            HStack(spacing: 4) {
                TopBarCell(label: "焦距", value: focal, field: nil, width: width, onTap: { _ in })
                cell(label: "快门", value: model.readings[.shutter] ?? CameraReadout.unavailable, field: .shutter, width: width)
                cell(label: "光圈", value: model.readings[.aperture] ?? CameraReadout.unavailable, field: .aperture, width: width)
                cell(label: "ISO", value: model.isoTopDisplay, field: .iso, width: width)
                cell(label: "WB", value: wb, field: .whiteBalance, width: width)
                cell(label: "设定优化校准", value: model.pictureControlDisplay, field: .picture, width: width)
                Spacer(minLength: 2)
                HStack(spacing: 6) {
                    timecode.frame(width: 84, alignment: .trailing)
                    // PHOTO / VIDEO badge: large heavy letter in a filled capsule, so it reads
                    // as a mode marker and never blends into the PASM text right next to it
                    // (which can itself be a "P" for Program).
                    Text(model.videoMode ? "V" : "P")
                        .font(.system(size: 22, weight: .heavy, design: .rounded))
                        .foregroundColor(.white)
                        .frame(width: 30, height: 30)
                        .background(Capsule().fill(model.videoMode ? MonitorGlass.red : MonitorGlass.popupBlue))
                    Text(pasmText)
                        .font(.system(size: 15, weight: .semibold)).foregroundColor(.white.opacity(0.82))
                        .lineLimit(1).minimumScaleFactor(0.7)
                        .frame(width: 30, alignment: .trailing)
                }
                .padding(.trailing, 2)
            }
            .padding(.horizontal, 8).padding(.vertical, 5)
            .frame(width: geo.size.width, alignment: .leading)
        }
        .frame(height: 46)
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
                .font(.system(size: 16, weight: .bold, design: .monospaced)).monospacedDigit()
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
        let tileH: CGFloat = 64
        let tileW: CGFloat = 130
        return HStack(alignment: .bottom, spacing: 8) {
            VStack(spacing: 8) {
                scopeTile(.waveform, "波形图").frame(width: tileW, height: tileH)
                scopeTile(.histogram, "直方图").frame(width: tileW, height: tileH)
            }
            Spacer(minLength: 4)
            storageTile.frame(width: tileW, height: tileH)
            Spacer(minLength: 4)
            VStack(spacing: 8) {
                formatTile.frame(width: tileW, height: tileH)
                micTile.frame(width: tileW, height: tileH)
            }
        }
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
            Text(title).font(.system(size: 10, weight: .bold)).foregroundColor(.white.opacity(on ? 1 : 0.5))
                .padding(6)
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
            Text(title).font(.system(size: 9.5, weight: .bold)).foregroundColor(.white)
                .lineLimit(1).minimumScaleFactor(0.75)
            Text(value).font(.system(size: 15, weight: .bold, design: .rounded)).monospacedDigit()
                .foregroundColor(.white).lineLimit(1).minimumScaleFactor(0.55)
            GeometryReader { geo in
                ZStack(alignment: .leading) {
                    Capsule().fill(Color.white.opacity(0.22))
                    Capsule().fill(Color.white.opacity(0.9)).frame(width: max(2, geo.size.width * frac))
                }
            }
            .frame(height: 4)
            Text(capacityLine).font(.system(size: 8, weight: .medium)).monospacedDigit()
                .foregroundColor(.white.opacity(0.82)).lineLimit(1).minimumScaleFactor(0.6)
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
            Text("视频/照片格式").font(.system(size: 10, weight: .bold)).foregroundColor(.white)
                .padding(.bottom, 2)
            ForEach(Array(formatLines.prefix(4).enumerated()), id: \.offset) { _, line in
                Text(line).font(.system(size: 8.5, weight: .medium)).monospacedDigit()
                    .foregroundColor(.white.opacity(0.82)).lineLimit(1).minimumScaleFactor(0.7)
                    .frame(height: 10)
            }
            Spacer(minLength: 0)
        }
        .frame(maxWidth: .infinity, maxHeight: .infinity, alignment: .topLeading)
        .padding(.horizontal, 6).padding(.vertical, 4)
        .liquidGlass(cornerRadius: 14)
        .accessibilityElement(children: .ignore)
        .accessibilityLabel("视频或照片格式 \(formatText)")
    }

    /// 麦克风信息: the camera body does not expose microphone levels over PTP, so the tile always
    /// reads the iPhone microphone (two channel bars + dBFS value), in photo and video mode.
    private var micTile: some View {
        let lv = mic.levels.count > 1 ? mic.levels : [-60, -60]
        return VStack(alignment: .leading, spacing: 2) {
            HStack(spacing: 3) {
                Text("麦克风信息").font(.system(size: 10, weight: .bold)).foregroundColor(.white)
                Spacer(minLength: 0)
                Text("iPhone").font(.system(size: 7.5, weight: .semibold)).foregroundColor(.white.opacity(0.55))
            }
            if !mic.active {
                Text(mic.status ?? "正在启动麦克风…")
                    .font(.system(size: 8.5, weight: .medium)).foregroundColor(.white.opacity(0.75))
                    .lineLimit(2).minimumScaleFactor(0.7)
                Spacer(minLength: 0)
            } else {
                ForEach(0..<2, id: \.self) { i in
                    HStack(spacing: 3) {
                        Text("\(i + 1)").font(.system(size: 8, weight: .semibold)).monospacedDigit()
                            .foregroundColor(.white.opacity(0.65)).frame(width: 7, alignment: .leading)
                        GeometryReader { geo in
                            ZStack(alignment: .leading) {
                                Capsule().fill(Color.white.opacity(0.22))
                                Capsule().fill(Color.white.opacity(0.9))
                                    .frame(width: max(2, geo.size.width * CGFloat(Self.micFraction(lv[i]))))
                            }
                        }
                        .frame(height: 5)
                        Text("\(Int(lv[i].rounded()))").font(.system(size: 7.5, weight: .medium)).monospacedDigit()
                            .foregroundColor(.white.opacity(0.72)).frame(width: 18, alignment: .trailing)
                    }
                    .frame(height: 9)
                }
            }
        }
        .frame(maxWidth: .infinity, maxHeight: .infinity, alignment: .topLeading)
        .padding(6)
        .liquidGlass(cornerRadius: 14)
        .accessibilityElement(children: .ignore)
        .accessibilityLabel("麦克风信息，iPhone 双声道电平 \(Int(lv[0].rounded())) 与 \(Int(lv[1].rounded())) dB")
    }

    private static func micFraction(_ db: Float) -> Float {
        min(1, max(0, (db + 45) / 48))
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
        if model.rapidActive || model.connecting {
            ProgressView().controlSize(.small).tint(MonitorGlass.cyan)
            Text(model.connecting ? "正在连接相机…" : (model.notice.isEmpty ? "保护速传" : model.notice))
                .font(.system(size: 11, weight: .medium)).foregroundColor(.white).lineLimit(1)
        } else if model.connected {
            Circle().fill(MonitorUI.live).frame(width: 7, height: 7)
            Text(model.monitoring ? "等待相机画面…" : "\(model.cameraModel) 已连接")
                .font(.system(size: 11, weight: .medium)).foregroundColor(.white).lineLimit(1)
        } else if model.cameraDenied {
            Circle().fill(MonitorUI.warning).frame(width: 7, height: 7)
            Text("相机权限被拒绝").font(.system(size: 11, weight: .medium)).foregroundColor(MonitorUI.warning)
        } else {
            Circle().fill(MonitorUI.mutedText).frame(width: 7, height: 7)
            Text("USB 未连接 · 显示示例画面").font(.system(size: 11, weight: .medium)).foregroundColor(.white)
        }
    }

    @ViewBuilder private var promptAction: some View {
        if model.rapidActive || model.connecting {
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
        Text("画面停留 \(stalled) 秒").font(.system(size: 10, weight: .bold)).monospacedDigit()
            .foregroundColor(MonitorUI.warning)
            .padding(.horizontal, 8).padding(.vertical, 3)
            .background(Capsule().fill(MonitorGlass.chipSurface).overlay(Capsule().stroke(MonitorUI.warning, lineWidth: 1)))
    }

    private func recBadge(_ rec: String) -> some View {
        Text(rec).font(.system(size: 10, weight: .bold)).monospacedDigit()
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
        let fullItem = RailTab.mediumItemHeight        // 51.5 pt at scale 1
        let minItem = 36.0                             // ≈ 0.70 scale: still a readable icon + caption
        let maxKey: CGFloat = 70                       // iPhone Camera shutter size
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
            key = max(44, h - 2 * (safeBottom - h / 2 + margin) - 3 * item - 2 * margin)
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

    private func rightRail(insets: EdgeInsets) -> some View {
        GeometryReader { proxy in
            let w = proxy.size.width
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
            .frame(width: w, height: h)
        }
        .ignoresSafeArea(.container, edges: .vertical)
        .frame(width: MonitorGlass.rightRailWidth)
        .background(MonitorGlass.railSurface.ignoresSafeArea())
        .overlay(alignment: .leading) { Rectangle().fill(MonitorGlass.border).frame(width: 1).ignoresSafeArea() }
    }

    private func rightUpperSlots(_ k: CGFloat) -> [AnyView] {
        [
            AnyView(rightTab("辅助监看", icon: "eye", kind: .assist, scale: k, on: model.peaking || model.zebra || model.falseColor)),
            AnyView(rightTab("构图辅助", icon: "square.grid.3x3", kind: .composition, scale: k,
                             on: model.grid > 0 || model.levelEnabled || model.crosshair || model.centerDot)),
            AnyView(rightTab("画幅参考", icon: "aspectratio", kind: .aspect, scale: k, on: model.aspectGuide != .none)),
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
            panel = panel == kind ? nil : kind
        }
    }

    /// 防抖 / 曝光补偿 open the p3 / p2 value dial directly (VR mode 0xD138/0xD1F9, EV 0x5010).
    /// Tapping the highlighted item again closes the dial.
    private func dialTab(_ title: String, icon: String, field: CameraReadout, scale: CGFloat = 1) -> some View {
        RailTab(title: title, icon: icon, active: model.editingField == field, medium: true, mediumScale: scale) {
            enlarged = nil
            panel = nil
            if model.editingField == field { model.closeExposure() } else { model.loadProperty(field) }
        }
    }

    /// White circular shutter key at the rail's 50 % slot, no caption inside; while recording it
    /// shows a rounded square inside the circle (photo: release; video: start / stop).
    ///
    /// Photo mode tracks the press like a body shutter: finger-down releases the first frame at
    /// once, and keeping the finger down in a continuous drive chains a burst until finger-up.
    /// Video mode is a tap that toggles recording.
    private func recKey(outer outerDiameter: CGFloat = 70) -> some View {
        let recording = model.recording == .recording || model.recording == .startAccepted
        // Photo mode keeps the key enabled during a press so a second press can stop a run in
        // flight; video and other busy states stay disabled as before.
        let video = model.videoMode || model.shutterMode != .capture
        let disabled = !model.connected || model.recording == .stopAccepted || (video && model.busy)
        let holding = model.burstHolding && !video
        // Same construction as the iPhone Camera shutter: a 70 pt thin white ring around a
        // 64 pt solid white disc; video replaces the disc with a red rounded square.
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
            }
        }
        .frame(width: outer, height: outer)
        .scaleEffect(shutterPressed || holding ? 0.92 : 1)
        .contentShape(Circle())
        .opacity(disabled ? 0.45 : 1)
        .overlay {
            // Press in flight: a thin cyan ring so the operator sees it is latched / running.
            if holding { Circle().stroke(MonitorGlass.cyan.opacity(0.9), lineWidth: 2).frame(width: outer + 4, height: outer + 4) }
        }
        .gesture(DragGesture(minimumDistance: 0)
            .onChanged { _ in
                guard !disabled, !shutterPressed else { return }
                shutterPressed = true
                // Photo: the first frame is released on finger-down. Video: act on release.
                if !video { model.shutterPressed() }
            }
            .onEnded { _ in
                shutterPressed = false
                if video {
                    if !disabled { model.shutterTapped() }
                } else {
                    model.shutterReleased()
                }
            })
        .accessibilityElement()
        .accessibilityLabel(video ? (recording ? "停止录像" : "开始录像") : (holding ? "停止当前释放" : "拍摄，按住连拍"))
        .accessibilityAddTraits(.isButton)
        .accessibilityAction { if !disabled { model.shutterTapped() } }
        .onDisappear {
            shutterPressed = false
            model.shutterReleased()
        }
    }

    // MARK: - p1-style quick-menu popups

    /// Every right-rail quick menu opens the same p1-style popup: a full-height translucent column
    /// docked at the trailing edge of the preview. The LUT entry uses the p2 name-list + filmstrip.
    @ViewBuilder
    private func popupContent(_ kind: AssistPanelKind) -> some View {
        switch kind {
        case .assist: assistPopup
        case .composition: compositionPopup
        case .aspect: aspectPopup
        case .lut: LutPickerPopup(onClose: { panel = nil })
        }
    }

    /// 辅助监看: 峰值对焦 / 斑马纹 / 伪色 plus the monitor toggles (HUD, 触控, 闪光灯, 存帧/相册).
    private var assistPopup: some View {
        RightPopupPanel(title: "辅助监看", onClose: { panel = nil }) {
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
            PopupOptionRow(title: "HUD 信息条", detail: model.hudEnabled ? "开" : "关", on: model.hudEnabled) {
                model.hudEnabled.toggle()
            }
            PopupOptionRow(title: "触控对焦", detail: model.touchEnabled ? "开" : "关", on: model.touchEnabled) {
                model.touchEnabled.toggle()
            }
            PopupOptionRow(title: "闪光灯", detail: model.flashOn ? "开" : "关", on: model.flashOn,
                           enabled: !(model.flashSupported == false || model.flashBusy || model.rapidActive)) {
                model.toggleFlash()
            }
            PopupOptionRow(title: "存帧") { model.saveMonitorFrame(includeLut: true) }
            PopupOptionRow(title: "相册") { openPhotoLibrary() }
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
            if level {
                // Roll indicator: a line across the centre; tilts with the device, green within ±1°.
                let roll = CompositionOverlay.rollRadians
                let c = CGPoint(x: r.midX, y: r.midY)
                let half = min(70, r.width * 0.18)
                let dx = cos(roll) * half, dy = sin(roll) * half
                let colour = abs(roll) < 0.01745 ? MonitorUI.live : MonitorUI.warning
                var lvl = Path()
                lvl.move(to: CGPoint(x: c.x - dx, y: c.y - dy)); lvl.addLine(to: CGPoint(x: c.x + dx, y: c.y + dy))
                ctx.stroke(lvl, with: .color(colour), lineWidth: 2)
                var gap = Path()
                gap.addEllipse(in: CGRect(x: c.x - 4, y: c.y - 4, width: 8, height: 8))
                ctx.fill(gap, with: .color(Color.black.opacity(0.6)))
            }
            if crosshair || centerDot { ctx.stroke(lines, with: .color(stroke), lineWidth: 1.2) }
        }
        .allowsHitTesting(false)
    }

    /// Device roll (radians) from the last motion sample; 0 when no motion data is available.
    static var rollRadians: CGFloat = 0
}
