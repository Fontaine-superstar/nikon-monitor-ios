import SwiftUI
import MetalKit

/// SwiftUI host for the Metal-rendered live frame (MonitorView.java). The compute pass applies
/// LUT / zebra / peaking / false-colour; SwiftUI overlays draw grid, AF brackets, scopes and split.
///
/// Frames reach the renderer directly from `MonitorModel.applyFrame` (already-decoded pixels), not
/// through `updateUIView`: a SwiftUI body pass is not a frame clock, and rasterising the CGImage
/// again on the main thread cost a full-frame copy per live frame.
struct MonitorMetalView: UIViewRepresentable {
    let renderer: MonitorRenderer
    let effects: MonitorRenderer.Effects

    func makeUIView(context: Context) -> MTKView {
        let view = MTKView(frame: .zero, device: MonitorRenderer.device)
        view.colorPixelFormat = .bgra8Unorm
        view.isPaused = false
        view.enableSetNeedsDisplay = false
        view.framebufferOnly = false
        view.backgroundColor = UIColor(MonitorUI.voidBlack)
        view.delegate = renderer
        // Match the display: a 60 fps live feed presents every fresh frame on the next refresh.
        view.preferredFramesPerSecond = 60
        return view
    }

    func updateUIView(_ view: MTKView, context: Context) {
        renderer.effects = effects
    }

    func makeCoordinator() -> Coordinator { Coordinator() }

    final class Coordinator {}
}

/// Camera HUD strip (CameraHud.java): pill row of non-empty readings, gold/white spanned text.
struct CameraHudView: View {
    let readings: [CameraReadout: String]
    let movie: Bool
    private static let fields: [CameraReadout] = [.size, .quality, .afArea, .focus, .crop, .battery, .remaining]

    var body: some View {
        let cells: [(String, String, Color)] = Self.fields.compactMap { field in
            var f = field
            if f == .quality, movie { f = .videoFormat }
            var name = f.label
            var value = readings[f] ?? CameraReadout.unavailable
            if f == .iso, readings[.autoIso] == "开" { name = "自动 ISO" }
            var color = MonitorUI.text
            if f == .remaining {
                let card = readings[.card] ?? ""
                let warning = !card.isEmpty && card != CameraReadout.unavailable
                if movie || warning { name = CameraReadout.card.label; value = warning ? card : CameraReadout.unavailable }
                if warning { color = MonitorUI.warning }
            } else if f == .battery, value.hasSuffix("%"), let pct = Int(value.dropLast()) {
                if pct <= 15 { color = MonitorUI.red } else if pct <= 25 { color = MonitorUI.warning }
            }
            let hidden = value.isEmpty || value == CameraReadout.unavailable
            return hidden ? nil : (name, value, color)
        }
        if cells.isEmpty { return AnyView(EmptyView()) }
        return AnyView(
            ScrollView(.horizontal, showsIndicators: false) {
                HStack(spacing: 0) {
                    ForEach(Array(cells.enumerated()), id: \.offset) { _, cell in
                        HStack(spacing: 4) {
                            Text(cell.0).foregroundColor(MonitorUI.secondaryText)
                            Text(cell.1).foregroundColor(cell.2).fontWeight(.bold)
                        }
                        .font(.system(size: 11)).monospacedDigit()
                        .padding(.horizontal, 8).frame(height: 28)
                    }
                }
                .padding(.horizontal, 6)
                .background(RoundedRectangle(cornerRadius: 11).fill(MonitorUI.glass).overlay(
                    RoundedRectangle(cornerRadius: 11).stroke(MonitorUI.borderSubtle, lineWidth: 1)))
                .padding(.horizontal, 8).padding(.vertical, 3)
            }
        )
    }
}

/// Cinema AF reticle, grid, split handle, scopes and false-colour scale drawn over the frame.
struct FrameOverlay: View {
    let geometry: LiveFrame.Focus?
    let image: CGImage?
    let grid: Int
    let mirror: Bool
    let focusVisible: Bool
    let falseColor: Bool
    let splitVisible: Bool
    @Binding var splitPos: Float
    /// False while a right-side menu is open: HUD annotations (AF bracket / split handle /
    /// false-colour legend) hide, while composition guides (grid / aspect / horizon) remain.
    var hudVisible: Bool = true
    /// iPad: match the renderer's aspect-fill preview (frame scaled to fill, edges cropped) so
    /// the grid, AF brackets, split handle and false-colour scale line up with what is shown.
    var aspectFill: Bool = false
    let onSplitFinished: () -> Void

    private static let falseColors: [Color] = [Color(hex: 0x752BC7), Color(hex: 0x297DDB), Color(hex: 0x30C270),
                                               Color(hex: 0xA6A6A6), Color(hex: 0xFFC41C), Color(hex: 0xFA3B3B)]
    private static let falseLevels = ["0–10", "10–40", "40–55", "55–75", "75–95", "95–100"]

