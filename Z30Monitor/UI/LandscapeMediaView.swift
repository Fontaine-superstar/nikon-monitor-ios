import SwiftUI

/// 媒体 page: 左侧菜单 | 卡槽选择 | 图像.
/// The root's page rail is the left menu. This view supplies the middle slot column and the
/// right-hand image grid. All three are separate vertical columns on the full page height.
struct LandscapeMediaView: View {
    @EnvironmentObject var model: MonitorModel

    var body: some View {
        GeometryReader { proxy in
            let insets = proxy.safeAreaInsets
            HStack(spacing: 0) {
                slotColumn(top: insets.top, bottom: insets.bottom)
                    .frame(width: 150, alignment: .topLeading)
                    .frame(minWidth: 150, idealWidth: 150, maxWidth: 150, maxHeight: .infinity, alignment: .topLeading)
                    .layoutPriority(2)
                    .clipped()
                Divider().overlay(MonitorGlass.border).frame(width: 1)
                imageArea(top: insets.top, bottom: insets.bottom)
                    .frame(maxWidth: .infinity, maxHeight: .infinity)
            }
            .background(MonitorUI.bg.ignoresSafeArea())
        }
        // The media workspace owns the bottom safe-area strip too. Previously the HStack ended
        // at the bottom guide, clipping the material lane and leaving a dark rectangular notch
        // under the card-slot column. The per-column geometry still uses proxy.safeAreaInsets
        // to keep text and controls clear of the Home indicator.
        .ignoresSafeArea(edges: .bottom)
        .onAppear { if model.mediaItems.isEmpty { model.refreshMediaLibrary() } }
        // Full-screen viewer and system share sheet are hosted at root / below. The grid area
        // here never presents a bordered or floating preview: opening an image covers the display.
        .sheet(isPresented: Binding(get: { model.mediaShareURL != nil },
                                    set: { if !$0 { model.discardMediaShareFile() } })) {
            if let url = model.mediaShareURL { ShareSheet(items: [url]) }
        }
    }

    // MARK: - Middle column: card slots

    /// 卡槽选择: one selectable row per inserted card. It shows the card number, volume label and
    /// free/total capacity. When a card is selected the right column lists only that card.
    /// The native `.regularMaterial` column provides a clear separation from the page bg while
    /// keeping iOS system contrast and Dynamic Type labels; touch targets are at least 52 pt.
    private func slotColumn(top: CGFloat, bottom: CGFloat) -> some View {
        VStack(alignment: .leading, spacing: 0) {
            Text("卡槽选择")
                .font(.system(size: 15, weight: .semibold))
                .foregroundColor(.white)
                .padding(.horizontal, 14).padding(.top, top + 14).padding(.bottom, 10)
            if model.mediaStorages.isEmpty {
                Text(model.connected ? (model.mediaLoading ? "正在读取卡槽…" : "未发现存储卡") : "未连接相机")
                    .font(.system(size: 12)).foregroundColor(MonitorUI.secondaryText)
                    .padding(.horizontal, 14).padding(.top, 4)
                Spacer(minLength: 0)
            } else {
                ScrollView(showsIndicators: false) {
                    VStack(spacing: 6) {
                        ForEach(Array(model.mediaStorages.enumerated()), id: \.element.id) { index, slot in
                            slotRow(index: index, slot: slot, selected: slot.id == model.mediaStorageId)
                        }
                    }
                    .padding(.horizontal, 8)
                }
            }
        }
        // The lower card-selection column is a fixed 150 pt lane. Make every layer (header,
        // loading placeholder, slot rows, scroll area, material backdrop and trailing hairline)
        // take that one width from the start, so the gray strip never grows/shrinks after the
        // asynchronous card lookup fills it. Remaining width belongs to the image lane only.
        // Let the material lane run through the bottom safe area too. Without this, the
        // slot column ended at the safe-area guide and left a short dark rectangle beneath it
        // while the page background (not the selected-slot material) showed through.
        .frame(width: 150, alignment: .topLeading)
        .frame(maxHeight: .infinity, alignment: .topLeading)
        // Fill below the content's safe-area rectangle via an explicit extended material layer;
        // this is not dependent on GeometryReader gaining height from ignoresSafeArea (Canvas /
        // geometry proposals remain safe-area-sized in the enclosing page ZStack).
        .background(alignment: .top) {
            Rectangle().fill(.regularMaterial).frame(width: 150)
                .frame(maxHeight: .infinity, alignment: .top)
                .padding(.bottom, -bottom)
                .ignoresSafeArea(edges: .bottom)
        }
        .overlay(alignment: .trailing) {
            Rectangle().fill(MonitorGlass.border).frame(width: 1).frame(maxHeight: .infinity)
                .ignoresSafeArea(edges: .bottom)
        }
    }

