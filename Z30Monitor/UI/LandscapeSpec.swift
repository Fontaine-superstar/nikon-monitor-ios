import SwiftUI

// Landscape-only UI rebuilt from "Nikon monitor UI设计规范.pdf" + 画板 1.png (812 × 375 pt artboard),
// then iterated with the p1 / p2 reference screenshots:
//
//   • top info bar + the five bottom info tiles sit on native iOS 26 Liquid Glass (`.glassEffect`)
//     with the hand-built frosted fallback for older systems;
//   • right-rail quick menus open as a p1-style full-height translucent popup column docked to the
//     trailing edge of the preview (big centred rows, dark pill = current choice, blue = on);
//   • the LUT menu uses the p2 layout (name column + filmstrip thumbnail column).

/// iPad layout adaptation. iPad Pro 11-inch has ~1210 pt of landscape width; the iPhone
/// design's fixed 54/76 pt rails and 130×64 pt tiles look like small islands on it. A single
/// 1.22× scale for the touch chrome (rails, tiles, popup cards, top-bar cells) keeps the
/// iPhone layout untouched while giving the iPad comfortable targets (all ≥ 44 pt) without
/// stretching the picture. Follows Apple HIG: no simulated materials, same controls, only
/// size & spacing adapt to the regular size class.
enum MonitorAdapt {
    static var isPad: Bool { UIDevice.current.userInterfaceIdiom == .pad }
    /// iPad Pro 11" is still a compact-height, regular-width screen in landscape. The iPhone
    /// landscape artboard was tuned for a 375 pt tall phone; on the iPad's 834 pt tall canvas the
    /// same point sizes look noticeably undersized, so the touch chrome (rails, tiles, popups,
    /// dials, media grid) is scaled 1.5x. Every control keeps its layout role; only the size &
    /// spacing follow the bigger display (Apple HIG: adapt the content, not just stretch it).
    static let padScale: CGFloat = 1.5
    /// UI scale for the monitor chrome (1 on iPhone).
    static var scale: CGFloat { isPad ? padScale : 1 }

    /// Side-rail scale. The v1.0.22 1.5× rails (114 pt each) read as too wide / like black
    /// side bars on iPad; the operator asked for 2/3 of that, i.e. the original phone-size rail.
    /// Rail width, tab tiles, captions and the shutter key follow this; the rest of the iPad
    /// chrome (top bar, HUD tiles, popups, dials, media grid) keeps the 1.5× scale.
    static var railScale: CGFloat { isPad ? padScale * 2 / 3 : 1 }
    static var railWidth: CGFloat { 54 * railScale }
    static var rightRailWidth: CGFloat { 76 * railScale }
    static var popupWidth: CGFloat { 152 * scale }
    static var tileWidth: CGFloat { 130 * scale }
    static var tileHeight: CGFloat { 64 * scale }
    /// Shutter-key cap of the right rail (iPhone Camera's 70 pt) — also the scale base.
    static var shutterKey: CGFloat { 70 * railScale }
    /// Scaled font size helper for the landscape chrome (keeps the iPhone artboard untouched).
    static func font(_ base: CGFloat) -> CGFloat { base * scale }
    /// Leftward nudge of the picture + HUD on the phone only. On the iPad the two side rails
    /// take the same outer width, so the preview is centred and no shift is applied.
    static var previewLeftShift: CGFloat { isPad ? 0 : 14 }

    /// Outer width of the left rail column: the wider (right) rail plus the horizontal safe-area
    /// gutter, minus the phone-only left shift. Used by the 画面 page AND the 媒体 / 设置 page so
    /// the rail never changes width or position when switching pages.
    static func leftRailOuter(gutter: CGFloat) -> CGFloat {
        max(railWidth, max(railWidth, rightRailWidth) + gutter - previewLeftShift)
    }

    /// Width of the left rail column on the 媒体 / 设置 pages. The page HStack is already inset
    /// by the safe area on iPhone, so only the plain rail width is needed there; on iPad there
    /// is no horizontal gutter, and the column matches the 画面 page's outer rail exactly.
    static var pageRailWidth: CGFloat {
        isPad ? leftRailOuter(gutter: 0) : rightRailWidth - previewLeftShift
    }