    var body: some View {
        GeometryReader { proxy in
            let rect = fittedRect(in: proxy.size)
            // In aspect-fill the frame rect is larger than the view: clip overlays to the view
            // (the preview column clips the picture) and use the VISIBLE frame area for HUD
            // elements (split handle, false-colour scale, grid) so they never slide out of view.
            let visible = aspectFill ? rect.intersection(CGRect(origin: .zero, size: proxy.size)) : rect
            let drawRect = visible.isEmpty ? rect : visible
            ZStack {
                // Grid
                if grid > 0 {
                    Canvas { ctx, _ in
                        var path = Path()
                        for i in 1..<grid {
                            let x = rect.minX + rect.width * CGFloat(i) / CGFloat(grid)
                            let y = rect.minY + rect.height * CGFloat(i) / CGFloat(grid)
                            path.move(to: CGPoint(x: x, y: rect.minY)); path.addLine(to: CGPoint(x: x, y: rect.maxY))
                            path.move(to: CGPoint(x: rect.minX, y: y)); path.addLine(to: CGPoint(x: rect.maxX, y: y))
                        }
                        ctx.stroke(path, with: .color(.white.opacity(0.41)), lineWidth: 0.9)
                    }
                }
                if let g = geometry, focusVisible { afBrackets(g, in: rect, mirror: mirror) }
                // The split handle stays on the frame's own LU/raw boundary (the kernel splits
                // at the same frame-relative position); .clipped() keeps it inside the view.
                if splitVisible && hudVisible { splitHandle(in: rect, visible: drawRect) }
                if falseColor && hudVisible { falseColorScale(in: drawRect) }
            }
            .clipped()
        }
    }

    /// Frame rectangle of the image inside the view: aspect-fit (letterboxed) for iPhone, or
    /// aspect-fill (oversized + clipped by the preview column) for the iPad canvas.
    private func fittedRect(in size: CGSize) -> CGRect {
        guard let image else { return CGRect(origin: .zero, size: size) }
        let s = aspectFill
            ? max(size.width / CGFloat(image.width), size.height / CGFloat(image.height))
            : min(size.width / CGFloat(image.width), size.height / CGFloat(image.height))
        let w = CGFloat(image.width) * s, h = CGFloat(image.height) * s
        return CGRect(x: (size.width - w) / 2, y: (size.height - h) / 2, width: w, height: h)
    }

    @ViewBuilder
    private func afBrackets(_ f: LiveFrame.Focus, in rect: CGRect, mirror: Bool) -> some View {
        let x = CGFloat((f.boxX - Int(f.left)) ) / CGFloat(f.viewWidth)
        let y = CGFloat(f.boxY - Int(f.top)) / CGFloat(f.viewHeight)
        let cx = rect.minX + (mirror ? 1 - x : x) * rect.width
        let cy = rect.minY + y * rect.height
        let hw = rect.width * CGFloat(f.boxWidth) / CGFloat(f.viewWidth) / 2
        let hh = rect.height * CGFloat(f.boxHeight) / CGFloat(f.viewHeight) / 2
        let color = f.focused ? MonitorUI.live : MonitorUI.gold
        let l = cx - hw, t = cy - hh, r = cx + hw, b = cy + hh
        let ax = max(6, min(hw * 0.62, 14)), ay = max(6, min(hh * 0.62, 14))
        Canvas { ctx, _ in
            var path = Path()
            path.move(to: CGPoint(x: l, y: t + ay)); path.addLine(to: CGPoint(x: l, y: t)); path.addLine(to: CGPoint(x: l + ax, y: t))
            path.move(to: CGPoint(x: r - ax, y: t)); path.addLine(to: CGPoint(x: r, y: t)); path.addLine(to: CGPoint(x: r, y: t + ay))
            path.move(to: CGPoint(x: r, y: b - ay)); path.addLine(to: CGPoint(x: r, y: b)); path.addLine(to: CGPoint(x: r - ax, y: b))
            path.move(to: CGPoint(x: l + ax, y: b)); path.addLine(to: CGPoint(x: l, y: b)); path.addLine(to: CGPoint(x: l, y: b - ay))
            ctx.stroke(path, with: .color(.black.opacity(0.53)), style: StrokeStyle(lineWidth: 3.2, lineCap: .round))
            ctx.stroke(path, with: .color(color), style: StrokeStyle(lineWidth: 1.6, lineCap: .round))
        }
    }

    @ViewBuilder
    private func splitHandle(in rect: CGRect, visible: CGRect) -> some View {
        let x = rect.minX + rect.width * CGFloat(splitPos)
        // Split position is frame-relative (kernel: p.x ≥ frameWidth * splitPos); the vertical
        // span, pill and labels sit on the VISIBLE frame area (aspect-fill has a taller frame).
        let cy = visible.midY
        ZStack {
            Path { p in p.move(to: CGPoint(x: x, y: visible.minY)); p.addLine(to: CGPoint(x: x, y: visible.maxY)) }
                .stroke(.black.opacity(0.4), lineWidth: 2.6)
            Path { p in p.move(to: CGPoint(x: x, y: visible.minY)); p.addLine(to: CGPoint(x: x, y: visible.maxY)) }
                .stroke(MonitorUI.gold.opacity(0.9), lineWidth: 1.2)
            Capsule().fill(Color(hex: 0x11141C).opacity(0.5))
                .overlay(Capsule().stroke(MonitorUI.gold, lineWidth: 1.3))
                .overlay(Text("∥").font(.system(size: 11, weight: .bold)).foregroundColor(MonitorUI.gold))
                .frame(width: 21, height: 36).position(x: x, y: cy)
            HStack(spacing: 6) {
                Text("原画").font(.system(size: 9.5, weight: .bold)).foregroundColor(MonitorUI.text)
                    .padding(.horizontal, 7).padding(.vertical, 3)
                    .background(RoundedRectangle(cornerRadius: 9).fill(Color(hex: 0x0E1117).opacity(0.7))
                        .overlay(RoundedRectangle(cornerRadius: 9).stroke(MonitorUI.borderSubtle, lineWidth: 0.5)))
                    .position(x: x - 23, y: visible.minY + 23)
                Text("LUT").font(.system(size: 9.5, weight: .bold)).foregroundColor(MonitorUI.gold)
                    .padding(.horizontal, 10).padding(.vertical, 3)
                    .background(RoundedRectangle(cornerRadius: 9).fill(Color(hex: 0x0E1117).opacity(0.7))
                        .overlay(RoundedRectangle(cornerRadius: 9).stroke(MonitorUI.borderSubtle, lineWidth: 0.5)))
                    .position(x: x + 23, y: visible.minY + 23)
            }
        }
        .contentShape(Rectangle())
        .gesture(DragGesture(minimumDistance: 0).onChanged { v in
            guard abs(v.location.x - x) < 40 || true else { return }
            splitPos = min(0.92, max(0.08, Float((v.location.x - rect.minX) / max(1, rect.width))))
        }.onEnded { _ in onSplitFinished() })
    }