    private func slotRow(index: Int, slot: NikonCamera.StorageSlot, selected: Bool) -> some View {
        Button { model.selectMediaStorage(slot.id) } label: {
            VStack(alignment: .leading, spacing: 4) {
                HStack(spacing: 6) {
                    Image(systemName: "sdcard.fill").font(.system(size: 14, weight: .semibold))
                        .foregroundColor(selected ? MonitorUI.cyan : .white.opacity(0.75))
                    Text("卡 \(index + 1)").font(.system(size: 14, weight: .semibold))
                        .foregroundColor(selected ? MonitorUI.cyan : .white)
                    Spacer(minLength: 0)
                    if selected {
                        Image(systemName: "checkmark.circle.fill").font(.system(size: 14))
                            .foregroundColor(MonitorUI.cyan)
                    }
                }
                if !slot.info.label.isEmpty {
                    Text(slot.info.label).font(.system(size: 11)).foregroundColor(.white.opacity(0.72))
                        .lineLimit(1).minimumScaleFactor(0.7)
                }
                Text("余 \(MonitorModel.byteText(slot.info.freeBytes)) / \(MonitorModel.byteText(slot.info.totalBytes))")
                    .font(.system(size: 10)).monospacedDigit().foregroundColor(.white.opacity(0.58))
                    .lineLimit(1).minimumScaleFactor(0.75)
                if let n = slot.info.freeImages {
                    Text("剩余 \(n) 张").font(.system(size: 10)).foregroundColor(.white.opacity(0.58))
                }
            }
            .padding(.horizontal, 10).padding(.vertical, 9)
            .frame(maxWidth: .infinity, alignment: .leading)
            .background(
                RoundedRectangle(cornerRadius: 12, style: .continuous)
                    .fill(selected ? MonitorUI.cyan.opacity(0.14) : Color.white.opacity(0.04))
            )
            .overlay(
                RoundedRectangle(cornerRadius: 12, style: .continuous)
                    .stroke(selected ? MonitorUI.cyan.opacity(0.55) : Color.clear, lineWidth: 1)
            )
            .contentShape(RoundedRectangle(cornerRadius: 12, style: .continuous))
        }
        .buttonStyle(.plain)
        .disabled(model.mediaLoading)
        .accessibilityLabel("存储卡 \(index + 1)，\(slot.info.label)")
        .accessibilityAddTraits(selected ? .isSelected : [])
    }

    // MARK: - Right column: images

