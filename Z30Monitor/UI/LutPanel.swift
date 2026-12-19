import SwiftUI
import UniformTypeIdentifiers

/// p2-style LUT picker popup (right-rail "LUT" quick menu).
///
/// A full-height translucent column docked to the trailing edge of the preview, matching the p2
/// reference: a centred name column plus a filmstrip thumbnail column (LUT-mapped previews of the
/// sample frame) to its right. The old "预览 开/关" switch is gone — LUT preview is always on, so
/// tapping a name applies it live to the frame. Import / library / credits / remove are folded into
/// the import button pinned at the bottom of the filmstrip.
struct LutPickerPopup: View {
    @EnvironmentObject var model: MonitorModel
    @ObservedObject private var thumbs = LutThumbnailStore.shared
    let onClose: () -> Void
    @StateBox private var pickingLut = false
    @StateBox private var showLibrary = false
    @StateBox private var showCredits = false
    @StateBox private var confirmRemove = false
    @StateBox private var userEntries: [LutLibrary.Entry] = []

    private var nameWidth: CGFloat { 146 * MonitorAdapt.scale }
    private var stripWidth: CGFloat { 62 * MonitorAdapt.scale }
    private var rowHeight: CGFloat { 50 * MonitorAdapt.scale }
    private var totalWidth: CGFloat { nameWidth + stripWidth }

    /// Rainbow rim for the selected thumbnail (p2 "Nature" swatch).
    private static let rainbow = AngularGradient(
        colors: [Color(hex: 0x3EC6FF), Color(hex: 0x7C5CFF), Color(hex: 0xFF3E8E),
                 Color(hex: 0xFFC24A), Color(hex: 0x3EC6FF)],
        center: .center)

    var body: some View {
        ScrollViewReader { proxy in
            ScrollView(.vertical, showsIndicators: false) {
                LazyVStack(spacing: 0) {
                    row(id: LutPreset.identityID, title: "无", swatch: MonitorGlass.cyan,
                        thumbKey: LutPreset.identityID, active: model.activeLut?.id == LutPreset.identityID) {
                        model.loadIdentityLut(showPanel: false)
                    }
                    ForEach(LutPreset.all) { preset in
                        row(id: preset.id, title: preset.shortName, swatch: preset.swatch,
                            thumbKey: preset.id, active: model.activeLut?.id == preset.id) {
                            model.loadBuiltInLut(preset, showPanel: false)
                        }
                    }
                    ForEach(userEntries) { entry in
                        row(id: entry.id, title: entry.name, swatch: MonitorUI.gold, thumbKey: nil,
                            active: model.activeLut?.id == entry.id) {
                            model.loadUserLut(entry, showPanel: false)
                        }
                    }
                }
                .padding(.top, 4)
                .padding(.bottom, 52 * MonitorAdapt.scale)
            }
            .mask(VerticalFadeMask(top: 18, bottom: 58))
            .onAppear { scrollToActive(proxy, animated: false) }
            .onChange(of: model.activeLut?.id) { _ in
                userEntries = model.lutLibrary.entries()
                scrollToActive(proxy, animated: true)
            }
        }
        .frame(width: totalWidth)
        .frame(maxHeight: .infinity)
        // Clear system glass card with rounded corners, matching 画幅参考 and the dial popups.
        // Only the perforation dots are decoration; there is no dark panel or material behind.
        .background(LutStripPerforations(nameWidth: nameWidth, stripWidth: stripWidth))
        .liquidGlass(cornerRadius: 22)
        .shadow(color: .black.opacity(0.22), radius: 14, y: 4)
        .clipShape(RoundedRectangle(cornerRadius: 22, style: .continuous))
        .overlay(alignment: .bottomTrailing) { importMenu.padding(8) }
        .contentShape(RoundedRectangle(cornerRadius: 22, style: .continuous))
        .environment(\.colorScheme, .dark)
        .accessibilityAddTraits(.isModal)
        .onTapGesture { }
        .onAppear {
            LutThumbnailStore.shared.warmUp()
            userEntries = model.lutLibrary.entries()
        }
        .fileImporter(isPresented: $pickingLut, allowedContentTypes: [.data], allowsMultipleSelection: false) { result in
            model.pickingDocument = false
            if case .success(let urls) = result, let url = urls.first {
                model.importLut(from: url)
                userEntries = model.lutLibrary.entries()
            }
        }
        .sheet(isPresented: $showLibrary) { LutLibrarySheet().environmentObject(model) }
        .sheet(isPresented: $showCredits) { LutCreditsSheet() }
        .alert("从 LUT 库移除？", isPresented: $confirmRemove) {
            Button("返回", role: .cancel) {}
            Button("移除", role: .destructive) {
                model.removeCurrentLut()
                userEntries = model.lutLibrary.entries()
            }
        } message: { Text("\(model.activeLut?.name ?? "")\n原始 .cube 文件会保留。") }
    }