    @ViewBuilder
    private func falseColorScale(in rect: CGRect) -> some View {
        let available = min(rect.maxX, rect.maxX) - max(rect.minX, 0)
        if available >= 240 {
            HStack(spacing: 0) {
                ForEach(0..<Self.falseColors.count, id: \.self) { i in
                    ZStack(alignment: .bottom) {
                        Rectangle().fill(Self.falseColors[i])
                        Text(Self.falseLevels[i]).font(.system(size: 9, weight: .bold))
                            .foregroundColor(i == 0 ? .white : Color(hex: 0x101318)).padding(.bottom, 4)
                    }
                }
            }
            .frame(width: available - 20, height: 20)
            .background(RoundedRectangle(cornerRadius: 6).fill(Color(hex: 0x0D1016).opacity(0.85)).padding(-2))
            .position(x: rect.midX, y: min(rect.maxY, rect.maxY) - 10 - 10)
        }
    }
}

/// Reads a PTP event from ImageCaptureCore off-main and forwards it into the transport's queue.
final class EventForwarder {
    var transport: ICPtpTransport?
    func forward(_ data: Data) { transport?.enqueueEvent(data) }
}

/// Which live scope the bottom-left widget is showing.
enum ScopeKind: Equatable {
    case waveform, histogram
    var title: String { self == .waveform ? "波形图" : "直方图" }
}

/// Shared waveform / histogram plot used by the small floating card. The histogram draws the
/// three colour channels additively (like a camera's RGB histogram); the enlarged views below
/// draw the reference-style chart with axes.
struct ScopePlotView: View {
    let snapshot: ScopeAnalyzer.Snapshot
    let kind: ScopeKind

    var body: some View {
        switch kind {
        case .waveform: waveform
        case .histogram: histogram
        }
    }

    /// Waveform trace as an additive density image produced by `ScopeAnalyzer`: each pixel
    /// column of the frame maps to one image column and each 8-bit level to one row, so the
    /// plot keeps the original card size and colour (#80F5D0) while the sampling behind it is
    /// full-resolution (OpenZCine `ScopeSampler` model) rather than a 192 × 108 dot grid.
    private var waveform: some View {
        Canvas { ctx, size in
            guard snapshot.hasWaveform else { return }
            var grid = Path()
            for i in 1...3 {
                let y = size.height * CGFloat(i) / 4
                grid.move(to: CGPoint(x: 0, y: y)); grid.addLine(to: CGPoint(x: size.width, y: y))
            }
            ctx.stroke(grid, with: .color(Color(hex: 0x8A9BB0).opacity(0.25)), lineWidth: 0.5)
            if let image = snapshot.waveformImage {
                ctx.drawLayer { layer in
                    layer.blendMode = .plusLighter
                    layer.draw(Image(decorative: image, scale: 1), in: CGRect(origin: .zero, size: size))
                }
            }
        }
    }

    private var histogram: some View {
        Canvas { ctx, size in
            guard snapshot.hasHistogram else { return }
            if snapshot.hasRGBHistogram {
                let lanes: [([Int], Color)] = [(snapshot.redBins, Color(hex: 0xFF453A)),
                                               (snapshot.greenBins, Color(hex: 0x32D74B)),
                                               (snapshot.blueBins, Color(hex: 0x0A84FF))]
                for (bins, color) in lanes {
                    guard let peak = bins.max(), peak > 0 else { continue }
                    ctx.drawLayer { layer in
                        layer.blendMode = .plusLighter
                        layer.fill(ScopePlotView.histArea(bins: bins, peak: peak, in: size), with: .color(color.opacity(0.55)))
                        layer.stroke(ScopePlotView.histLine(bins: bins, peak: peak, in: size), with: .color(color.opacity(0.95)), lineWidth: 0.9)
                    }
                }
            } else {
                let bins = snapshot.histogramBins
                ctx.fill(ScopePlotView.histArea(bins: bins, peak: max(1, snapshot.histogramPeak), in: size),
                         with: .color(MonitorUI.cyan.opacity(0.85)))
            }
        }
    }

