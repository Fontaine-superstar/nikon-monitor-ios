import SwiftUI

/// 媒体 page: thumbnails of the files on the camera card (newest first). Tapping a still loads a
/// larger preview; videos and RAW report their size. Requires a connected camera.
struct LandscapeMediaView: View {
    @EnvironmentObject var model: MonitorModel

    var body: some View {
        GeometryReader { proxy in
            let insets = proxy.safeAreaInsets
            ZStack(alignment: .topLeading) {
                MonitorUI.bg.ignoresSafeArea()
                VStack(alignment: .leading, spacing: 8) {
                    HStack(spacing: 8) {
                        Text("媒体 · 存储卡中的图像").font(.system(size: 13, weight: .bold)).foregroundColor(.white)
                        if model.mediaLoading { ProgressView().controlSize(.small).tint(MonitorGlass.cyan) }
                        Spacer()
                        if !model.mediaNotice.isEmpty {
                            Text(model.mediaNotice).font(.system(size: 11)).foregroundColor(MonitorUI.secondaryText).lineLimit(1)
                        }
                        Button { model.refreshMediaLibrary() } label: {
                            Image(systemName: "arrow.clockwise").font(.system(size: 13, weight: .semibold)).foregroundColor(.white)
                                .frame(width: 30, height: 30).contentShape(Circle())
                        }
                        .buttonStyle(.plain)
                        .disabled(!model.connected || model.mediaLoading)
                        .accessibilityLabel("刷新媒体列表")
                    }
                    // Dual-slot bodies list two cards; show a switcher only when there is a choice.
                    if model.mediaStorages.count > 1 {
                        HStack(spacing: 6) {
                            ForEach(Array(model.mediaStorages.enumerated()), id: \.element.id) { index, slot in
                                let selected = slot.id == model.mediaStorageId
                                Button { model.selectMediaStorage(slot.id) } label: {
                                    Text(MediaStorageChip.title(index: index, slot: slot))
                                        .font(.system(size: 11, weight: .semibold))
                                        .foregroundColor(selected ? MonitorUI.cyan : MonitorUI.text)
                                        .lineLimit(1)
                                        .padding(.horizontal, 10).frame(height: 26)
                                        .background(
                                            Capsule().fill(selected ? MonitorUI.cyan.opacity(0.18) : Color.white.opacity(0.07))
                                        )
                                        .overlay(
                                            Capsule().stroke(selected ? MonitorUI.cyan.opacity(0.7) : Color.white.opacity(0.15), lineWidth: 1)
                                        )
                                }
                                .buttonStyle(.plain)
                                .disabled(model.mediaLoading)
                                .accessibilityLabel("存储卡 \(index + 1)：\(slot.info.label)")
                                .accessibilityAddTraits(selected ? .isSelected : [])
                            }
                            Spacer(minLength: 0)
                        }
                    }
                    if model.mediaItems.isEmpty && !model.mediaLoading {
                        Spacer()
                        Text(model.connected ? "存储卡中没有可显示的文件" : "连接相机后可浏览存储卡中的图像")
                            .font(.system(size: 12)).foregroundColor(MonitorUI.secondaryText)
                            .frame(maxWidth: .infinity)
                        Spacer()
                    } else {
                        ScrollView(showsIndicators: false) {
                            LazyVGrid(columns: [GridItem(.adaptive(minimum: 104, maximum: 150), spacing: 8)], spacing: 8) {
                                ForEach(model.mediaItems, id: \.handle) { info in
                                    MediaCell(info: info, image: model.mediaThumbnails[info.handle]) {
                                        model.loadMediaPreview(info)
                                    }
                                }
                            }
                            .padding(.bottom, 8)
                        }
                    }
                }
                .padding(.horizontal, 14)
                .padding(.top, insets.top + 10)
                .padding(.bottom, insets.bottom + 10)
                if let preview = model.mediaPreview {
                    MediaPreviewOverlay(preview: preview) { model.closeMediaPreview() }
                        .zIndex(10)
                }
            }
        }
        .onAppear { if model.mediaItems.isEmpty { model.refreshMediaLibrary() } }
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

struct MediaPreviewOverlay: View {
    let preview: MonitorModel.MediaPreview
    let onClose: () -> Void

    var body: some View {
        ZStack(alignment: .topTrailing) {
            Color.black.opacity(0.86).ignoresSafeArea()
                .contentShape(Rectangle())
                .onTapGesture(perform: onClose)
            VStack(spacing: 8) {
                if let image = preview.image, !preview.loading {
                    Image(decorative: image, scale: 1).resizable().scaledToFit()
                        .frame(maxWidth: .infinity, maxHeight: .infinity)
                } else if preview.loading {
                    ProgressView().tint(MonitorGlass.cyan)
                    Text("正在读取…").font(.system(size: 12)).foregroundColor(.white)
                }
                if let message = preview.message, !message.isEmpty {
                    Text(message).font(.system(size: 11)).foregroundColor(.white.opacity(0.85)).multilineTextAlignment(.center)
                        .padding(.horizontal, 20)
                }
                Text(preview.info.name).font(.system(size: 10)).foregroundColor(MonitorUI.secondaryText)
            }
            .padding(.horizontal, 24).padding(.vertical, 40)
            .frame(maxWidth: .infinity, maxHeight: .infinity)
            Button(action: onClose) {
                Image(systemName: "xmark").font(.system(size: 13, weight: .bold)).foregroundColor(.white)
                    .frame(width: 34, height: 34)
                    .background(Circle().fill(Color.black.opacity(0.55)))
                    .contentShape(Circle())
            }
            .buttonStyle(.plain)
            .padding(12)
            .accessibilityLabel("关闭预览")
        }
    }
}