    private func imageArea(top: CGFloat, bottom: CGFloat) -> some View {
        VStack(alignment: .leading, spacing: 8) {
            HStack(spacing: 8) {
                VStack(alignment: .leading, spacing: 1) {
                    Text("图像").font(.system(size: 16, weight: .semibold)).foregroundColor(.white)
                    if let id = model.mediaStorageId,
                       let index = model.mediaStorages.firstIndex(where: { $0.id == id }) {
                        Text("卡 \(index + 1) · \(model.mediaItems.count) 项")
                            .font(.system(size: 11)).foregroundColor(MonitorUI.secondaryText)
                    }
                }
                if model.mediaLoading { ProgressView().controlSize(.small).tint(MonitorGlass.cyan) }
                Spacer()
                if !model.mediaNotice.isEmpty {
                    Text(model.mediaNotice).font(.system(size: 11)).foregroundColor(MonitorUI.secondaryText).lineLimit(1)
                }
                Button { model.refreshMediaLibrary() } label: {
                    Image(systemName: "arrow.clockwise").font(.system(size: 13, weight: .semibold)).foregroundColor(.white)
                        .frame(width: 36, height: 36).contentShape(Circle())
                }
                .buttonStyle(.plain)
                .disabled(!model.connected || model.mediaLoading)
                .accessibilityLabel("刷新媒体列表")
            }
            if model.mediaItems.isEmpty && !model.mediaLoading {
                Spacer()
                Text(model.connected ? "存储卡中没有可显示的文件" : "连接相机后可浏览存储卡中的图像")
                    .font(.system(size: 12)).foregroundColor(MonitorUI.secondaryText)
                    .frame(maxWidth: .infinity)
                Spacer()
            } else {
                ScrollView(showsIndicators: false) {
                    LazyVGrid(columns: [GridItem(.adaptive(minimum: 130, maximum: 190), spacing: 10)], alignment: .leading, spacing: 10) {
                        ForEach(model.mediaItems, id: \.handle) { info in
                            MediaCell(info: info, image: model.mediaThumbnails[info.handle]) {
                                model.loadMediaPreview(info)
                            }
                        }
                    }
                    .padding(.bottom, 12)
                }
            }
        }
        .padding(.horizontal, 16)
        .padding(.top, top + 10)
        .padding(.bottom, bottom + 10)
        .frame(maxWidth: .infinity, maxHeight: .infinity, alignment: .topLeading)
    }
}

/// Short label for a card-slot switch chip: "卡 1", plus the volume label when the body reports
/// one (e.g. "卡 1 · NIKON Z 256GB").
enum MediaStorageChip {
    static func title(index: Int, slot: NikonCamera.StorageSlot) -> String {
        let label = slot.info.label.trimmingCharacters(in: .whitespacesAndNewlines)
        return label.isEmpty ? "卡 \(index + 1)" : "卡 \(index + 1) · \(label)"
    }
}

struct MediaCell: View {
    let info: Ptp.ObjectInfo
    let image: CGImage?
    let onTap: () -> Void

    var body: some View {
        VStack(alignment: .leading, spacing: 4) {
            ZStack {
                RoundedRectangle(cornerRadius: 8).fill(Color.white.opacity(0.06))
                if let image {
                    Image(decorative: image, scale: 1).resizable().scaledToFill()
                        .frame(maxWidth: .infinity).frame(height: 96).clipShape(RoundedRectangle(cornerRadius: 8))
                } else {
                    Image(systemName: info.isVideo ? "video.fill" : "photo")
                        .font(.system(size: 22)).foregroundColor(MonitorUI.mutedText)
                        .frame(height: 96)
                }
                if info.isVideo {
                    Text("VIDEO").font(.system(size: 8, weight: .bold)).foregroundColor(.white)
                        .padding(.horizontal, 5).padding(.vertical, 2)
                        .background(Capsule().fill(Color.black.opacity(0.6)))
                        .padding(4)
                        .frame(maxWidth: .infinity, maxHeight: .infinity, alignment: .bottomLeading)
                }
            }
            .frame(height: 96)
            .contentShape(Rectangle())
            .onTapGesture(perform: onTap)
            Text(info.name).font(.system(size: 9, weight: .medium)).foregroundColor(.white)
                .lineLimit(1).truncationMode(.middle)
            Text(MonitorModel.byteText(Int64(info.size))).font(.system(size: 8.5)).monospacedDigit()
                .foregroundColor(MonitorUI.secondaryText)
        }
        .accessibilityElement(children: .ignore)
        .accessibilityLabel("\(info.name)，\(info.isVideo ? "视频" : "照片")")
    }
}