    /// Points of a histogram curve across the full width: x spreads bins evenly, y is scaled to
    /// `peak` inside the vertical span `top … bottom` (with a small `inset` above and below).
    static func histPoints(bins: [Int], peak: Int, in size: CGSize, top: CGFloat = 0,
                           bottom: CGFloat? = nil, inset: CGFloat = 2) -> [CGPoint] {
        let base = (bottom ?? size.height) - inset
        let usable = max(1, base - top - inset)
        let n = bins.count
        guard n > 1 else { return [] }
        var pts = [CGPoint]()
        pts.reserveCapacity(n)
        for i in 0..<n {
            let x = size.width * CGFloat(i) / CGFloat(n - 1)
            let y = base - usable * CGFloat(bins[i]) / CGFloat(max(1, peak))
            pts.append(CGPoint(x: x, y: y))
        }
        return pts
    }

    static func histLine(bins: [Int], peak: Int, in size: CGSize, top: CGFloat = 0,
                         bottom: CGFloat? = nil, inset: CGFloat = 2) -> Path {
        var p = Path()
        let pts = histPoints(bins: bins, peak: peak, in: size, top: top, bottom: bottom, inset: inset)
        guard let first = pts.first else { return p }
        p.move(to: first)
        for pt in pts.dropFirst() { p.addLine(to: pt) }
        return p
    }

    static func histArea(bins: [Int], peak: Int, in size: CGSize, top: CGFloat = 0,
                         bottom: CGFloat? = nil, inset: CGFloat = 2) -> Path {
        var p = histLine(bins: bins, peak: peak, in: size, top: top, bottom: bottom, inset: inset)
        guard !p.isEmpty else { return p }
        let base = (bottom ?? size.height) - inset
        p.addLine(to: CGPoint(x: size.width, y: base))
        p.addLine(to: CGPoint(x: 0, y: base))
        p.closeSubpath()
        return p
    }
}

/// Floating scope card at the frame's bottom-left corner. Shows the active scope (waveform or
/// histogram); tap cycles off → 波形图 → 直方图 → off, long press opens the enlarged view.
struct ScopeWidget: View {
    let kind: ScopeKind?
    let snapshot: ScopeAnalyzer.Snapshot?
    let onTap: () -> Void
    let onLongPress: () -> Void

    var body: some View {
        VStack(alignment: .leading, spacing: 4) {
            HStack(spacing: 4) {
                Text(kind?.title ?? "波形图 / 直方图")
                    .font(.system(size: 8.5, weight: .bold))
                    .foregroundColor(kind == nil ? MonitorUI.secondaryText : MonitorUI.text)
                Spacer(minLength: 4)
                Image(systemName: "arrow.up.left.and.arrow.down.right")
                    .font(.system(size: 8, weight: .bold)).foregroundColor(MonitorUI.secondaryText)
            }
            ZStack {
                // No dark plot plate: the trace sits directly on the native glass.
                if let kind, let s = snapshot, hasData(kind, s) {
                    ScopePlotView(snapshot: s, kind: kind).padding(2)
                } else {
                    VStack(spacing: 3) {
                        Image(systemName: "waveform.path").font(.system(size: 13)).foregroundColor(MonitorUI.mutedText)
                        Text(kind == nil ? "点按开启" : "等待画面…").font(.system(size: 8.5)).foregroundColor(MonitorUI.mutedText)
                    }
                }
            }
            .frame(width: 104, height: 44)
            .clipShape(RoundedRectangle(cornerRadius: 6))
        }
        .padding(.horizontal, 7).padding(.vertical, 6)
        .liquidGlass(cornerRadius: 11)
        .overlay(RoundedRectangle(cornerRadius: 11).stroke(kind == nil ? MonitorUI.borderSubtle.opacity(0.7) : MonitorUI.cyan.opacity(0.5), lineWidth: 1))
        .contentShape(RoundedRectangle(cornerRadius: 11))
        .onTapGesture(perform: onTap)
        .onLongPressGesture(minimumDuration: 0.35, perform: onLongPress)
        .accessibilityElement(children: .ignore)
        .accessibilityLabel("波形图 / 直方图：\(kind?.title ?? "关闭")，点按切换，长按放大")
    }

    private func hasData(_ kind: ScopeKind, _ s: ScopeAnalyzer.Snapshot) -> Bool {
        kind == .waveform ? s.hasWaveform : s.hasHistogram
    }
}

/// Tap-to-open enlarged scope. The plot itself has a native Liquid Glass surface applied ONLY
/// to the card VStack; the outer ZStack/clear hit area is NOT glass. This distinction matters:
/// `.liquidGlass` on a view that has a flexible/clear outer layer can size its glassEffect to
/// the whole display's proposal, creating the former nearly full-screen outer halo.
struct EnlargedScopeView: View {
    let kind: ScopeKind
    let snapshot: ScopeAnalyzer.Snapshot?
    let onClose: () -> Void

    var body: some View {
        ZStack {
            Color.clear.ignoresSafeArea()
                .contentShape(Rectangle())
                .onTapGesture(perform: onClose)
                .accessibilityHidden(true)
            card
                .frame(maxWidth: 364)
        }
    }

