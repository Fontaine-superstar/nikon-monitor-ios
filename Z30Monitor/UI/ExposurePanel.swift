import SwiftUI

/// p1-style top-bar edit popup: a full-height translucent column docked at the trailing edge of the
/// preview (same placement as the right-rail popups). Tapping a top-bar cell (快门 / 光圈 / ISO /
/// 白平衡 / 设定优化校准) or the left-rail 连拍 tab opens it, and the active cell turns p1 blue.
///
/// Layout:
/// - left column = p1 value ruler (`ExposureDial`): white tick labels, the current value in large
///   white type with a blue pointer line + arrow, drag vertically to scrub, release to apply;
/// - footer = status line + help text (lock reason, write result…);
/// - white balance adds a second column with the Kelvin slider and the 13 × 13 tint pad (p3);
///   both apply automatically on release — there is no confirm button.
struct TopBarEditPopup: View {
    @EnvironmentObject var model: MonitorModel
    let field: CameraReadout

    private var isWB: Bool { field == .whiteBalance }
    private var hasDriveExtras: Bool { field == .release && !model.driveExtras.isEmpty }
    private var popupWidth: CGFloat {
        let s = MonitorAdapt.scale
        return (isWB ? 350 : (hasDriveExtras ? 338 : 170)) * s
    }

    /// Column caption above the dial (the drive popup labels its two columns).
    private var columnTitle: String? {
        field == .release && hasDriveExtras ? "释放模式" : nil
    }

    var body: some View {
        HStack(spacing: 0) {
            VStack(spacing: 0) {
                if let columnTitle {
                    Text(columnTitle)
                        .font(.system(size: MonitorAdapt.font(10.5), weight: .semibold))
                        .foregroundColor(.white.opacity(0.72))
                        .frame(height: 20 * MonitorAdapt.scale)
                        .padding(.top, 6 * MonitorAdapt.scale)
                }
                dialArea
                    .frame(maxWidth: .infinity, maxHeight: .infinity)
                statusFooter
            }
            .frame(width: (isWB ? 150 : 170) * MonitorAdapt.scale)
            if isWB {
                Rectangle().fill(Color.white.opacity(0.10)).frame(width: 1)
                WhiteBalanceTuningView()
                    .frame(width: 176 * MonitorAdapt.scale)
                    .padding(.horizontal, 9)
                    .padding(.vertical, 8)
            } else if hasDriveExtras {
                Rectangle().fill(Color.white.opacity(0.10)).frame(width: 1)
                VStack(spacing: 0) {
                    ForEach(model.driveExtras) { extra in
                        DriveExtraDial(extra: extra)
                            .frame(maxHeight: .infinity)
                    }
                }
                .frame(width: 156 * MonitorAdapt.scale)
                .padding(.horizontal, 4)
                .padding(.vertical, 6)
            }
        }
        .frame(width: popupWidth, alignment: .leading)
        .frame(maxHeight: .infinity)
        // The same floating Liquid Glass card as 画幅参考: rounded corners, real native
        // material, no edge-to-edge docked strip and no painted dark backdrop.
        .liquidGlass(cornerRadius: 22)
        .shadow(color: .black.opacity(0.22), radius: 14, y: 4)
        .clipShape(RoundedRectangle(cornerRadius: 22, style: .continuous))
        .environment(\.colorScheme, .dark)
        .accessibilityAddTraits(.isModal)
        .onTapGesture { }
    }

    @ViewBuilder private var dialArea: some View {
        if model.exposureOptions.isEmpty && !model.exposureEditable {
            unavailable
        } else {
            ExposureDial(options: model.exposureOptions, selected: $model.exposureSelected,
                         enabled: model.exposureEditable && !model.busy) { index in
                if model.connected { model.writeSelected(index) } else { model.standbySelect(index) }
            }
            // Fresh dial state for a different field. Without this, a long option list left
            // `position` at a high index when the next field (防抖 has two entries) reused the
            // same view identity, which made the ruler render out of range before onChange reset.
            .id(model.editingField)
        }
    }