/// True full-screen camera-photo viewer hosted once at the ContentView root.
///
/// It deliberately has NO `.id(preview.id)` on itself: switching photos updates `model.mediaPreview`
/// inside this single stable view. The original implementation rebuilt the whole overlay for each
/// photo id; combined with the root `.animation(value: mediaPreview?.id)`, every swipe inserted a
/// fresh modal over the old one (the duplicated image and non-working close button). Only the
/// picture layer below is keyed by the photo id, so only that layer slides/fades on a page change.
struct MediaPreviewOverlay: View {
    @EnvironmentObject var model: MonitorModel
    let onClose: () -> Void
    let onSave: () -> Void
    let onShare: () -> Void
    @StateBox private var dragX: CGFloat = 0
    @StateBox private var lastStep = 1
    @StateBox private var frameSize = CGSize.zero
    /// Cross-fade bookkeeping. `retainedImage` is the last fully displayed picture and stays
    /// underneath until the new full resolution image (or a cached photo) is ready. Keeping it
    /// here avoids the flash to an intermediate thumbnail / empty black canvas while paging, and
    /// lets the thumbnail → full image upgrade use the same opacity animation.
    @StateBox private var retainedImage: CGImage?
    @StateBox private var incomingOpacity: Double = 1
    @StateBox private var fadeSerial = 0
    @StateBox private var shownImage: CGImage?
    /// UIKit window safe area, including the Dynamic Island / notch side gutter and home
    /// indicator. The root ignores the safe area for its black canvas, so SwiftUI reports zero
    /// insets here; the controls below must use the actual key-window insets instead.
    @StateBox private var windowInsets = EdgeInsets()

    var body: some View {
        GeometryReader { proxy in
            ZStack(alignment: .topLeading) {
                // Edge-to-edge black photo canvas (allowed to fill the screen); only controls
                // respect the notch and Home indicator via windowInsets.
                Color.black.ignoresSafeArea()
                if let preview = model.mediaPreview {
                    photo(preview)
                        .frame(width: max(1, proxy.size.width - 2 * max(10, windowInsets.leading + 8)),
                               height: max(1, proxy.size.height - 64))
                        .offset(x: dragX)
                        .frame(width: proxy.size.width, height: proxy.size.height, alignment: .center)
                        .gesture(pageDrag)
                    chrome(preview)
                }
            }
            .frame(maxWidth: .infinity, maxHeight: .infinity)
        }
        .ignoresSafeArea()
        .onAppear {
            windowInsets = Self.readSafeAreaInsets()
            shownImage = model.mediaPreview?.image
        }
        .onChange(of: model.mediaPreview?.id) { _ in
            // A new item starts at rest. Retain the previous picture underneath while the new
            // one loads. No new thumbnail, empty canvas or loading label is painted over it.
            dragX = 0
            retainedImage = shownImage
            incomingOpacity = retainedImage == nil ? 1 : 0
            scheduleIncomingImage()
        }
        .onChange(of: model.mediaPreview?.loading) { loading in
            if loading == false { scheduleIncomingImage() }
        }
        .onChange(of: model.mediaPreview?.image.map { ObjectIdentifier($0) }) { _ in
            scheduleIncomingImage()
        }
        .accessibilityAddTraits(.isModal)
    }

    /// Reads real UIKit safe-area insets from the key window. The view's root is full-bleed, so
    /// GeometryReader safeAreaInsets is zero; this is the same source the monitor rails use.
    private static func readSafeAreaInsets() -> EdgeInsets {
        let windows = UIApplication.shared.connectedScenes
            .compactMap { $0 as? UIWindowScene }
            .flatMap { $0.windows }
        guard let window = windows.first(where: { $0.isKeyWindow }) ?? windows.first else { return EdgeInsets() }
        let i = window.safeAreaInsets
        return EdgeInsets(top: i.top, leading: i.left, bottom: i.bottom, trailing: i.right)
    }