    /// Top boundary that app UI must stay below: the iPad system status bar (time / date /
    /// battery). UIKit's `safeAreaInsets.top` was observed on iPadOS to fall back from 32 pt to
    /// 10 pt after the first layout pass while `statusBarManager.statusBarFrame.height` stayed
    /// 32 pt (and the glyphs reach ~22 pt) — so the safe boundary is the largest of the window
    /// inset, the scene's status-bar frame and the 32 pt iPad status bar height. iPhone has no
    /// status bar in landscape, so there it is just the window's own inset.
    static var windowTopInset: CGFloat {
        let scenes = UIApplication.shared.connectedScenes.compactMap { $0 as? UIWindowScene }
        let windows = scenes.flatMap { $0.windows }
        let window = windows.first(where: { $0.isKeyWindow }) ?? windows.first
        let windowTop = window?.safeAreaInsets.top ?? 0
        guard isPad else { return windowTop }   // iPhone landscape has no status bar
        let bar = scenes.compactMap { $0.statusBarManager?.statusBarFrame.height }.max() ?? 0
        return max(windowTop, bar, 32)
    }
}

/// Glass surfaces / tokens for the landscape spec.
enum MonitorGlass {
    /// Liquid Glass surface opacity: exactly 80% (20% transparent), as requested. This is a
    /// fixed design value, not a system opacity that `reduceTransparency` overrides.
    static let surfaceOpacity: Double = 0.80
    static var reduceTransparency: Bool { UIAccessibility.isReduceTransparencyEnabled }
    static var baseOpacity: Double { reduceTransparency ? 0.92 : 0.62 }

    /// Cyan accent (scopes, selected rail items, LUT tiles).
    static var cyan: Color { Color(hex: 0x00FFF6) }
    /// Red accent (REC key, recording state).
    static var red: Color { Color(hex: 0xFF0000) }
    /// Rail glass (deep black-violet like the artboard's purple block, tuned to a neutral dark).
    static var rail: Color { Color(hex: 0x121216) }

    static var railSurface: Color { rail.opacity(reduceTransparency ? 0.98 : 0.86) }
    static var chipSurface: Color { Color.black.opacity(reduceTransparency ? 0.92 : 0.66) }
    static var border: Color { Color.white.opacity(0.10) }
    /// Blue "on" block sampled from the p1 / p2 popups (#3198FC).
    static var popupBlue: Color { Color(red: 49.0 / 255, green: 152.0 / 255, blue: 252.0 / 255) }

    /// Left rail width; the right tool rail is wider to fit the round 录制/拍摄 key.
    static let railWidth: CGFloat = 54
    static let rightRailWidth: CGFloat = 76
    /// Floating right-panel width, widened for legibility and comfortable touch targets.
    static let popupWidth: CGFloat = 152
}

extension Color {
    /// Linear blend in sRGB space (cheap and good enough for glass tints).
    func blended(with other: Color, amount: Double) -> Color {
        let a = UIColor(self).cgColor.components ?? [0, 0, 0, 1]
        let b = UIColor(other).cgColor.components ?? [0, 0, 0, 1]
        func comp(_ c: [CGFloat], _ i: Int) -> CGFloat { i < c.count ? c[i] : (i == 3 ? 1 : 0) }
        return Color(red: Double(comp(a, 0) * (1 - amount) + comp(b, 0) * amount),
                     green: Double(comp(a, 1) * (1 - amount) + comp(b, 1) * amount),
                     blue: Double(comp(a, 2) * (1 - amount) + comp(b, 2) * amount),
                     opacity: Double(comp(a, 3) * (1 - amount) + comp(b, 3) * amount))
    }
}

/// Left rail page key: 画面 = live monitor, 媒体 = card media browser, 设置 = app settings.
enum MonitorPage: String, CaseIterable, Identifiable {
    case picture, media, settings
    var id: String { rawValue }
    var title: String {
        switch self {
        case .picture: return "画面"
        case .media: return "媒体"
        case .settings: return "设置"
        }
    }
    /// SF Symbol drawn above the small caption in the left rail.
    var icon: String {
        switch self {
        case .picture: return "camera.viewfinder"
        case .media: return "photo.on.rectangle"
        case .settings: return "gearshape"
        }
    }
}

