import SwiftUI

/// 媒体 page: 左侧菜单 | 卡槽选择 | 图像.
/// The root's page rail is the left menu. This view supplies the middle slot column and the
/// right-hand image grid. All three are separate vertical columns on the full page height.
struct LandscapeMediaView: View {
    @EnvironmentObject var model: MonitorModel

    var body: some View {
        GeometryReader { proxy in
            let insets = proxy.safeAreaInsets
            // Same top boundary as the monitor page: on iPad the system status bar (time /
            // battery) is a hard boundary. UIKit's SwiftUI/Gesture safe-area value (10 pt) is
            // smaller than the real 32 pt status bar, so use the window-derived boundary.
            let top = max(insets.top, MonitorAdapt.windowTopInset)
            HStack(spacing: 0) {
                slotColumn(top: top, bottom: insets.bottom)
                    .frame(width: 150 * MonitorAdapt.scale, alignment: .topLeading)
                    .frame(minWidth: 150 * MonitorAdapt.scale, idealWidth: 150 * MonitorAdapt.scale, maxWidth: 150 * MonitorAdapt.scale, maxHeight: .infinity, alignment: .topLeading)
                    .layoutPriority(2)
                    .clipped()
                imageArea(top: top, bottom: insets.bottom)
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
                .font(.system(size: MonitorAdapt.font(15), weight: .semibold))
                .foregroundColor(.white)
                .padding(.horizontal, 14 * MonitorAdapt.scale).padding(.top, top + 14 * MonitorAdapt.scale).padding(.bottom, 10 * MonitorAdapt.scale)
            if model.mediaStorages.isEmpty {
                Text(model.connected ? (model.mediaLoading ? "正在读取卡槽…" : "未发现存储卡") : "未连接相机")
                    .font(.system(size: MonitorAdapt.font(12))).foregroundColor(MonitorUI.secondaryText)
                    .padding(.horizontal, 14 * MonitorAdapt.scale).padding(.top, 4)
                Spacer(minLength: 0)
            } else {
                ScrollView(showsIndicators: false) {
                    VStack(spacing: 6 * MonitorAdapt.scale) {
                        ForEach(Array(model.mediaStorages.enumerated()), id: \.element.id) { index, slot in
                            slotRow(index: index, slot: slot, selected: slot.id == model.mediaStorageId)
                        }
                    }
                    .padding(.horizontal, 8 * MonitorAdapt.scale)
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
        .frame(width: 150 * MonitorAdapt.scale, alignment: .topLeading)
        .frame(maxHeight: .infinity, alignment: .topLeading)
        // Fill below the content's safe-area rectangle via an explicit extended material layer;
        // this is not dependent on GeometryReader gaining height from ignoresSafeArea (Canvas /
        // geometry proposals remain safe-area-sized in the enclosing page ZStack).
        .background(alignment: .top) {
            Rectangle().fill(.regularMaterial).frame(width: 150 * MonitorAdapt.scale)
                .frame(maxHeight: .infinity, alignment: .top)
                // The lane's backdrop runs from the top of the page down to the physical bottom,
                // exactly like the rail. The root TopBoundaryStrip paints the status-bar band on
                // top of it, so the material never leaves a dark gap above the 卡槽选择 column.
                .padding(.bottom, -bottom)
                .ignoresSafeArea(edges: .bottom)
        }
        // Single column separator: one hairline at the column's trailing edge. Earlier this
        // overlay coexisted with a Divider() in the HStack, which produced two parallel 1 pt
        // lines (the operator reported seeing two vertical lines).
        .overlay(alignment: .trailing) {
            Rectangle().fill(MonitorGlass.border).frame(width: 1).frame(maxHeight: .infinity)
                .ignoresSafeArea(edges: .bottom)
        }
    }

    private func slotRow(index: Int, slot: NikonCamera.StorageSlot, selected: Bool) -> some View {
        Button { model.selectMediaStorage(slot.id) } label: {
            VStack(alignment: .leading, spacing: 4) {
                HStack(spacing: 6) {
                    Image(systemName: "sdcard.fill").font(.system(size: MonitorAdapt.font(14), weight: .semibold))
                        .foregroundColor(selected ? MonitorUI.cyan : .white.opacity(0.75))
                    Text("卡 \(index + 1)").font(.system(size: MonitorAdapt.font(14), weight: .semibold))
                        .foregroundColor(selected ? MonitorUI.cyan : .white)
                    Spacer(minLength: 0)
                    if selected {
                        Image(systemName: "checkmark.circle.fill").font(.system(size: MonitorAdapt.font(14)))
                            .foregroundColor(MonitorUI.cyan)
                    }
                }
                if !slot.info.label.isEmpty {
                    Text(slot.info.label).font(.system(size: MonitorAdapt.font(11))).foregroundColor(.white.opacity(0.72))
                        .lineLimit(1).minimumScaleFactor(0.7)
                }
                Text("余 \(MonitorModel.byteText(slot.info.freeBytes)) / \(MonitorModel.byteText(slot.info.totalBytes))")
                    .font(.system(size: MonitorAdapt.font(10))).monospacedDigit().foregroundColor(.white.opacity(0.58))
                    .lineLimit(1).minimumScaleFactor(0.75)
                if let n = slot.info.freeImages {
                    Text("剩余 \(n) 张").font(.system(size: MonitorAdapt.font(10))).foregroundColor(.white.opacity(0.58))
                }
            }
            .padding(.horizontal, 10 * MonitorAdapt.scale).padding(.vertical, 9 * MonitorAdapt.scale)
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
                    Text("图像").font(.system(size: MonitorAdapt.font(16), weight: .semibold)).foregroundColor(.white)
                    if let id = model.mediaStorageId,
                       let index = model.mediaStorages.firstIndex(where: { $0.id == id }) {
                        Text("卡 \(index + 1) · \(model.mediaItems.count) 项")
                            .font(.system(size: MonitorAdapt.font(11))).foregroundColor(MonitorUI.secondaryText)
                    }
                }
                if model.mediaLoading { ProgressView().controlSize(.small).tint(MonitorGlass.cyan) }
                Spacer()
                if !model.mediaNotice.isEmpty {
                    Text(model.mediaNotice).font(.system(size: MonitorAdapt.font(11))).foregroundColor(MonitorUI.secondaryText).lineLimit(1)
                }
                Button { model.refreshMediaLibrary() } label: {
                    Image(systemName: "arrow.clockwise").font(.system(size: MonitorAdapt.font(13), weight: .semibold)).foregroundColor(.white)
                        .frame(width: 36 * MonitorAdapt.scale, height: 36 * MonitorAdapt.scale).contentShape(Circle())
                }
                .buttonStyle(.plain)
                .disabled(!model.connected || model.mediaLoading)
                .accessibilityLabel("刷新媒体列表")
            }
            if model.mediaItems.isEmpty && !model.mediaLoading {
                Spacer()
                Text(model.connected ? "存储卡中没有可显示的文件" : "连接相机后可浏览存储卡中的图像")
                    .font(.system(size: MonitorAdapt.font(12))).foregroundColor(MonitorUI.secondaryText)
                    .frame(maxWidth: .infinity)
                Spacer()
            } else {
                ScrollView(showsIndicators: false) {
                    LazyVGrid(columns: [GridItem(.adaptive(minimum: MonitorAdapt.isPad ? 220 : 130, maximum: MonitorAdapt.isPad ? 330 : 190), spacing: 10 * MonitorAdapt.scale)], alignment: .leading, spacing: 10 * MonitorAdapt.scale) {
                        ForEach(model.mediaItems, id: \.handle) { info in
                            MediaCell(info: info, image: model.mediaThumbnails[info.handle]) {
                                withAnimation(.spring(response: 0.34, dampingFraction: 0.86)) {
                                    model.loadMediaPreview(info)
                                }
                            }
                        }
                    }
                    .padding(.bottom, 12)
                }
            }
        }
        .padding(.horizontal, 16 * MonitorAdapt.scale)
        .padding(.top, top + 10 * MonitorAdapt.scale)
        .padding(.bottom, bottom + 10 * MonitorAdapt.scale)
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
    @EnvironmentObject private var model: MonitorModel
    @Environment(\.mediaZoomNamespace) private var mediaZoomNamespace
    @Namespace private var localZoomNamespace
    let info: Ptp.ObjectInfo
    let image: CGImage?
    let onTap: () -> Void

    private var heroNamespace: Namespace.ID { mediaZoomNamespace ?? localZoomNamespace }

    var body: some View {
        VStack(alignment: .leading, spacing: 4) {
            ZStack {
                RoundedRectangle(cornerRadius: 8).fill(Color.white.opacity(0.06))
                if let image {
                    Image(decorative: image, scale: 1).resizable().scaledToFill()
                        .frame(maxWidth: .infinity).frame(height: 96 * MonitorAdapt.scale).clipShape(RoundedRectangle(cornerRadius: 8))
                } else {
                    Image(systemName: info.isVideo ? "video.fill" : "photo")
                        .font(.system(size: MonitorAdapt.font(22))).foregroundColor(MonitorUI.mutedText)
                        .frame(height: 96 * MonitorAdapt.scale)
                }
                if info.isVideo {
                    Text("VIDEO").font(.system(size: MonitorAdapt.font(8), weight: .bold)).foregroundColor(.white)
                        .padding(.horizontal, 5).padding(.vertical, 2)
                        .background(Capsule().fill(Color.black.opacity(0.6)))
                        .padding(4)
                        .frame(maxWidth: .infinity, maxHeight: .infinity, alignment: .bottomLeading)
                }
            }
            .frame(height: 96 * MonitorAdapt.scale)
            .matchedGeometryEffect(id: "mediaHero-\(info.handle)", in: heroNamespace, isSource: model.mediaPreview == nil)
            .contentShape(Rectangle())
            .onTapGesture(perform: onTap)
            Text(info.name).font(.system(size: MonitorAdapt.font(9), weight: .medium)).foregroundColor(.white)
                .lineLimit(1).truncationMode(.middle)
            Text(MonitorModel.byteText(Int64(info.size))).font(.system(size: MonitorAdapt.font(8.5))).monospacedDigit()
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
    @Environment(\.accessibilityReduceMotion) private var reduceMotion
    @Environment(\.mediaZoomNamespace) private var mediaZoomNamespace
    @Namespace private var localZoomNamespace
    let onClose: () -> Void
    let onSave: () -> Void
    let onShare: () -> Void
    @StateBox private var dragX: CGFloat = 0
    @StateBox private var verticalDrag: CGFloat = 0
    @StateBox private var scale: CGFloat = 1
    @StateBox private var baseScale: CGFloat = 1
    @StateBox private var pan: CGSize = .zero
    @StateBox private var basePan: CGSize = .zero
    @StateBox private var chromeShown = true
    @StateBox private var lastStep = 1
    /// Cross-fade bookkeeping. `retainedImage` is the last fully displayed picture and stays
    /// underneath until the new full resolution image (or a cached photo) is ready.
    @StateBox private var retainedImage: CGImage?
    @StateBox private var incomingOpacity: Double = 1
    @StateBox private var fadeSerial = 0
    @StateBox private var shownImage: CGImage?
    @StateBox private var windowInsets = EdgeInsets()

    private var heroNamespace: Namespace.ID { mediaZoomNamespace ?? localZoomNamespace }
    private var isZoomed: Bool { scale > 1.02 }

    var body: some View {
        GeometryReader { proxy in
            ZStack(alignment: .topLeading) {
                // Photos-style scrim: fades out while the picture is dragged down to dismiss.
                Color.black.opacity(max(0.25, 1 - Double(verticalDrag) / Double(max(1, proxy.size.height)) * 0.8))
                    .ignoresSafeArea()
                if let preview = model.mediaPreview {
                    let photoW = max(1, proxy.size.width - 2 * max(10, windowInsets.leading + 8))
                    let photoH = max(1, proxy.size.height - 64)
                    // Photos-style interactive paging: the neighbour page peeks in from the edge
                    // the finger is moving toward while the current one follows the finger.
                    if abs(dragX) > 2, let neighbour = model.mediaPreviewNeighbourImage(dragX < 0 ? 1 : -1) {
                        stillImage(neighbour)
                            .frame(width: photoW, height: photoH)
                            .scaleEffect(scale)
                            .offset(x: dragX + (dragX < 0 ? proxy.size.width : -proxy.size.width), y: verticalDrag)
                            .frame(width: proxy.size.width, height: proxy.size.height, alignment: .center)
                    }
                    photo(preview)
                        .frame(width: photoW, height: photoH)
                        .scaleEffect(scale * (1 - min(0.25, abs(verticalDrag) / max(1, proxy.size.height) * 0.6)))
                        .offset(x: dragX, y: verticalDrag + pan.height)
                        .offset(x: pan.width)
                        .frame(width: proxy.size.width, height: proxy.size.height, alignment: .center)
                        .contentShape(Rectangle())
                        .gesture(allGestures(proxy))
                        .onTapGesture(count: 2) { toggleZoom(at: CGPoint(x: proxy.size.width / 2, y: proxy.size.height / 2), size: proxy.size) }
                        .onTapGesture { withAnimation(.easeInOut(duration: 0.2)) { chromeShown.toggle() } }
                    if chromeShown { chrome(preview) }
                }
            }
            .frame(maxWidth: .infinity, maxHeight: .infinity)
            .clipped()
        }
        .ignoresSafeArea()
        .onAppear {
            windowInsets = Self.readSafeAreaInsets()
            shownImage = model.mediaPreview?.image
            resetTransform()
        }
        .onChange(of: model.mediaPreview?.id) { _ in
            dragX = 0; verticalDrag = 0; scale = 1; baseScale = 1; pan = .zero; basePan = .zero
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
        .onChange(of: model.mediaPreview == nil) { nilPreview in
            if nilPreview { resetTransform() }
        }
        .accessibilityAddTraits(.isModal)
    }

    private func resetTransform() {
        dragX = 0; verticalDrag = 0; scale = 1; baseScale = 1; pan = .zero; basePan = .zero
        chromeShown = true
    }

    /// Gesture composition:
    /// • at 1× horizontal drag pages to the neighbour (interactive, follows the finger);
    /// • at 1× downward drag dismisses (rubber-banded, spring back if not far enough);
    /// • when zoomed: drag pans, pinch changes the magnification about the pinch centre;
    /// • pinch in from 1× also drives zoom; double tap toggles 1× ↔ 2.5×;
    /// • tapping once hides / shows the chrome (system Photos behaviour).
    private func allGestures(_ proxy: GeometryProxy) -> some Gesture {
        let drag = DragGesture(minimumDistance: 8)
            .onChanged { value in
                if isZoomed {
                    pan = CGSize(width: basePan.width + value.translation.width,
                                 height: basePan.height + value.translation.height)
                } else if abs(value.translation.width) >= abs(value.translation.height) {
                    // Rubber band at the first / last page (no neighbour to pull in).
                    let dir = value.translation.width < 0 ? 1 : -1
                    let hasNeighbour = model.mediaPreviewNeighbourImage(dir) != nil
                    dragX = hasNeighbour ? value.translation.width : value.translation.width / 3
                } else {
                    verticalDrag = value.translation.height
                }
            }
            .onEnded { value in
                if isZoomed { endPan(); return }
                let dx = Double(value.translation.width), dy = Double(value.translation.height)
                if abs(dx) >= abs(dy) {
                    // Photos-style paging: distance or projected velocity; also page when a
                    // short but decisive flick was released.
                    let predicted = Double(value.predictedEndTranslation.width) - dx
                    let shouldPage = abs(dx) > 44 || abs(predicted) > 120
                    if shouldPage {
                        let delta = (dx + predicted) < 0 ? 1 : -1
                        let moved = model.stepMediaPreview(delta)
                        if moved { lastStep = delta }
                    }
                    withAnimation(.spring(response: 0.32, dampingFraction: 0.86)) { dragX = 0 }
                } else {
                    let threshold = Double(proxy.size.height) * 0.16
                    if abs(dy) > threshold || abs(value.predictedEndTranslation.height) > threshold * 1.6 {
                        withAnimation(.easeInOut(duration: reduceMotion ? 0.05 : 0.22)) { verticalDrag = dy < 0 ? -proxy.size.height : proxy.size.height }
                        DispatchQueue.main.asyncAfter(deadline: .now() + 0.2) { onClose() }
                    } else {
                        withAnimation(.spring(response: 0.3, dampingFraction: 0.84)) { verticalDrag = 0 }
                    }
                }
            }
        let pinch = MagnificationGesture()
            .onChanged { value in
                scale = max(1, min(5, baseScale * value))
                if scale <= 1 { basePan = .zero; pan = .zero }
            }
            .onEnded { _ in
                baseScale = scale
                if scale <= 1.02 { withAnimation(.spring(response: 0.3, dampingFraction: 0.86)) { scale = 1; baseScale = 1; pan = .zero; basePan = .zero } }
            }
        return drag.simultaneously(with: pinch)
    }

    private func endPan() {
        basePan = pan
        // Keep a zoomed image from panning completely away (simple clamped freedom like Photos).
        let limit = 300 * max(0, scale - 1)
        pan.width = min(limit, max(-limit, pan.width))
        pan.height = min(limit, max(-limit, pan.height))
        basePan = pan
    }

    private func toggleZoom(at point: CGPoint, size: CGSize) {
        if isZoomed {
            withAnimation(.spring(response: 0.32, dampingFraction: 0.86)) {
                scale = 1; baseScale = 1; pan = .zero; basePan = .zero
            }
        } else {
            withAnimation(.spring(response: 0.32, dampingFraction: 0.86)) {
                scale = 2.5; baseScale = 2.5; pan = .zero; basePan = .zero
            }
        }
    }

    /// Reads real UIKit safe-area insets from the key window. The view's root is full-bleed, so
    /// GeometryReader safeAreaInsets is zero; this is the same source the monitor rails use.
    private static func readSafeAreaInsets() -> EdgeInsets {
        let windows = UIApplication.shared.connectedScenes
            .compactMap { $0 as? UIWindowScene }
            .flatMap { $0.windows }
        guard let window = windows.first(where: { $0.isKeyWindow }) ?? windows.first else { return EdgeInsets() }
        let i = window.safeAreaInsets
        // Top: iPad's UIKit inset can drop to 10 pt after the first layout while the status bar
        // stays 32 pt tall — use the same upper boundary as the monitor / media pages.
        return EdgeInsets(top: max(i.top, MonitorAdapt.windowTopInset),
                          leading: i.left, bottom: i.bottom, trailing: i.right)
    }

    /// Reveal the current photo only when it is ready: cached photos are instant; a remote
    /// load keeps the last complete picture underneath until its full decode arrives.
    private func scheduleIncomingImage() {
        guard let preview = model.mediaPreview else { return }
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
            if let retainedImage {
                stillImage(retainedImage)
            }
            if let image = preview.image {
                stillImage(image)
                    .opacity(incomingOpacity)
                    .matchedGeometryEffect(id: "mediaHero-\(preview.id)", in: heroNamespace)
            } else if let thumb = model.mediaThumbnails[preview.id] {
                // The grid thumbnail is already on screen under the hero transition — draw it
                // (full-bleed fit) while the full-resolution image is still being fetched.
                stillImage(thumb)
                    .opacity(incomingOpacity)
                    .matchedGeometryEffect(id: "mediaHero-\(preview.id)", in: heroNamespace)
            }
            if preview.loading && (preview.image == nil || incomingOpacity < 1 && retainedImage == nil) {
                VStack(spacing: 8) {
                    ProgressView().tint(.white)
                    Text("正在读取…").font(.system(size: MonitorAdapt.font(13), weight: .medium)).foregroundColor(.white)
                }
                .padding(.horizontal, 18).padding(.vertical, 12)
                .background(.ultraThinMaterial, in: RoundedRectangle(cornerRadius: 14))
            } else if !preview.loading && preview.image == nil {
                VStack(spacing: 10) {
                    Image(systemName: "photo").font(.system(size: MonitorAdapt.font(38))).foregroundColor(.white.opacity(0.45))
                    Text(preview.message ?? "无法显示").font(.system(size: MonitorAdapt.font(12))).foregroundColor(.white.opacity(0.86))
                        .multilineTextAlignment(.center).padding(.horizontal, 32)
                }
            }
        }
    }

    @ViewBuilder private func chrome(_ preview: MonitorModel.MediaPreview) -> some View {
        VStack(spacing: 0) {
            HStack(spacing: 10 * MonitorAdapt.scale) {
                Button(action: onClose) {
                    Image(systemName: "xmark").font(.system(size: MonitorAdapt.font(14), weight: .bold)).foregroundColor(.white)
                        .frame(width: 44 * MonitorAdapt.scale, height: 44 * MonitorAdapt.scale)
                        .background(.regularMaterial, in: Circle())
                        .contentShape(Circle())
                }
                .buttonStyle(.plain)
                .accessibilityLabel("关闭全屏预览")
                VStack(alignment: .leading, spacing: 2) {
                    Text(preview.info.name).font(.system(size: MonitorAdapt.font(13), weight: .semibold)).foregroundColor(.white)
                        .lineLimit(1).truncationMode(.middle)
                    if preview.loading {
                        Text("正在读取…").font(.system(size: MonitorAdapt.font(10))).foregroundColor(.white.opacity(0.72)).lineLimit(1)
                    }
                }
                Spacer(minLength: 8)
                if let index = model.mediaPreviewIndex {
                    Text("\(index + 1) / \(model.mediaItems.count)").font(.system(size: MonitorAdapt.font(11), weight: .semibold))
                        .monospacedDigit().foregroundColor(.white)
                        .padding(.horizontal, 9 * MonitorAdapt.scale).frame(height: 28 * MonitorAdapt.scale)
                        .background(.regularMaterial, in: Capsule())
                }
                Spacer(minLength: 8)
                Button(action: onSave) { Label("保存到相册", systemImage: "square.and.arrow.down") }
                    .buttonStyle(.borderedProminent).controlSize(MonitorAdapt.isPad ? .regular : .small)
                    .disabled(preview.shareData == nil || preview.loading)
                    .accessibilityHint("直接存入系统照片，无需再次选择")
                Button(action: onShare) { Label("共享", systemImage: "square.and.arrow.up") }
                    .buttonStyle(.bordered).controlSize(MonitorAdapt.isPad ? .regular : .small)
                    .disabled(preview.shareData == nil || preview.loading)
                    .accessibilityHint("打开系统共享表单：隔空投送、存储到文件、发送给其他 App")
            }
            .padding(.horizontal, 20 * MonitorAdapt.scale)
            .padding(.top, windowInsets.top + 10)
            .padding(.bottom, 8 * MonitorAdapt.scale)
            Spacer(minLength: 0)
            HStack(spacing: 14 * MonitorAdapt.scale) {
                Button { model.stepMediaPreview(-1) } label: {
                    Label("上一张", systemImage: "chevron.left")
                }
                .buttonStyle(.bordered).controlSize(MonitorAdapt.isPad ? .large : .regular)
                .disabled(model.mediaPreviewIndex == nil || (model.mediaPreviewIndex ?? 0) <= 0)
                .accessibilityLabel("上一张照片")
                Text(preview.info.isVideo ? "视频" : "照片")
                    .font(.system(size: MonitorAdapt.font(11), weight: .semibold)).foregroundColor(.white.opacity(0.65))
                Button { model.stepMediaPreview(1) } label: {
                    Label("下一张", systemImage: "chevron.right")
                }
                .buttonStyle(.bordered).controlSize(MonitorAdapt.isPad ? .large : .regular)
                .disabled(model.mediaPreviewIndex == nil || (model.mediaPreviewIndex ?? 0) + 1 >= model.mediaItems.count)
                .accessibilityLabel("下一张照片")
            }
            .padding(.bottom, windowInsets.bottom + 8)
        }
        .padding(.leading, max(windowInsets.leading, 0))
        .padding(.trailing, max(windowInsets.trailing, 0))
        .transition(.opacity)
    }
}