    private var isBusyReading: Bool {
        model.busy || model.exposureStatus.hasPrefix("正在") || model.exposureStatus == "等待机身回读"
    }

    private var unavailable: some View {
        VStack(spacing: 8) {
            Image(systemName: isBusyReading ? "hourglass" : "lock.slash")
                .font(.system(size: MonitorAdapt.font(22), weight: .semibold))
                .foregroundColor(.white.opacity(0.86))
            Text(isBusyReading ? "正在读取…" : "不可用")
                .font(.system(size: MonitorAdapt.font(15), weight: .semibold))
                .foregroundColor(.white.opacity(0.9))
        }
        .frame(maxWidth: .infinity, maxHeight: .infinity)
    }

    @ViewBuilder private var statusFooter: some View {
        let status = model.exposureStatus
        let help = model.exposureHelp
        if !status.isEmpty || !help.isEmpty {
            VStack(spacing: 1) {
                if !status.isEmpty {
                    Text(status)
                        .font(.system(size: MonitorAdapt.font(10.5), weight: .semibold))
                        .foregroundColor(status == "不可用" ? Color.white.opacity(0.86) : MonitorGlass.popupBlue)
                        .lineLimit(1).minimumScaleFactor(0.7)
                }
                if !help.isEmpty {
                    Text(help)
                        .font(.system(size: MonitorAdapt.font(9)))
                        .foregroundColor(.white.opacity(0.62))
                        .multilineTextAlignment(.center)
                        .lineLimit(isWB ? 2 : 3)
                        .minimumScaleFactor(0.75)
                        .fixedSize(horizontal: false, vertical: true)
                }
            }
            .padding(.horizontal, 8)
            .padding(.top, 2)
            .padding(.bottom, 8)
            .frame(maxWidth: .infinity)
        }
    }
}

/// Second-column dial in the drive popup: 速度设置 read from the body's continuous-drive
/// property. Dragging / releasing commits immediately, like the other p1 dials. 连拍张数 is no
/// longer offered: a held shutter runs until the finger lifts.
struct DriveExtraDial: View {
    @EnvironmentObject var model: MonitorModel
    let extra: MonitorModel.DriveExtra

    var body: some View {
        VStack(spacing: 0) {
            Text(extra.title)
                .font(.system(size: MonitorAdapt.font(10.5), weight: .semibold))
                .foregroundColor(.white.opacity(0.72))
                .frame(height: 20 * MonitorAdapt.scale)
            ExposureDial(options: extra.labels,
                         selected: Binding(get: { extra.selected }, set: { _ in }),
                         enabled: !model.busy) { index in
                model.writeDriveExtra(extra.code, index: index)
            }
            .id(extra.code)
        }
    }
}

/// p1-style vertical value ruler: white tick labels along the right edge, the current value in large
/// white bold with a blue pointer line + arrow at the centre, translucent ticks between them.
/// Drag vertically to scrub; a tap jumps by whole steps relative to the centre; release commits.
struct ExposureDial: View {
    let options: [String]
    @Binding var selected: Int
    let enabled: Bool
    let onCommit: (Int) -> Void

    @StateBox private var dragStartY: CGFloat? = nil
    @StateBox private var dragStartPosition: Double? = nil
    @StateBox private var position: Double = 0
    @StateBox private var confirmed: Int = -1
    private var pitch: CGFloat { 30 * MonitorAdapt.scale }