/// One readout cell of the top bar: small label above a large value in a **fixed-width** frame so
/// changing digits (focal length, shutter, aperture, ISO, WB, picture control…) never shift the
/// neighbouring cells. `selected` highlights the cell in p1 blue while its edit popup is open.
struct TopBarCell: View {
    let label: String
    let value: String
    var field: CameraReadout?
    var width: CGFloat = 40
    var selected = false
    var dimmed = false
    let onTap: (CameraReadout?) -> Void

    var body: some View {
        let s = MonitorAdapt.scale
        VStack(alignment: .leading, spacing: -1) {
            // Both lines use the exact same left edge and text alignment. Without this, a short
            // label (e.g. "WB") centred by SwiftUI's implicit VStack behaviour appeared to float
            // above the middle of a wider value, instead of lining up with its first character.
            // fixedSize(horizontal: false, vertical: true) keeps each text line from getting a
            // centred intrinsic box; frame(maxWidth: .infinity, alignment: .leading) pins both.
            Text(label)
                .font(.system(size: 9 * s, weight: .semibold))
                .foregroundColor(selected ? Color.white.opacity(0.88) : Color.white.opacity(0.68))
                .lineLimit(1).minimumScaleFactor(0.7)
                .multilineTextAlignment(.leading)
                .fixedSize(horizontal: false, vertical: true)
                .frame(maxWidth: .infinity, alignment: .leading)
            Text(value)
                .font(.system(size: 15 * s, weight: .bold, design: .rounded)).monospacedDigit()
                .foregroundColor(selected ? .white : (dimmed ? Color.white.opacity(0.38) : .white))
                .lineLimit(1).minimumScaleFactor(0.5)
                .multilineTextAlignment(.leading)
                .fixedSize(horizontal: false, vertical: true)
                .frame(maxWidth: .infinity, alignment: .leading)
        }
        .padding(.horizontal, 4).padding(.vertical, 3)
        .frame(width: width, height: 36 * s, alignment: .leading)
        .background(
            RoundedRectangle(cornerRadius: 9, style: .continuous)
                .fill(selected ? MonitorGlass.popupBlue : (field != nil ? Color.white.opacity(0.001) : Color.clear))
        )
        .contentShape(Rectangle())
        .onTapGesture { onTap(field) }
        .accessibilityElement(children: .ignore)
        .accessibilityLabel("\(label) \(value)")
        .accessibilityAddTraits(field == nil ? [] : .isButton)
        .accessibilityAddTraits(selected ? .isSelected : [])
    }
}

/// Rail tab (left and right rails): graphic icon above a small caption, matching the p2 rail style.
/// `compact` tightens the tile for the right rail's seven slots; `large` enlarges the left rail.
struct RailTab: View {
    let title: String
    let icon: String
    let active: Bool
    var compact = false
    /// Enlarged right-rail tier: bigger icon tile and caption than `compact`, a step below `large`.
    var medium = false
    /// Uniform scale for the right-rail tier (≤ 1), derived from the screen height so six items
    /// plus the centred shutter key always fit: tile / caption / gap all shrink together.
    var mediumScale: CGFloat = 1
    var large = false
    var width: CGFloat? = nil
    let action: () -> Void

    /// Total height of a right-rail item (icon tile + gap + caption) at `medium` size.
    static var mediumItemHeight: CGFloat { (38 + 0.5 + 13) * MonitorAdapt.railScale }