    /// Local, bounded glass only around visible chart + header. No extra transparent rim.
    private var card: some View {
        VStack(spacing: 0) {
            HStack(spacing: 8) {
                Text(kind == .histogram ? "直方图 · Rec.709" : "波形图 · RGB")
                    .font(.system(size: 13, weight: .bold)).foregroundColor(.white)
                    .shadow(color: .black.opacity(0.9), radius: 2, y: 1)
                if kind == .waveform {
                    HStack(spacing: 3) {
                        Text("R").foregroundColor(Color(hex: 0xFF453A))
                        Text("G").foregroundColor(Color(hex: 0x32D74B))
                        Text("B").foregroundColor(Color(hex: 0x0A84FF))
                    }
                    .font(.system(size: 11, weight: .heavy))
                    .shadow(color: .black.opacity(0.9), radius: 2, y: 1)
                }
                Spacer(minLength: 8)
                Button(action: onClose) {
                    Image(systemName: "xmark").font(.system(size: 11, weight: .bold)).foregroundColor(.white)
                        .frame(width: 30, height: 30)
                        .background(Circle().fill(Color.black.opacity(0.42)))
                        .overlay(Circle().stroke(Color.white.opacity(0.4), lineWidth: 1))
                        .contentShape(Circle())
                }
                .buttonStyle(.plain)
                .accessibilityLabel("关闭放大的\(kind.title)")
            }
            .padding(.bottom, 4)
            if let s = snapshot, available(s) {
                switch kind {
                case .histogram: EnlargedHistogramView(snapshot: s)
                case .waveform: EnlargedWaveformView(snapshot: s)
                }
            } else {
                Text("等待画面…")
                    .font(.system(size: 12, weight: .medium)).foregroundColor(.white)
                    .shadow(color: .black.opacity(0.9), radius: 2, y: 1)
                    .frame(maxWidth: .infinity).frame(height: 170)
            }
        }
        // 8/6 pt compact insets: the old extra 14/8 pt outer rim and 8 pt horizontal padding
        // enlarged the empty glass halo without enlarging the plot. Native glass is local to
        // this bounded VStack, with all content constrained to the same card bounds.
        .padding(.horizontal, 8).padding(.vertical, 6)
        .liquidGlass(tint: MonitorGlass.rail.opacity(0.22), cornerRadius: 18)
        .contentShape(RoundedRectangle(cornerRadius: 18, style: .continuous))
        .onTapGesture { } // inside taps do not dismiss via the clear outside hit target
    }

    private func available(_ s: ScopeAnalyzer.Snapshot) -> Bool {
        kind == .waveform ? s.hasWaveform : s.hasHistogram
    }
}

/// Enlarged RGB histogram in the style of the reference chart: percentage axis along the top,
/// yellow dashed 10 % grid lines, three channel lanes (red top, green middle, blue bottom) filled
/// in their own colour above a channel baseline, and 10-bit code labels (10 / 64 / 940 / 1023)
/// along the bottom. Transparent background.
struct EnlargedHistogramView: View {
    let snapshot: ScopeAnalyzer.Snapshot

    static let yellow = Color(hex: 0xFFD60A)
    private static let percentTicks: [(String, CGFloat)] = (0...10).map { ("\($0 * 10)%", CGFloat($0) / 10) }
    private static let codeTicks: [(String, CGFloat)] = [("10", 0.010), ("64", 0.063), ("940", 0.90), ("1023", 1.0)]

    var body: some View {
        VStack(spacing: 1) {
            ScopeAxisRow(items: Self.percentTicks, color: Self.yellow)
            GeometryReader { _ in
                Canvas { ctx, size in
                    let w = size.width, h = size.height
                    var grid = Path()
                    for i in 1...10 {
                        let x = w * CGFloat(i) / 10
                        grid.move(to: CGPoint(x: x, y: 0)); grid.addLine(to: CGPoint(x: x, y: h))
                    }
                    ctx.stroke(grid, with: .color(Self.yellow.opacity(0.9)), style: StrokeStyle(lineWidth: 1, dash: [3.5, 3]))
                    let lanes: [([Int], Color)] = [(snapshot.redBins, Color(hex: 0xFF3B30)),
                                                   (snapshot.greenBins, Color(hex: 0x2ED158)),
                                                   (snapshot.blueBins, Color(hex: 0x1E8BFF))]
                    let laneH = h / 3
                    for (index, lane) in lanes.enumerated() {
                        let top = laneH * CGFloat(index)
                        let bottom = laneH * CGFloat(index + 1)
                        var base = Path()
                        base.move(to: CGPoint(x: 0, y: bottom - 0.5)); base.addLine(to: CGPoint(x: w, y: bottom - 0.5))
                        ctx.stroke(base, with: .color(lane.1.opacity(0.9)), lineWidth: 1)
                        let bins = lane.0
                        guard let peak = bins.max(), peak > 0 else { continue }
                        let frame = CGSize(width: w, height: bottom)
                        ctx.fill(ScopePlotView.histArea(bins: bins, peak: peak, in: frame, top: top, bottom: bottom, inset: 0),
                                 with: .color(lane.1.opacity(0.86)))
                        ctx.stroke(ScopePlotView.histLine(bins: bins, peak: peak, in: frame, top: top, bottom: bottom, inset: 0),
                                   with: .color(lane.1.opacity(0.95)), lineWidth: 1)
                    }
                }
            }
            .frame(height: 156)
            ScopeAxisRow(items: Self.codeTicks, color: Self.yellow, isCode: true)
        }
    }
}