    var body: some View {
        GeometryReader { proxy in
            let w = proxy.size.width
            let h = proxy.size.height
            let center = h / 2
            let markEnd = w - 12
            let labelEnd = markEnd - 22
            ZStack {
                if !options.isEmpty {
                    Canvas { ctx, size in
                        let first = max(0, Int(floor(position - size.height / 2 / pitch)))
                        let last = min(options.count - 1, Int(ceil(position + size.height / 2 / pitch)))
                        if first <= last {
                            for i in first...last where i != candidate {
                                let y = size.height / 2 + CGFloat(i) * pitch - position * pitch
                                guard y > -8, y < size.height + 8 else { continue }
                                let distance = abs(y - size.height / 2) / max(size.height / 2, 1)
                                let alpha = max(0.16, 0.62 * (1 - distance * 0.75))
                                let major = i % 3 == 0
                                var p = Path()
                                p.move(to: CGPoint(x: markEnd - (major ? 14 : 8), y: y))
                                p.addLine(to: CGPoint(x: markEnd, y: y))
                                ctx.stroke(p, with: .color(Color.white.opacity(alpha)),
                                           style: StrokeStyle(lineWidth: major ? 1.4 : 1, lineCap: .round))
                            }
                        }
                        // Blue centre needle + arrow pointing at the ruler (p1 "3880K ──►").
                        var n = Path()
                        n.move(to: CGPoint(x: markEnd - 20, y: center))
                        n.addLine(to: CGPoint(x: markEnd, y: center))
                        ctx.stroke(n, with: .color(MonitorGlass.popupBlue),
                                   style: StrokeStyle(lineWidth: 2.2, lineCap: .round))
                        var tri = Path()
                        tri.move(to: CGPoint(x: markEnd + 1, y: center))
                        tri.addLine(to: CGPoint(x: markEnd + 7, y: center - 3.8))
                        tri.addLine(to: CGPoint(x: markEnd + 7, y: center + 3.8))
                        tri.closeSubpath()
                        ctx.fill(tri, with: .color(MonitorGlass.popupBlue))
                    }
                    ForEach(0..<options.count, id: \.self) { i in
                        let y = center + CGFloat(i) * pitch - position * pitch
                        if y > -pitch * 1.5, y < h + pitch * 1.5 {
                            Text(options[i])
                                .font(.system(size: MonitorAdapt.font(i == candidate ? 21 : 11.5), weight: i == candidate ? .bold : .regular))
                                .foregroundColor(i == candidate ? .white : Color.white.opacity(0.58))
                                .monospacedDigit().lineLimit(1).minimumScaleFactor(0.5)
                                .frame(width: labelEnd, alignment: .trailing)
                                .position(x: labelEnd / 2, y: y)
                        }
                    }
                    .frame(width: w, height: h)
                    .clipped()
                }
            }
            .frame(width: w, height: h)
            // Labels and ticks fade smoothly into the top / bottom edges instead of clipping.
            .mask(VerticalFadeMask(top: 34, bottom: 34))
            .contentShape(Rectangle())
            .gesture(DragGesture(minimumDistance: 0)
                .onChanged { v in
                    guard enabled, !options.isEmpty else { return }
                    if dragStartY == nil {
                        dragStartY = v.startLocation.y; dragStartPosition = position
                    }
                    let dy = (v.startLocation.y - v.location.y) / pitch
                    position = clamp((dragStartPosition ?? 0) + Double(dy))
                }
                .onEnded { v in
                    guard enabled, !options.isEmpty else { return }
                    let dragged = abs(v.startLocation.y - v.location.y) >= 4
                    dragStartY = nil; dragStartPosition = nil
                    if !dragged { position = clamp(Double(candidate) + Double((v.location.y - h / 2) / pitch).rounded()) }
                    selected = candidate
                    if candidate != confirmed { confirmed = candidate; onCommit(candidate) }
                })
            .onAppear { position = Double(max(0, selected)); confirmed = selected }
            .onChange(of: selected) { newValue in
                if dragStartY == nil { position = Double(max(0, newValue)); confirmed = newValue }
            }
            .onChange(of: options.count) { _ in
                // New field loaded: snap to the camera's current value.
                position = Double(max(0, selected)); confirmed = selected
            }
            .accessibilityElement(children: .ignore)
            .accessibilityLabel("\(options.isEmpty ? "" : options[candidate])")
            .accessibilityValue(options.isEmpty ? "" : options[candidate])
            .accessibilityAdjustableAction { direction in
                guard enabled, !options.isEmpty else { return }
                let next = clamp(Double(candidate + (direction == .increment ? 1 : -1)))
                position = next; selected = Int(next); confirmed = Int(next); onCommit(Int(next))
            }
        }
    }