    var body: some View {
        let k = mediumScale * MonitorAdapt.railScale
        let scale = MonitorAdapt.railScale
        let iconSize: CGFloat = compact ? 16 : (medium ? 22 * k : (large ? 23 * scale : 18))
        let tileW: CGFloat = compact ? 34 : (medium ? 46 * k : (large ? 46 * scale : 38))
        let tileH: CGFloat = compact ? 26 : (medium ? 38 * k : (large ? 40 * scale : 32))
        let corner: CGFloat = compact ? 8 : (medium ? 11 * k : (large ? 12 * scale : 10))
        let gap: CGFloat = compact ? 2 : (medium ? 0.5 * scale : (large ? 5 * scale : 4))
        let capSize: CGFloat = compact ? 8.5 : (medium ? 10.5 * k : (large ? 10.5 * scale : 9))
        let boxW: CGFloat = (width ?? (compact ? 46 : (medium ? 62 : (large ? 50 : 46)))) * MonitorAdapt.railScale
        Button(action: action) {
            VStack(spacing: gap) {
                Image(systemName: icon)
                    .font(.system(size: iconSize, weight: .semibold))
                    .foregroundColor(active ? MonitorGlass.cyan : Color.white.opacity(0.88))
                    .frame(width: tileW, height: tileH)
                    .background(RoundedRectangle(cornerRadius: corner, style: .continuous)
                        .fill(active ? MonitorGlass.cyan.opacity(0.16) : Color.clear))
                    .overlay(RoundedRectangle(cornerRadius: corner, style: .continuous)
                        .stroke(active ? MonitorGlass.cyan.opacity(0.6) : Color.clear, lineWidth: 1))
                Text(title)
                    .font(.system(size: capSize, weight: .semibold))
                    .foregroundColor(active ? MonitorGlass.cyan : Color.white.opacity(0.78))
                    .lineLimit(1).minimumScaleFactor(0.75)
            }
            .frame(width: boxW)
            .contentShape(Rectangle())
        }
        .buttonStyle(.plain)
        .accessibilityLabel(title)
        .accessibilityAddTraits(active ? .isSelected : [])
    }
}

/// Left rail shared by all three pages: 画面 / 连拍 / 媒体 / 设置 — enlarged icon-over-caption tabs
/// evenly distributed in four equal bands over the rail height. 连拍 opens the drive-mode popup.
struct LeftRailTabs: View {
    @Binding var page: MonitorPage
    let driveActive: Bool
    var onReselect: (() -> Void)? = nil
    /// Full column width including any safe-area gutter. On the 画面 page this equals the
    /// right rail's outer width so the preview is symmetric; the 媒体/设置 pages pass the same
    /// width so switching pages never changes the rail's width or tab position.
    var outerWidth: CGFloat? = nil
    /// Leading safe-area gutter the interactive tabs must clear (iPhone notch / Island).
    var leadingInset: CGFloat = 0
    let onDrive: () -> Void

    private enum Slot: Identifiable {
        case page(MonitorPage)
        case drive
        var id: String {
            switch self {
            case .page(let p): return p.id
            case .drive: return "drive"
            }
        }
    }

    private let slots: [Slot] = [.page(.picture), .drive, .page(.media), .page(.settings)]

    var body: some View {
        GeometryReader { proxy in
            let w = proxy.size.width
            let h = proxy.size.height
            let tabWidth = MonitorAdapt.railWidth
            // iPhone keeps its artboard: tabs sit at the safe-area leading edge. On iPad the
            // column matches the wider right rail, so centre the tabs inside it.
            let centerX = MonitorAdapt.isPad
                ? leadingInset + max(tabWidth / 2, (w - leadingInset) / 2)
                : leadingInset + tabWidth / 2
            ZStack {
                ForEach(Array(slots.enumerated()), id: \.element.id) { index, slot in
                    let y = h * (CGFloat(index) + 0.5) / CGFloat(slots.count)
                    switch slot {
                    case .page(let p):
                        RailTab(title: p.title, icon: p.icon, active: p == page, large: true, width: 50) {
                            if p == page {
                                // Tapping the active 画面 tab again hides / shows the on-screen info.
                                onReselect?()
                            } else {
                                page = p
                            }
                        }
                        .position(x: centerX, y: y)
                    case .drive:
                        RailTab(title: "连拍", icon: "rectangle.stack", active: driveActive, large: true, width: 50, action: onDrive)
                            .position(x: centerX, y: y)
                    }
                }
            }
        }
        .frame(width: outerWidth ?? MonitorAdapt.railWidth)
        .background(MonitorGlass.railSurface.ignoresSafeArea())
        // Distribute over the full screen height (not just the safe-area height) so 画面 / 连拍 /
        // 媒体 / 设置 sit at 12.5 % / 37.5 % / 62.5 % / 87.5 % with equal top and bottom margins.
        .ignoresSafeArea(.container, edges: .vertical)
    }
}

/// Vertical alpha mask that fades scrolling / dial content out smoothly near the top and bottom
/// edges (instead of clipping text abruptly when it leaves the visible band).
struct VerticalFadeMask: View {
    var top: CGFloat = 26
    var bottom: CGFloat = 26