/// Enlarged waveform in the same transparent, dashed-yellow-grid style as the histogram:
/// horizontal position across the frame on the x axis (0 %–100 %), level on the y axis (IRE).
/// The trace is the same point cloud as the small tile, drawn as three additive channels
/// (R / G / B), so overlaps mix toward yellow / cyan / white.
struct EnlargedWaveformView: View {
    let snapshot: ScopeAnalyzer.Snapshot

    private static let percentTicks: [(String, CGFloat)] = (0...10).map { ("\($0 * 10)%", CGFloat($0) / 10) }

    var body: some View {
        VStack(spacing: 1) {
            ScopeAxisRow(items: Self.percentTicks, color: EnlargedHistogramView.yellow)
            ZStack {
                Canvas { ctx, size in
                    let w = size.width, h = size.height
                    var horiz = Path()
                    for i in 0...4 {
                        let y = h * CGFloat(i) / 4
                        horiz.move(to: CGPoint(x: 0, y: y)); horiz.addLine(to: CGPoint(x: w, y: y))
                    }
                    ctx.stroke(horiz, with: .color(.white.opacity(0.3)), lineWidth: 0.5)
                    var grid = Path()
                    for i in 1...10 {
                        let x = w * CGFloat(i) / 10
                        grid.move(to: CGPoint(x: x, y: 0)); grid.addLine(to: CGPoint(x: x, y: h))
                    }
                    ctx.stroke(grid, with: .color(EnlargedHistogramView.yellow.opacity(0.85)),
                               style: StrokeStyle(lineWidth: 1, dash: [3.5, 3]))
                }
                Canvas { ctx, size in
                    let w = size.width, h = size.height
                    guard snapshot.hasWaveform, let image = snapshot.waveformRGBImage else { return }
                    // RGB trace: three additive channels from the density image (256 levels per
                    // channel, one image column per frame column). Flips vertically so code 0
                    // sits at the bottom of the plot.
                    ctx.drawLayer { layer in
                        layer.blendMode = .plusLighter
                        layer.draw(Image(decorative: image, scale: 1), in: CGRect(x: 0, y: 0, width: w, height: h))
                    }
                }
                // IRE labels on top of the trace, pinned inside the left edge.
                Canvas { ctx, size in
                    let h = size.height
                    for (i, label) in ["100", "75", "50", "25", "0"].enumerated() {
                        let y = h * CGFloat(i) / 4
                        let point = CGPoint(x: 3, y: min(max(7, y), h - 7))
                        let ink = Text(label).font(.system(size: 8, weight: .semibold)).foregroundColor(.black)
                        for t in [(-0.5, 0.0), (0.5, 0.0), (0.0, -0.5), (0.0, 0.5),
                                  (-0.35, -0.35), (0.35, -0.35), (-0.35, 0.35), (0.35, 0.35)] {
                            ctx.draw(ink, at: CGPoint(x: point.x + t.0, y: point.y + t.1), anchor: .leading)
                        }
                        ctx.draw(Text(label).font(.system(size: 8, weight: .semibold)).foregroundColor(.white.opacity(0.9)),
                                 at: point, anchor: .leading)
                    }
                }
            }
            .frame(height: 156)
            Color.clear.frame(height: 13)
        }
    }
}

/// One row of labels for the enlarged plots. Percentage ticks (0%–100%) share the row equally so
/// neighbouring labels can never collide; 10-bit code ticks are anchored to the row edges in a
/// Canvas so the first / last labels are never clipped.
private struct ScopeAxisRow: View {
    let items: [(String, CGFloat)]
    let color: Color
    var isCode = false

    var body: some View {
        if isCode {
            Canvas { ctx, size in
                let w = size.width, h = size.height
                var layer = ctx
                layer.addFilter(.shadow(color: .black.opacity(0.9), radius: 1.5, x: 0, y: 0.5))
                for item in items {
                    let point: CGPoint
                    let anchor: UnitPoint
                    if item.1 <= 0.02 {
                        anchor = .leading; point = CGPoint(x: 0, y: h / 2)
                    } else if item.1 >= 0.98 {
                        anchor = .trailing; point = CGPoint(x: w, y: h / 2)
                    } else {
                        anchor = .center; point = CGPoint(x: w * item.1, y: h / 2)
                    }
                    // True black outline for Canvas-drawn axis text (TextRenderer only reaches
                    // SwiftUI Text views). Eight offset black glyph copies sit below the colour.
                    let ink = Text(item.0).font(.system(size: 8.5, weight: .semibold)).foregroundColor(.black)
                    for t in [(-0.5, 0.0), (0.5, 0.0), (0.0, -0.5), (0.0, 0.5),
                              (-0.35, -0.35), (0.35, -0.35), (-0.35, 0.35), (0.35, 0.35)] {
                        layer.draw(ink, at: CGPoint(x: point.x + t.0, y: point.y + t.1), anchor: anchor)
                    }
                    layer.draw(Text(item.0).font(.system(size: 8.5, weight: .semibold)).foregroundColor(color),
                               at: point, anchor: anchor)
                }
            }
            .frame(height: 13)
        } else {
            HStack(spacing: 0) {
                ForEach(Array(items.enumerated()), id: \.offset) { _, item in
                    Text(item.0)
                        .font(.system(size: 8, weight: .semibold)).monospacedDigit()
                        .foregroundColor(color)
                        .shadow(color: .black.opacity(0.9), radius: 1.5, y: 0.5)
                        .lineLimit(1).minimumScaleFactor(0.7)
                        .frame(maxWidth: .infinity)
                }
            }
            .frame(height: 13)
        }
    }
}