    /// Always within `options`. SwiftUI evaluates the body after `options` was replaced but
    /// before `onChange(of: selected)` resets `position`, so an unclamped candidate (or the
    /// accessibility label below) indexed past the new, shorter list and could crash when
    /// opening 防抖 / switching fields. Clamp for display as well as for gestures.
    private var candidate: Int {
        guard !options.isEmpty else { return 0 }
        return min(max(Int(position.rounded()), 0), options.count - 1)
    }
    private func clamp(_ v: Double) -> Double { max(0, min(Double(max(0, options.count - 1)), v)) }
}

/// White-balance extras shown inside the p1 popup while 白平衡 is being edited:
/// - 色温 K slider (range / step from the body descriptor) — writing also switches the WB mode
///   to "Choose colour temperature" (0x8012) first, since the body only accepts a K value there;
/// - 偏移: a graphical 13 × 13 tint pad in the style of the camera's own fine-tune screen
///   (p3) — x = amber (A, right) ↔ blue (B, left), y = green (G, top) ↔ magenta (M, bottom),
///   centre cell = neutral, the selected cell framed by a white cursor box, and crosshair lines
///   through the neutral centre. Values are written to the body's per-mode fine-tune property
///   using OpenCine's `WhiteBalanceTint` encoding (UInt16 `row·100 + column·2`, 612 = Neutral).
/// Every change is written to the body automatically as soon as the slider / pad is released
/// (no confirm button): the colour temperature first (it also switches the WB mode), then the
/// offset when the pad moved. The pad resets to the values read back from the body after a
/// confirmed write (`wbWriteRevision`), and incoming polls never overwrite unsaved edits.
struct WhiteBalanceTuningView: View {
    @EnvironmentObject var model: MonitorModel
    @StateBox private var kelvin: Double = 5560
    @StateBox private var ab: Double = 0
    @StateBox private var gm: Double = 0
    @StateBox private var baseKelvin: Double = 5560
    @StateBox private var baseAB: Double = 0
    @StateBox private var baseGM: Double = 0

    private let accent = MonitorGlass.popupBlue