    // MARK: - Rows (name cell + filmstrip thumbnail cell)

    private func row(id: String, title: String, swatch: Color, thumbKey: String?, active: Bool,
                     action: @escaping () -> Void) -> some View {
        HStack(spacing: 0) {
            Button(action: action) {
                Text(title)
                    .font(.system(size: MonitorAdapt.font(14.5), weight: .semibold))
                    .foregroundColor(active ? .white : Color.white.opacity(0.92))
                    .lineLimit(1).minimumScaleFactor(0.62)
                    .padding(.horizontal, 6)
                    .frame(width: nameWidth - 12, height: rowHeight - 8)
                    .background(
                        RoundedRectangle(cornerRadius: 12, style: .continuous)
                            .fill(active ? Color.black.opacity(0.62) : Color.clear)
                    )
                    .overlay(
                        RoundedRectangle(cornerRadius: 12, style: .continuous)
                            .stroke(active ? Color.white.opacity(0.28) : Color.clear, lineWidth: 1)
                    )
                    .frame(width: nameWidth, height: rowHeight)
                    .contentShape(Rectangle())
            }
            .buttonStyle(.plain)
            .accessibilityLabel(title)
            .accessibilityAddTraits(active ? .isSelected : [])

            Button(action: action) {
                ZStack {
                    if let key = thumbKey, let img = thumbs.thumbs[key] {
                        Image(decorative: img, scale: 1, orientation: .up)
                            .resizable()
                            .aspectRatio(contentMode: .fill)
                    } else {
                        RoundedRectangle(cornerRadius: 5, style: .continuous).fill(swatch.opacity(0.6))
                    }
                }
                .frame(width: 40 * MonitorAdapt.scale, height: 26 * MonitorAdapt.scale)
                .clipShape(RoundedRectangle(cornerRadius: 5, style: .continuous))
                .overlay(
                    RoundedRectangle(cornerRadius: 5, style: .continuous)
                        .stroke(active ? AnyShapeStyle(Self.rainbow) : AnyShapeStyle(Color.white.opacity(0.16)),
                                lineWidth: active ? 2 : 1)
                )
                .frame(width: stripWidth, height: rowHeight)
                .contentShape(Rectangle())
            }
            .buttonStyle(.plain)
            .accessibilityHidden(true)
        }
        .id(id)
    }

    // MARK: - Import / library menu (bottom of the filmstrip)

    private var importMenu: some View {
        Menu {
            Button { pickingLut = true } label: { Label("导入 .cube 文件…", systemImage: "square.and.arrow.down") }
            Button { showLibrary = true } label: { Label("已导入库", systemImage: "folder") }
            Button { showCredits = true } label: { Label("来源与授权", systemImage: "info.circle") }
            Button(role: .destructive) { confirmRemove = true } label: { Label("移除当前 LUT", systemImage: "trash") }
                .disabled(model.activeLut?.file == nil)
        } label: {
            Image(systemName: "square.and.arrow.down")
                .font(.system(size: MonitorAdapt.font(15), weight: .semibold))
                .foregroundColor(.white)
                .frame(width: 38 * MonitorAdapt.scale, height: 38 * MonitorAdapt.scale)
                .background(RoundedRectangle(cornerRadius: 10, style: .continuous).fill(Color.black.opacity(0.55)))
                .overlay(RoundedRectangle(cornerRadius: 10, style: .continuous).stroke(Color.white.opacity(0.18), lineWidth: 1))
        }
        .accessibilityLabel("导入或管理 LUT")
    }

    private func scrollToActive(_ proxy: ScrollViewProxy, animated: Bool) {
        guard let id = model.activeLut?.id else { return }
        let known = id == LutPreset.identityID
            || LutPreset.all.contains(where: { $0.id == id })
            || userEntries.contains(where: { $0.id == id })
        guard known else { return }
        DispatchQueue.main.async {
            if animated {
                withAnimation(.easeInOut(duration: 0.2)) { proxy.scrollTo(id, anchor: .center) }
            } else {
                proxy.scrollTo(id, anchor: .center)
            }
        }
    }
}

/// Decorative filmstrip perforations on the clear Liquid Glass; no material or dark backing.
private struct LutStripPerforations: View {
    let nameWidth: CGFloat
    let stripWidth: CGFloat