    var body: some View {
        GeometryReader { proxy in
            let h = max(1, proxy.size.height)
            let t = min(0.45, top / h)
            let b = min(0.45, bottom / h)
            LinearGradient(stops: [
                .init(color: .clear, location: 0),
                .init(color: .black, location: t),
                .init(color: .black, location: 1 - b),
                .init(color: .clear, location: 1)
            ], startPoint: .top, endPoint: .bottom)
        }
    }
}

// MARK: - Liquid Glass

extension View {
    /// All Liquid Glass surfaces share 80% opacity (20% transparent). On iOS 26 `.glassEffect`
    /// has no public opacity parameter, so the native glass is placed in a background layer and
    /// that layer alone is given `.opacity(0.80)`; text and controls stay fully opaque. On older
    /// iOS the frosted fallback uses the same opacity. No accessibility override changes it:
    /// the user explicitly requested a fixed 80% value.
    @ViewBuilder
    func liquidGlass(tint: Color? = nil, cornerRadius: CGFloat = 14, interactive: Bool = false) -> some View {
        liquidGlassSurface(opacity: MonitorGlass.surfaceOpacity, tint: tint, cornerRadius: cornerRadius,
                           interactive: interactive)
    }

    @ViewBuilder
    private func liquidGlassSurface(opacity: Double, tint: Color?, cornerRadius: CGFloat,
                                    interactive: Bool) -> some View {
        if #available(iOS 26.0, *) {
            let glass: Glass = {
                var g: Glass = tint == nil ? .clear : .regular
                if let tint { g = g.tint(tint) }
                if interactive { g = g.interactive() }
                return g
            }()
            // Put the native glass in a background layer and set THAT layer's opacity to 80%.
            // Applying .opacity to the whole view would also fade its text; glassEffect has no
            // public alpha parameter. This keeps glyphs fully opaque while the Liquid Glass
            // material is 80% opaque (20% transparent) and the picture shows through.
            self.glassTextOutline()
                .background {
                    Color.clear
                        .glassEffect(glass, in: RoundedRectangle(cornerRadius: cornerRadius, style: .continuous))
                        .opacity(opacity)
                        .allowsHitTesting(false)
                }
        } else if let tint {
            self.glassTextOutline()
                .background(LiquidGlassBackground(tint: tint, cornerRadius: cornerRadius, opacity: opacity))
        } else {
            self.glassTextOutline()
                .background(
                    RoundedRectangle(cornerRadius: cornerRadius, style: .continuous)
                        .fill(Color.white.opacity(opacity))
                        .overlay(RoundedRectangle(cornerRadius: cornerRadius, style: .continuous)
                            .strokeBorder(LinearGradient(colors: [Color.white.opacity(0.45), Color.white.opacity(0.10)],
                                                         startPoint: .topLeading, endPoint: .bottomTrailing), lineWidth: 1))
                )
        }
    }

    /// Black glyph outline for every Text inside a Liquid Glass surface. iOS 18's
    /// `textRenderer` draws eight black recoloured passes (0.4 pt around the glyph) underneath
    /// the original text. This is a true outline, not a drop shadow: the text's own foreground
    /// colour, Dynamic Type, line breaks and hit testing are untouched, and only Text descendants
    /// in the receiver (the glass surface alone) get it. On iOS 16–17 there is no TextRenderer,
    /// so four zero-blur directional black shadows approximate the outline (a slight top+bottom
    /// and left+right stroke, no blurred halo).
    @ViewBuilder
    func glassTextOutline(_ width: CGFloat = 0.4) -> some View {
        if #available(iOS 18.0, *) {
            self.textRenderer(GlassTextOutlineRenderer(width: width))
        } else {
            // iOS 16–17 has no TextRenderer. Non-blurred black shadows offset in eight
            // directions provide the same visible ink outline for glyphs on the glass surface.
            self
                .shadow(color: .black, radius: 0, x: -width, y: 0)
                .shadow(color: .black, radius: 0, x: width, y: 0)
                .shadow(color: .black, radius: 0, x: 0, y: -width)
                .shadow(color: .black, radius: 0, x: 0, y: width)
        }
    }

}