    var body: some View {
        VStack(spacing: 6) {
            HStack(spacing: 6) {
                Text("色温").font(.system(size: MonitorAdapt.font(11), weight: .semibold))
                    .foregroundColor(.white.opacity(0.7)).frame(width: 32 * MonitorAdapt.scale, alignment: .leading)
                if model.wbKelvinWritable {
                    Slider(value: $kelvin, in: kelvinRange, step: kelvinStep) { editing in
                        if !editing { autoApplyKelvin() }
                    }
                    .tint(accent)
                    .disabled(model.busy)
                    Text("\(Int(kelvin.rounded()))K")
                        .font(.system(size: MonitorAdapt.font(12), weight: .bold)).monospacedDigit()
                        .foregroundColor(kelvinDirty ? accent : .white)
                        .frame(width: 48 * MonitorAdapt.scale, alignment: .trailing)
                } else {
                    Text("当前白平衡未提供可写色温").font(.system(size: MonitorAdapt.font(10.5)))
                        .foregroundColor(.white.opacity(0.6))
                    Spacer(minLength: 0)
                }
            }
            .frame(height: 26 * MonitorAdapt.scale)

            if model.wbTuneAvailable {
                WhiteBalanceTintPad(ab: $ab, gm: $gm, enabled: !model.busy, onCommit: { autoApplyTint() })
                    .frame(maxWidth: 166 * MonitorAdapt.scale)
                    .frame(height: 172 * MonitorAdapt.scale)
                HStack(spacing: 5) {
                    Text("偏移").font(.system(size: MonitorAdapt.font(11), weight: .semibold))
                        .foregroundColor(.white.opacity(0.7))
                    Text(WhiteBalanceTint.label(amberBlueCell: Int(ab.rounded()), greenMagentaCell: Int(gm.rounded())))
                        .font(.system(size: MonitorAdapt.font(11.5), weight: .bold)).monospacedDigit()
                        .foregroundColor(tuneDirty ? accent : .white)
                    Spacer(minLength: 0)
                }
                .frame(height: 18 * MonitorAdapt.scale)
                Text("点按 / 拖动网格选择偏移")
                    .font(.system(size: MonitorAdapt.font(9))).foregroundColor(.white.opacity(0.48))
                    .frame(maxWidth: .infinity, alignment: .leading)
            } else {
                HStack(spacing: 6) {
                    Text("偏移").font(.system(size: MonitorAdapt.font(11), weight: .semibold))
                        .foregroundColor(.white.opacity(0.7)).frame(width: 32 * MonitorAdapt.scale, alignment: .leading)
                    Text("当前白平衡模式不支持偏移微调").font(.system(size: MonitorAdapt.font(10.5)))
                        .foregroundColor(.white.opacity(0.6))
                    Spacer(minLength: 0)
                }
                .frame(height: 24 * MonitorAdapt.scale)
            }

            Spacer(minLength: 0)
            Text(confirmHint)
                .font(.system(size: MonitorAdapt.font(9)))
                .foregroundColor(dirty ? accent : Color.white.opacity(0.5))
                .multilineTextAlignment(.center)
                .lineLimit(2).minimumScaleFactor(0.75)
                .fixedSize(horizontal: false, vertical: true)
                .frame(maxWidth: .infinity)
                .padding(.bottom, 8)
        }
        .onAppear { syncFromModel(force: true) }
        .onChange(of: model.wbKelvin) { _ in syncFromModel() }
        .onChange(of: model.wbTuneValue) { _ in syncFromModel() }
        .onChange(of: model.wbWriteRevision) { _ in syncFromModel(force: true) }
        .onChange(of: model.exposureSelected) { _ in syncFromModel(force: true) }
        .animation(.easeInOut(duration: 0.16), value: model.wbTuneAvailable)
        .animation(.easeInOut(duration: 0.16), value: model.wbKelvinWritable)
    }

    private var kelvinRange: ClosedRange<Double> {
        let lo = Double(max(1000, model.wbKelvinMin))
        let hi = Double(max(model.wbKelvinMin + 1, model.wbKelvinMax))
        return lo...hi
    }

    private var kelvinStep: Double {
        let span = kelvinRange.upperBound - kelvinRange.lowerBound
        let step = Double(max(1, model.wbKelvinStep))
        return max(1, min(step, span))
    }

    private var kelvinDirty: Bool {
        model.wbKelvinWritable && abs(kelvin - baseKelvin) >= 0.5
    }

    private var tuneDirty: Bool {
        model.wbTuneAvailable && (abs(ab - baseAB) >= 0.5 || abs(gm - baseGM) >= 0.5)
    }

    private var dirty: Bool { kelvinDirty || tuneDirty }

    private var confirmHint: String {
        if model.busy { return "正在写入机身…" }
        if dirty { return "松手后自动写入机身" }
        return "调整后自动写入机身（色温会自动切到「色温」白平衡）"
    }

    /// Auto-apply on slider release: writes only the colour temperature.
    private func autoApplyKelvin() {
        guard model.connected, !model.busy, kelvinDirty else { return }
        model.applyWhiteBalanceEdits(kelvin: Int(kelvin.rounded()), ab: nil, gm: nil)
    }