    private var pageDrag: some Gesture {
        DragGesture(minimumDistance: 12)
            .onChanged { value in dragX = value.translation.width }
            .onEnded { value in
                let dx = Double(value.translation.width)
                let dy = Double(value.translation.height)
                // OpenCine MonitorPhotoPageSwipe thresholds: 60 pt and |dx| > 1.5·|dy|.
                let pages = abs(dx) >= 60 && abs(dx) > abs(dy) * 1.5
                guard pages else {
                    withAnimation(.spring(response: 0.26, dampingFraction: 0.82)) { dragX = 0 }
                    return
                }
                let delta = dx < 0 ? 1 : -1
                // Change the preview inside the SAME overlay instance (never `.id` the pager).
                let moved = model.stepMediaPreview(delta)
                if moved { lastStep = delta }
                withAnimation(.snappy(duration: 0.34)) { dragX = 0 }
            }
    }

    /// Reveal the current photo only when it is ready: cached photos are instant; a remote
    /// load keeps the last complete picture underneath until its full decode arrives. Opacity
    /// is animated explicitly (0 → 1, 0.28 s ease-in-out), so paging does not jump through a
    /// low-resolution thumbnail. The leading/trailing edge never contributes a brand-new modal.
    private func scheduleIncomingImage() {
        guard let preview = model.mediaPreview else { return }
        // Invalidate *all* earlier callbacks before any early return. Otherwise the scheduled
        // cleanup from an older image could clear the retained background during a newer load.
        fadeSerial &+= 1
        if preview.loading && retainedImage != nil { return }
        if !preview.loading, retainedImage == nil, let shownImage, shownImage !== preview.image {
            retainedImage = shownImage
            incomingOpacity = 0
        }
        let serial = fadeSerial
        DispatchQueue.main.async {
            guard serial == fadeSerial, let current = model.mediaPreview else { return }
            if retainedImage != nil {
                withAnimation(.easeInOut(duration: 0.28)) { incomingOpacity = 1 }
            } else {
                incomingOpacity = 1
            }
            let finish = DispatchWorkItem { [serial] in
                guard serial == fadeSerial else { return }
                if !current.loading, let full = current.image { shownImage = full }
                DispatchQueue.main.asyncAfter(deadline: .now() + 0.30) {
                    guard serial == fadeSerial else { return }
                    retainedImage = nil
                }
            }
            DispatchQueue.main.asyncAfter(deadline: .now() + 0.29, execute: finish)
        }
    }

    private func stillImage(_ image: CGImage) -> some View {
        Image(decorative: image, scale: 1).resizable().scaledToFit()
            .frame(maxWidth: .infinity, maxHeight: .infinity)
            .clipShape(RoundedRectangle(cornerRadius: 4, style: .continuous))
    }

    @ViewBuilder private func photo(_ preview: MonitorModel.MediaPreview) -> some View {
        ZStack {
            // The previous complete image is a sole background layer until fade-out finishes.
            if let retainedImage {
                stillImage(retainedImage)
            }
            if let image = preview.image {
                stillImage(image)
                    .opacity(incomingOpacity)
                    // When a thumbnail arrives first (new photo in flight) we intentionally keep
                    // opacity at zero behind the retained picture; when decoding completes the
                    // same layer is revealed in a single smooth cross-fade.
            }
            if preview.loading && (preview.image == nil || incomingOpacity < 1 && retainedImage == nil) {
                VStack(spacing: 8) {
                    ProgressView().tint(.white)
                    Text("正在读取…").font(.system(size: 13, weight: .medium)).foregroundColor(.white)
                }
                .padding(.horizontal, 18).padding(.vertical, 12)
                .background(.ultraThinMaterial, in: RoundedRectangle(cornerRadius: 14))
            } else if !preview.loading && preview.image == nil {
                VStack(spacing: 10) {
                    Image(systemName: "photo").font(.system(size: 38)).foregroundColor(.white.opacity(0.45))
                    Text(preview.message ?? "无法显示").font(.system(size: 12)).foregroundColor(.white.opacity(0.86))
                        .multilineTextAlignment(.center).padding(.horizontal, 32)
                }
            }
        }
    }

