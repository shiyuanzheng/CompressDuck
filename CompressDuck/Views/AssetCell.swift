import SwiftUI
import Photos

/// 素材网格单元格（对齐 VideoDuck）：
/// 满贴正方形缩略图 + 右下大小/时长角标 + 左上"-X%"已压缩角标 + 选中黄框右上✓
struct AssetCell: View {
    let asset: PHAsset
    let size: Int64?
    let index: Int?
    let isSelected: Bool
    let compressMark: Double?
    let onTap: () -> Void

    @State private var image: UIImage?
    @State private var loadedKey: String = ""

    private let gridSide: CGFloat = 130

    var body: some View {
        Button {
            DuckFeedback.selection()
            onTap()
        } label: {
            ZStack(alignment: .bottomTrailing) {
                baseImage
                    .frame(width: gridSide, height: gridSide)
                    .clipped()
                HStack(alignment: .bottom) {
                    compressBadge
                    Spacer()
                    durationBadge
                    sizeBadge
                }
                selectionOverlay
            }
            .contentShape(Rectangle())
        }
        .buttonStyle(.plain)
        .accessibilityLabel(asset.mediaType == .video ? "视频，\(size.map { Fmt.bytesShort($0) } ?? "")" : "照片，\(size.map { Fmt.bytesShort($0) } ?? "")")
        .accessibilityAddTraits(isSelected ? .isSelected : [])
        .task(id: asset.localIdentifier) { loadImage() }
    }

    private var baseImage: some View {
        ZStack {
            Rectangle().fill(Color(.systemFill))
            if let image {
                Image(uiImage: image)
                    .resizable()
                    .scaledToFill()
            } else {
                Image(systemName: asset.mediaType == .video ? "video.fill" : "photo")
                    .font(.system(size: 22))
                    .foregroundStyle(.white.opacity(0.75))
            }
        }
    }

    /// 左上：已压缩标记（VideoDuck 的 -76% 紫角标）
    @ViewBuilder
    private var compressBadge: some View {
        if let mark = compressMark, mark > 0.05 {
            Text("-\(Int(mark * 100))%")
                .font(.system(size: 12, weight: .bold).monospacedDigit())
                .foregroundStyle(.white)
                .padding(.horizontal, 7)
                .padding(.vertical, 3)
                .background(Capsule().fill(Color(red: 0.42, green: 0.25, blue: 0.9)))
        }
    }

    /// 左下：视频时长
    @ViewBuilder
    private var durationBadge: some View {
        if asset.mediaType == .video && asset.duration > 0.5 {
            Text(Fmt.durationShort(asset.duration))
                .font(.system(size: 12, weight: .semibold).monospacedDigit())
                .foregroundStyle(.white)
                .padding(.horizontal, 7)
                .padding(.vertical, 3)
                .background(Capsule().fill(Color.black.opacity(0.55)))
        }
    }

    /// 右下：文件大小
    @ViewBuilder
    private var sizeBadge: some View {
        if let size, size > 0 {
            Text(Fmt.bytesShort(size))
                .font(.system(size: 12, weight: .semibold).monospacedDigit())
                .foregroundStyle(.white)
                .padding(.horizontal, 7)
                .padding(.vertical, 3)
                .background(Capsule().fill(Color.black.opacity(0.55)))
        }
    }

    @ViewBuilder
    private var selectionOverlay: some View {
        if isSelected {
            ZStack(alignment: .topTrailing) {
                RoundedRectangle(cornerRadius: 3)
                    .strokeBorder(Duck.primary, lineWidth: 4)
                Image(systemName: "checkmark.circle.fill")
                    .font(.system(size: 22, weight: .bold))
                    .foregroundStyle(Duck.primary)
                    .shadow(color: .black.opacity(0.4), radius: 2)
                    .padding(6)
            }
        }
    }

    private func loadImage() {
        let key = asset.localIdentifier
        guard loadedKey != key else { return }
        loadedKey = key
        image = nil
        let scale = UIScreen.main.scale
        let side = Int(gridSide * scale)
        MediaLibrary.thumbnail(asset: asset, pixelSize: CGSize(width: side, height: side)) { img in
            Task { @MainActor in
                if loadedKey == key, let img {
                    image = img
                }
            }
        }
    }
}