    /// Auto-apply on tint pad release / tap: writes only the A–B / G–M offset for the current mode.
    private func autoApplyTint() {
        guard model.connected, !model.busy, tuneDirty else { return }
        model.applyWhiteBalanceEdits(kelvin: nil, ab: Int(ab.rounded()), gm: Int(gm.rounded()))
    }

    /// Pulls the values the body currently reports. Pending positions are replaced only when
    /// they held no unsaved edits (or when forced: appear / confirmed write / mode switch).
    private func syncFromModel(force: Bool = false) {
        let wasDirty = dirty
        let k = Double(model.wbKelvin ?? 5560)
        let newKelvin = min(kelvinRange.upperBound, max(kelvinRange.lowerBound, k))
        let raw = model.wbTuneValue.map { UInt16(clamping: $0) } ?? WhiteBalanceTint.neutralPropertyValue
        let cells = WhiteBalanceTint.cells(fromPropertyValue: raw) ?? (amberBlue: 0, greenMagenta: 0)
        let newAB = Double(cells.amberBlue)
        let newGM = Double(cells.greenMagenta)
        baseKelvin = newKelvin
        baseAB = newAB
        baseGM = newGM
        if force || !wasDirty {
            kelvin = newKelvin
            ab = newAB
            gm = newGM
        }
    }
}

/// Graphical white-balance tint pad in the style of the camera's own fine-tune screen (p3):
/// a 13 × 13 lattice of tinted rounded cells centred on neutral, with crosshair lines, axis
/// letters (G top / M bottom / B left / A right) and a white cursor frame around the current
/// cell. Tap or drag anywhere to move the cursor; a cell is selected as soon as the finger
/// enters its square (edges clamp to the outer row / column so ±6 stays easy to reach).
struct WhiteBalanceTintPad: View {
    @Binding var ab: Double
    @Binding var gm: Double
    let enabled: Bool
    var onCommit: () -> Void = {}

    private static let gridCount = 13