/// Storage-card badge pinned to the frame's top-right corner: free / total capacity with a
/// remaining-space bar, falling back to the remaining-exposures reading when the body does not
/// report storage info.
struct CardStorageBadge: View {
    let freeBytes: Int64?
    let totalBytes: Int64?
    let remainingShots: String?
    let connected: Bool

    var body: some View {
        VStack(alignment: .trailing, spacing: 3) {
            if let free = freeBytes, let total = totalBytes, total > 0 {
                HStack(spacing: 4) {
                    Image(systemName: "sdcard.fill").font(.system(size: 9)).foregroundColor(MonitorUI.secondaryText)
                    Text("\(CardStorageBadge.bytes(free)) / \(CardStorageBadge.bytes(total))")
                        .font(.system(size: 10.5, weight: .bold)).monospacedDigit().foregroundColor(MonitorUI.text)
                        .lineLimit(1)
                }
                GeometryReader { proxy in
                    ZStack(alignment: .leading) {
                        Capsule().fill(Color.white.opacity(0.16))
                        Capsule().fill(MonitorUI.live)
                            .frame(width: max(3, proxy.size.width * CGFloat(min(1, max(0, Double(free) / Double(total))))))
                    }
                }
                .frame(width: 74, height: 3.5)
                Text("未使用 / 总空间").font(.system(size: 8)).foregroundColor(MonitorUI.secondaryText)
            } else if let shots = remainingShots, !shots.isEmpty, shots != CameraReadout.unavailable {
                HStack(spacing: 4) {
                    Image(systemName: "sdcard.fill").font(.system(size: 9)).foregroundColor(MonitorUI.secondaryText)
                    Text("剩余 \(shots)").font(.system(size: 10.5, weight: .bold)).foregroundColor(MonitorUI.text).lineLimit(1)
                }
            } else {
                HStack(spacing: 4) {
                    Image(systemName: "sdcard.fill").font(.system(size: 9)).foregroundColor(MonitorUI.mutedText)
                    Text(connected ? "存储卡 —" : "存储卡未连接").font(.system(size: 10)).foregroundColor(MonitorUI.secondaryText).lineLimit(1)
                }
            }
        }
        .padding(.horizontal, 7).padding(.vertical, 5)
        .background(RoundedRectangle(cornerRadius: 11).fill(Color(hex: 0x0D1016).opacity(0.78))
            .overlay(RoundedRectangle(cornerRadius: 11).stroke(MonitorUI.borderSubtle, lineWidth: 1)))
        .accessibilityElement(children: .combine)
    }

    /// Compact binary size: 318G / 64G / 12.4G / 512M.
    static func bytes(_ v: Int64) -> String {
        let gb = Double(v) / 1_073_741_824
        if gb >= 100 { return String(format: "%.0fG", gb) }
        if gb >= 10 { return String(format: "%.1fG", gb) }
        if gb >= 1 { return String(format: "%.2fG", gb) }
        let mb = Double(v) / 1_048_576
        return mb >= 10 ? String(format: "%.0fM", mb) : String(format: "%.1fM", mb)
    }
}

/// Video-mode microphone card modelled after the iPhone camera's "iPhone 麦克风" meter:
/// title, two channel rows with segmented dBFS bars and a non-linear dB scale underneath
/// (-45 -30 -20 -10 -6 -3 0 3).
struct MicMeterCard: View {
    let levels: [Float]
    let status: String?

    private static let ticks: [(String, CGFloat)] = [("-45", 0), ("-30", 15.0 / 48.0), ("-20", 25.0 / 48.0),
                                                     ("-10", 35.0 / 48.0), ("-6", 39.0 / 48.0),
                                                     ("-3", 42.0 / 48.0), ("0", 45.0 / 48.0), ("3", 1.0)]

    var body: some View {
        let l = levels.count > 1 ? levels : [-60, -60]
        VStack(alignment: .leading, spacing: 4) {
            HStack(spacing: 4) {
                Image(systemName: "mic.fill").font(.system(size: 8.5)).foregroundColor(MonitorUI.secondaryText)
                Text(UIDevice.current.userInterfaceIdiom == .pad ? "相机麦克风" : "iPhone 麦克风").font(.system(size: 10.5, weight: .bold)).foregroundColor(MonitorUI.text)
                    .lineLimit(1).minimumScaleFactor(0.5)
                Spacer(minLength: 0)
            }
            VStack(spacing: 3) {
                channelRow("1", level: l[0])
                channelRow("2", level: l[1])
            }
            GeometryReader { geo in
                let w = geo.size.width
                ForEach(Array(Self.ticks.enumerated()), id: \.offset) { _, tick in
                    Text(tick.0)
                        .font(.system(size: 7.5, weight: .medium)).monospacedDigit()
                        .foregroundColor(MonitorUI.secondaryText)
                        .position(x: min(max(8, w * tick.1), w - 5), y: geo.size.height / 2)
                }
            }
            .frame(height: 9)
            .padding(.leading, 12)
            if let status, !status.isEmpty {
                Text(status).font(.system(size: 7.5)).foregroundColor(MonitorUI.warning).lineLimit(1)
            }
        }
        .padding(.horizontal, 8).padding(.vertical, 6)
        .frame(maxWidth: .infinity)
        .background(RoundedRectangle(cornerRadius: 11).fill(MonitorUI.surface)
            .overlay(RoundedRectangle(cornerRadius: 11).stroke(MonitorUI.borderSubtle, lineWidth: 1)))
        .accessibilityElement(children: .ignore)
        .accessibilityLabel("麦克风电平")
    }