@available(iOS 18.0, *)
private struct GlassTextOutlineRenderer: TextRenderer {
    var width: CGFloat = 0.4

    func draw(layout: Text.Layout, in context: inout GraphicsContext) {
        // Eight directions make a closed ink stroke around each glyph. colorMultiply(.black)
        // preserves the glyph alpha (including antialiasing) while turning every colour black.
        let dirs: [(CGFloat, CGFloat)] = [
            (-1, 0), (1, 0), (0, -1), (0, 1),
            (-0.71, -0.71), (0.71, -0.71), (-0.71, 0.71), (0.71, 0.71)
        ]
        for d in dirs {
            var ink = context
            ink.addFilter(.colorMultiply(.black))
            ink.translateBy(x: d.0 * width, y: d.1 * width)
            for line in layout { ink.draw(line) }
        }
        for line in layout { context.draw(line) }
    }

    var displayPadding: EdgeInsets {
        EdgeInsets(top: width + 1, leading: width + 1, bottom: width + 1, trailing: width + 1)
    }
}

/// Fallback glass backdrop for iOS < 26: frosted blur + tint + specular sheen + hairline rim.
struct LiquidGlassBackground: View {
    var tint: Color = Color(white: 0.5).opacity(0.25)
    var cornerRadius: CGFloat = 14
    var opacity: Double = MonitorGlass.surfaceOpacity

    var body: some View {
        ZStack {
            RoundedRectangle(cornerRadius: cornerRadius, style: .continuous)
                .fill(.ultraThinMaterial)
                .environment(\.colorScheme, .light)
                .opacity(opacity)
            RoundedRectangle(cornerRadius: cornerRadius, style: .continuous)
                .fill(tint)
            RoundedRectangle(cornerRadius: cornerRadius, style: .continuous)
                .fill(LinearGradient(colors: [Color.white.opacity(0.36), Color.white.opacity(0.02)],
                                     startPoint: .top, endPoint: .bottom))
        }
        .compositingGroup()
        .overlay(
            RoundedRectangle(cornerRadius: cornerRadius, style: .continuous)
                .stroke(LinearGradient(colors: [Color.white.opacity(0.70), Color.white.opacity(0.12)],
                                       startPoint: .topLeading, endPoint: .bottomTrailing), lineWidth: 1)
        )
        .shadow(color: Color.black.opacity(0.20), radius: 5, y: 2)
    }
}

// MARK: - p1-style popup

/// p1-style full-height translucent popup column docked to the trailing edge of the preview area.
/// An empty title renders no header and no divider (used by choices-only flash/focus menus).
/// Rows are large centred captions stacked vertically; tap outside or the highlighted rail item
/// to close.
struct RightPopupPanel<Content: View>: View {
    let title: String
    let width: CGFloat
    let onClose: () -> Void
    @ViewBuilder let content: Content

    init(title: String, width: CGFloat = MonitorAdapt.popupWidth, onClose: @escaping () -> Void,
         @ViewBuilder content: () -> Content) {
        self.title = title
        self.width = width
        self.onClose = onClose
        self.content = content()
    }

    var body: some View {
        VStack(spacing: 0) {
            // Flash and focus menus are choices-only: an empty title suppresses the whole
            // header (and its divider), not just the text, so nothing but options is drawn.
            if !title.isEmpty {
                Text(title)
                    .font(.system(size: 11 * MonitorAdapt.scale, weight: .semibold))
                    .foregroundColor(.white.opacity(0.66))
                    .frame(maxWidth: .infinity)
                    .padding(.top, 4)
                    .frame(height: 30 * MonitorAdapt.scale)
                Rectangle().fill(Color.white.opacity(0.10)).frame(height: 1)
            }
            ScrollView(.vertical, showsIndicators: false) {
                VStack(spacing: 2) { content }
                    .padding(.horizontal, 6)
                    .padding(.top, 8)
                    .padding(.bottom, 12)
                    .frame(maxWidth: .infinity)
            }
            .mask(VerticalFadeMask(top: 16, bottom: 16))
        }
        .frame(width: width)
        .frame(maxHeight: .infinity)
        // Floating native iOS 26 Liquid Glass card, matching 画幅参考 / 构图辅助. All right-rail
        // panels and dial popups share this rounded, inset surface; no dark veil or docked strip.
        .liquidGlass(cornerRadius: 22)
        .shadow(color: .black.opacity(0.22), radius: 14, y: 4)
        .clipShape(RoundedRectangle(cornerRadius: 22, style: .continuous))
        .contentShape(RoundedRectangle(cornerRadius: 22, style: .continuous))
        .environment(\.colorScheme, .dark)
        .accessibilityLabel(title.isEmpty ? "选项" : title)
        .accessibilityAddTraits(.isModal)
        .onTapGesture { } // keep taps inside the card from falling through to the preview
    }
}