    var body: some View {
        GeometryReader { proxy in
            let margin: CGFloat = 13
            let side = max(30, min(proxy.size.width, proxy.size.height) - margin * 2)
            let cell = side / CGFloat(Self.gridCount)
            let ox = (proxy.size.width - side) / 2
            let oy = (proxy.size.height - side) / 2
            let abCell = Int(ab.rounded())
            let gmCell = Int(gm.rounded())
            let cx = ox + side / 2
            let cy = oy + side / 2
            ZStack {
                Canvas { ctx, _ in
                    // Crosshair through the neutral centre, as on the camera screen.
                    var axis = Path()
                    axis.move(to: CGPoint(x: ox, y: cy)); axis.addLine(to: CGPoint(x: ox + side, y: cy))
                    axis.move(to: CGPoint(x: cx, y: oy)); axis.addLine(to: CGPoint(x: cx, y: oy + side))
                    ctx.stroke(axis, with: .color(Color.white.opacity(0.16)), lineWidth: 1)
                    for row in 0..<Self.gridCount {
                        for col in 0..<Self.gridCount {
                            let a = col - 6, g = 6 - row
                            let inset = cell * 0.2
                            let rect = CGRect(x: ox + CGFloat(col) * cell + inset,
                                              y: oy + CGFloat(row) * cell + inset,
                                              width: cell - inset * 2, height: cell - inset * 2)
                            let shape = Path(roundedRect: rect, cornerRadius: cell * 0.2)
                            ctx.fill(shape, with: .color(Self.tint(ab: a, gm: g).opacity(enabled ? 1 : 0.5)))
                            let selected = a == abCell && g == gmCell
                            if a == 0 && g == 0 && !selected {
                                ctx.stroke(shape, with: .color(Color.white.opacity(0.55)), lineWidth: 1)
                            }
                            if selected {
                                let cursor = CGRect(x: ox + CGFloat(col) * cell + 1,
                                                    y: oy + CGFloat(row) * cell + 1,
                                                    width: cell - 2, height: cell - 2)
                                ctx.stroke(Path(roundedRect: cursor, cornerRadius: cell * 0.28),
                                           with: .color(Color.white), lineWidth: 1.8)
                            }
                        }
                    }
                }
                .frame(width: proxy.size.width, height: proxy.size.height)
                Text("G").font(.system(size: MonitorAdapt.font(9), weight: .bold)).foregroundColor(Self.greenTint)
                    .position(x: cx, y: max(6, oy - margin * 0.62))
                Text("M").font(.system(size: MonitorAdapt.font(9), weight: .bold)).foregroundColor(Self.magentaTint)
                    .position(x: cx, y: min(proxy.size.height - 6, oy + side + margin * 0.62))
                Text("B").font(.system(size: MonitorAdapt.font(9), weight: .bold)).foregroundColor(Self.blueTint)
                    .position(x: max(6, ox - margin * 0.62), y: cy)
                Text("A").font(.system(size: MonitorAdapt.font(9), weight: .bold)).foregroundColor(Self.amberTint)
                    .position(x: min(proxy.size.width - 6, ox + side + margin * 0.62), y: cy)
            }
            .contentShape(Rectangle())
            .gesture(
                DragGesture(minimumDistance: 0)
                    .onChanged { value in
                        guard enabled else { return }
                        let col = Int(((value.location.x - ox) / cell).rounded(.down))
                        let row = Int(((value.location.y - oy) / cell).rounded(.down))
                        let newAB = Double(max(0, min(Self.gridCount - 1, col)) - 6)
                        let newGM = Double(6 - max(0, min(Self.gridCount - 1, row)))
                        if newAB != ab { ab = newAB }
                        if newGM != gm { gm = newGM }
                    }
                    .onEnded { _ in
                        guard enabled else { return }
                        onCommit()
                    }
            )
        }
        .background(RoundedRectangle(cornerRadius: 12).fill(Color.black.opacity(0.32))
            .overlay(RoundedRectangle(cornerRadius: 12).stroke(Color.white.opacity(0.14), lineWidth: 1)))
        .opacity(enabled ? 1 : 0.6)
        .accessibilityElement(children: .ignore)
        .accessibilityLabel("白平衡偏移网格")
        .accessibilityValue(WhiteBalanceTint.label(amberBlueCell: Int(ab.rounded()), greenMagentaCell: Int(gm.rounded())))
    }

    private static let amberTint = Color(red: 1.0, green: 0.72, blue: 0.30)
    private static let blueTint = Color(red: 0.36, green: 0.56, blue: 0.98)
    private static let greenTint = Color(red: 0.38, green: 0.88, blue: 0.52)
    private static let magentaTint = Color(red: 0.92, green: 0.42, blue: 0.88)

    /// Cell colour: neutral grey at the centre, hue pushed toward blue / amber horizontally and
    /// toward green / magenta vertically (the further from centre, the stronger the tint).
    private static func tint(ab: Int, gm: Int) -> Color {
        var r = 0.55, g = 0.55, b = 0.55
        let h = Double(ab) / 6.0
        if abs(h) > 0.001 {
            let t: (Double, Double, Double) = h > 0 ? (1.0, 0.70, 0.24) : (0.28, 0.48, 0.95)
            let w = abs(h)
            r = r * (1 - w) + t.0 * w; g = g * (1 - w) + t.1 * w; b = b * (1 - w) + t.2 * w
        }
        let v = Double(gm) / 6.0
        if abs(v) > 0.001 {
            let t: (Double, Double, Double) = v > 0 ? (0.32, 0.86, 0.46) : (0.90, 0.36, 0.86)
            let w = abs(v)
            r = r * (1 - w) + t.0 * w; g = g * (1 - w) + t.1 * w; b = b * (1 - w) + t.2 * w
        }
        return Color(red: r, green: g, blue: b)
    }
}