    var body: some View {
        HStack(spacing: 0) {
            Color.clear.frame(width: nameWidth)
            FilmstripPerforations().frame(width: stripWidth)
        }
    }
}

private struct FilmstripPerforations: View {
    var body: some View {
        Canvas { ctx, size in
            let step: CGFloat = 12.5
            var y: CGFloat = 5
            while y < size.height - 2 {
                for x in [3.5, size.width - 7.0] {
                    let r = CGRect(x: x, y: y, width: 3.5, height: 6)
                    ctx.fill(Path(roundedRect: r, cornerRadius: 1), with: .color(Color.black.opacity(0.55)))
                }
                y += step
            }
        }
    }
}

struct LutLibrarySheet: View {
    @EnvironmentObject var model: MonitorModel
    @Environment(\.dismiss) private var dismiss
    @StateBox private var entries: [LutLibrary.Entry] = []
    var body: some View {
        NavigationStack {
            Group {
                if entries.isEmpty {
                    Text("还没有导入 .cube 文件").foregroundColor(MonitorUI.secondaryText)
                } else {
                    List(entries) { e in
                        Button(e.name) { model.loadUserLut(e, showPanel: false); dismiss() }.foregroundColor(MonitorUI.text)
                    }.scrollContentBackground(.hidden)
                }
            }
            .background(MonitorUI.bg).navigationTitle("已导入的 LUT").navigationBarTitleDisplayMode(.inline)
            .toolbar { ToolbarItem(placement: .cancellationAction) { Button("返回") { dismiss() } } }
            .onAppear { entries = model.lutLibrary.entries() }
        }.preferredColorScheme(.dark)
    }
}

struct LutCreditsSheet: View {
    @Environment(\.dismiss) private var dismiss
    var body: some View {
        NavigationStack {
            ScrollView {
                Text(LutCredits.body).font(.system(size: 12)).foregroundColor(MonitorUI.text).padding(16)
                    .frame(maxWidth: .infinity, alignment: .leading).textSelection(.enabled)
            }
            .background(MonitorUI.bg).navigationTitle("内置 LUT 来源与授权（46 款）").navigationBarTitleDisplayMode(.inline)
            .toolbar { ToolbarItem(placement: .confirmationAction) { Button("返回") { dismiss() } } }
        }.preferredColorScheme(.dark)
    }
}

enum LutCredits {
    static let body = """
    1. abpy / FujifilmCameraProfiles（3 款）
    Classic Neg、Nostalgic Neg、Bleach Bypass
    原始 sRGB LUT（Provia 基准），CC BY-NC-SA 4.0，仅限非商业用途。
    https://github.com/abpy/FujifilmCameraProfiles

    2. YahiaAngelo / Film-Luts · G'MIC / RawTherapee 实测胶片库（16 款）
    富士 X-Trans III（Classic Chrome、PRO Neg. Hi、Velvia、PROVIA、ACROS、ACROS+R）、柯达（Portra 160/400/800、Kodachrome 64、Ektachrome 100VS、2383 印片）、富士 Pro 400H / Superia 400、爱克发 Vista 200、伊尔福 HP5 Plus 400。
    MIT / CC BY-SA 4.0，https://github.com/YahiaAngelo/Film-Luts

    3. OpenShot / Fresh LUTs Rec.709 集合（9 款，CC0）
    尼康 Z 质感增强、日系 400H、落日暖橙、蓝调夜色、复古鎏金、明快鲜彩、冷调院线、电影绿、青橙电影。
    https://github.com/OpenShot/openshot-qt

    4. 技术 Log → Rec.709 还原 LUT（3 款，本应用按公开曲线与矩阵生成，非厂商创意 LUT、非逐机实测校准）
    N-Log、Log3G10、S-Log3。菜单只显示原始 Log 色彩空间；对应的技术 LUT 将各 Log 色彩空间转换为 Rec.709 供监看。曲线/矩阵参考 Nikon N-Log Specification 1.0.0、RED 915-0187 Rev C、Sony S-Log3 公开公式，沿用 OpenCine 的 N-Log / Log3G10 系数。

    4. 本应用原创 SDR 预设（15 款，非相机厂商官方 LUT）
    柔白人像、清冷透白、蜜桃粉白、日系空气感、德味浓郁（徕卡风格）、柔暖人像、清透风景、ASTIA 柔和、PRO Neg. Std、ETERNA 电影、L.ClassicNeo、松下 L.Mono D、GR 负片、GR 正片、GR 高反差黑白，以及内置「无」（数学恒等校准表）。
    """
}