/// One p1 popup row: centred caption with an optional small value. `selected` draws the dark pill
/// used for the current choice (p1 "关" / p2 "Nature"); `on` draws the blue block for an enabled
/// toggle (p2 "开").
struct PopupOptionRow: View {
    let title: String
    var detail: String? = nil
    var selected = false
    var on = false
    var enabled = true
    let action: () -> Void

    var body: some View {
        Button(action: action) {
            HStack(spacing: 4) {
                Text(title)
                    .font(.system(size: MonitorAdapt.font(15), weight: .semibold))
                    .foregroundColor(enabled ? .white : .white.opacity(0.35))
                    .lineLimit(1).minimumScaleFactor(0.7)
                if let detail {
                    Text(detail)
                        .font(.system(size: MonitorAdapt.font(11), weight: .semibold)).monospacedDigit()
                        .foregroundColor(enabled ? (on ? .white.opacity(0.92) : .white.opacity(0.68)) : .white.opacity(0.3))
                        .lineLimit(1).minimumScaleFactor(0.7)
                }
            }
            .padding(.horizontal, 5)
            .frame(maxWidth: .infinity)
            .frame(height: 42 * MonitorAdapt.scale)
            .background(
                RoundedRectangle(cornerRadius: 10, style: .continuous)
                    .fill(on ? MonitorGlass.popupBlue : (selected ? Color.black.opacity(0.55) : Color.clear))
            )
            .overlay(
                RoundedRectangle(cornerRadius: 10, style: .continuous)
                    .stroke(selected && !on ? Color.white.opacity(0.22) : Color.clear, lineWidth: 1)
            )
            .contentShape(Rectangle())
        }
        .buttonStyle(.plain)
        .disabled(!enabled)
        .accessibilityLabel(detail.map { "\(title) \($0)" } ?? title)
        .accessibilityAddTraits((selected || on) ? .isSelected : [])
    }
}

/// Slider row inside a p1 popup (峰值强度 / 斑马阈值).
struct PopupSliderRow: View {
    let title: String
    let value: Double
    let range: ClosedRange<Double>
    var step: Double = 1
    let valueText: String
    let onChange: (Double) -> Void
    let onCommit: () -> Void

    var body: some View {
        VStack(spacing: 1) {
            HStack(spacing: 4) {
                Text(title)
                    .font(.system(size: MonitorAdapt.font(13.5), weight: .semibold))
                    .foregroundColor(.white)
                    .lineLimit(1).minimumScaleFactor(0.75)
                Text(valueText)
                    .font(.system(size: MonitorAdapt.font(11), weight: .semibold)).monospacedDigit()
                    .foregroundColor(.white.opacity(0.72))
            }
            Slider(value: Binding(get: { value }, set: { onChange($0) }), in: range, step: step) { editing in
                if !editing { onCommit() }
            }
            .tint(MonitorGlass.popupBlue)
            .controlSize(.small)
        }
        .padding(.horizontal, 6)
        .padding(.vertical, 4)
    }
}


// MARK: - Photo viewer hero transition namespace

/// Shared namespace for the thumbnail → full-screen photo transition (system Photos style).
/// ContentView owns the namespace; the media grid registers each thumbnail as a source and the
/// full-screen viewer consumes the same id.
struct MediaZoomNamespaceKey: EnvironmentKey {
    static let defaultValue: Namespace.ID? = nil
}
extension EnvironmentValues {
    var mediaZoomNamespace: Namespace.ID? {
        get { self[MediaZoomNamespaceKey.self] }
        set { self[MediaZoomNamespaceKey.self] = newValue }
    }
}