    private func channelRow(_ index: String, level: Float) -> some View {
        HStack(spacing: 4) {
            Text(index).font(.system(size: 8.5, weight: .semibold)).monospacedDigit()
                .foregroundColor(MonitorUI.secondaryText).frame(width: 8, alignment: .leading)
            MicLevelBar(level: level)
        }
        .frame(height: 9)
    }
}

/// Segmented horizontal level bar: -45 dBFS … +3 dBFS mapped across 30 segments, green up to
/// about -19 dBFS, amber up to about -3 dBFS and red in the clipping zone.
struct MicLevelBar: View {
    let level: Float

    var body: some View {
        Canvas { ctx, size in
            let segments = 30
            let gap: CGFloat = 1.3
            let segW = max(1, (size.width - gap * CGFloat(segments - 1)) / CGFloat(segments))
            let frac = CGFloat(min(1, max(0, (level + 45) / 48)))
            for i in 0..<segments {
                let t = CGFloat(i) / CGFloat(segments - 1)
                let lit = t <= frac
                let rect = CGRect(x: CGFloat(i) * (segW + gap), y: 0, width: segW, height: size.height)
                ctx.fill(Path(roundedRect: rect, cornerRadius: 1), with: .color(lit ? zone(t) : Color.white.opacity(0.09)))
            }
        }
    }

    private func zone(_ t: CGFloat) -> Color {
        if t < 0.55 { return Color(hex: 0x53D769) }
        if t < 0.88 { return Color(hex: 0xB8A93E) }
        return Color(hex: 0xE0453C)
    }
}

/// Landscape bottom-dock storage card in the style of the reference "Internal Storage" card:
/// title, a large remaining-capacity figure, a usage bar and an used / total split. Uses the
/// body's own storage info (0x1004 / 0x1005); falls back to the remaining-exposures readout, then
/// to a "not connected" caption.
struct StorageInfoCard: View {
    let freeBytes: Int64?
    let totalBytes: Int64?
    let remainingShots: String?
    let connected: Bool

    var body: some View {
        VStack(alignment: .leading, spacing: 4) {
            HStack(spacing: 4) {
                Image(systemName: "sdcard.fill").font(.system(size: 9)).foregroundColor(MonitorUI.secondaryText)
                Text("存储卡").font(.system(size: 10.5, weight: .bold)).foregroundColor(MonitorUI.text)
                Spacer(minLength: 0)
            }
            if let free = freeBytes, let total = totalBytes, total > 0 {
                let used = max(0, min(1, Double(total - free) / Double(total)))
                HStack(alignment: .firstTextBaseline, spacing: 4) {
                    Text(CardStorageBadge.bytes(free))
                        .font(.system(size: 16, weight: .bold)).monospacedDigit()
                        .foregroundColor(MonitorUI.text).lineLimit(1).minimumScaleFactor(0.7)
                    Text("可用").font(.system(size: 9)).foregroundColor(MonitorUI.secondaryText)
                    Spacer(minLength: 0)
                    Text("总 \(CardStorageBadge.bytes(total))")
                        .font(.system(size: 9.5)).monospacedDigit().foregroundColor(MonitorUI.secondaryText)
                        .lineLimit(1)
                }
                GeometryReader { proxy in
                    ZStack(alignment: .leading) {
                        Capsule().fill(Color.white.opacity(0.16))
                        Capsule().fill(MonitorUI.cyan)
                            .frame(width: max(3, proxy.size.width * CGFloat(used)))
                    }
                }
                .frame(height: 3.5)
                HStack {
                    Text("已使用 \(Int((used * 100).rounded()))%").font(.system(size: 8.5)).monospacedDigit()
                        .foregroundColor(MonitorUI.secondaryText)
                    Spacer(minLength: 0)
                    Text("未使用 / 总空间").font(.system(size: 8.5)).foregroundColor(MonitorUI.secondaryText)
                }
            } else if let shots = remainingShots, !shots.isEmpty, shots != CameraReadout.unavailable {
                Text("剩余 \(shots)").font(.system(size: 15, weight: .bold)).foregroundColor(MonitorUI.text).lineLimit(1)
                Text("机身未提供容量信息").font(.system(size: 8.5)).foregroundColor(MonitorUI.secondaryText)
            } else {
                Text(connected ? "—" : "未连接").font(.system(size: 15, weight: .bold)).foregroundColor(MonitorUI.secondaryText)
                Text(connected ? "机身未提供容量信息" : "连接相机后读取存储卡")
                    .font(.system(size: 8.5)).foregroundColor(MonitorUI.secondaryText).lineLimit(1)
            }
        }
        .padding(.horizontal, 9).padding(.vertical, 6)
        .frame(maxWidth: .infinity, alignment: .leading)
        .background(RoundedRectangle(cornerRadius: 11).fill(Color(hex: 0x0D1016).opacity(0.82))
            .overlay(RoundedRectangle(cornerRadius: 11).stroke(MonitorUI.borderSubtle, lineWidth: 1)))
        .accessibilityElement(children: .combine)
    }
}