    @ViewBuilder private func chrome(_ preview: MonitorModel.MediaPreview) -> some View {
        VStack(spacing: 0) {
            HStack(spacing: 10) {
                Button(action: onClose) {
                    Image(systemName: "xmark").font(.system(size: 14, weight: .bold)).foregroundColor(.white)
                        .frame(width: 44, height: 44)
                        .background(.regularMaterial, in: Circle())
                        .contentShape(Circle())
                }
                .buttonStyle(.plain)
                .accessibilityLabel("关闭全屏预览")
                VStack(alignment: .leading, spacing: 2) {
                    Text(preview.info.name).font(.system(size: 13, weight: .semibold)).foregroundColor(.white)
                        .lineLimit(1).truncationMode(.middle)
                    if preview.loading {
                        Text("正在读取…").font(.system(size: 10)).foregroundColor(.white.opacity(0.72)).lineLimit(1)
                    }
                }
                Spacer(minLength: 8)
                if let index = model.mediaPreviewIndex {
                    Text("\(index + 1) / \(model.mediaItems.count)").font(.system(size: 11, weight: .semibold))
                        .monospacedDigit().foregroundColor(.white)
                        .padding(.horizontal, 9).frame(height: 28)
                        .background(.regularMaterial, in: Capsule())
                }
                Spacer(minLength: 8)
                Button(action: onSave) { Label("保存到相册", systemImage: "square.and.arrow.down") }
                    .buttonStyle(.borderedProminent).controlSize(.small)
                    .disabled(preview.shareData == nil || preview.loading)
                    .accessibilityHint("直接存入系统照片，无需再次选择")
                Button(action: onShare) { Label("共享", systemImage: "square.and.arrow.up") }
                    .buttonStyle(.bordered).controlSize(.small)
                    .disabled(preview.shareData == nil || preview.loading)
                    .accessibilityHint("打开系统共享表单：隔空投送、存储到文件、发送给其他 App")
            }
            .padding(.horizontal, 20)
            .padding(.top, windowInsets.top + 10)
            .padding(.bottom, 8)
            Spacer(minLength: 0)
            HStack(spacing: 14) {
                Button { model.stepMediaPreview(-1) } label: {
                    Label("上一张", systemImage: "chevron.left")
                }
                .buttonStyle(.bordered).controlSize(.regular)
                .disabled(model.mediaPreviewIndex == nil || (model.mediaPreviewIndex ?? 0) <= 0)
                .accessibilityLabel("上一张照片")
                Text(preview.info.isVideo ? "视频" : "照片")
                    .font(.system(size: 11, weight: .semibold)).foregroundColor(.white.opacity(0.65))
                Button { model.stepMediaPreview(1) } label: {
                    Label("下一张", systemImage: "chevron.right")
                }
                .buttonStyle(.bordered).controlSize(.regular)
                .disabled(model.mediaPreviewIndex == nil || (model.mediaPreviewIndex ?? 0) + 1 >= model.mediaItems.count)
                .accessibilityLabel("下一张照片")
            }
            .padding(.bottom, windowInsets.bottom + 8)
        }
        // Controls stay inside the notch gutter on both sides and above the Home indicator.
        // The black photo canvas itself still fills edge-to-edge.
        .padding(.leading, max(windowInsets.leading, 0))
        .padding(.trailing, max(windowInsets.trailing, 0))
    }

}
