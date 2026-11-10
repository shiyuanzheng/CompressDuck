import SwiftUI
import Photos

/// 素材网格单元格（对齐 VideoDuck）：满贴正方形缩略图，方图不裁人、景图裁中心
/// —— 缩略图按"目标宽=格宽、高=格宽"的方形像素请求，PHImageManager 已按此尺寸
///    输出，cell 内 scaledToFill 不会产生二次裁切变形；竖图不会只剩半张脸。
struct AssetCell: View {
    let asset: PHAsset
    let size: Int64?
    let index: Int?
    let isSelected: Bool
    let onTap: () -> Void

    @State private var image: UIImage?
    @State private var loadedKey: String = ""

    private let gridSide: CGFloat = 130

    var body: some View {
        Button(action: onTap) {
            ZStack(alignment: .bottomTrailing) {
                baseImage
                    .frame(width: gridSide, height: gridSide)
                    .clipped()
                sizeBadge
                selectionOverlay
            }
            .contentShape(Rectangle())
        }
        .buttonStyle(.plain)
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

    private var sizeBadge: some View {
        Group {
            if let size, size > 0 {
                Text(Fmt.bytesShort(size))
                    .font(.system(size: 12, weight: .semibold).monospacedDigit())
                    .foregroundStyle(.white)
                    .padding(.horizontal, 7)
                    .padding(.vertical, 3)
                    .background(Capsule().fill(Color.black.opacity(0.55)))
            }
        }
        .padding(7)
    }

    @ViewBuilder
    private var selectionOverlay: some View {
        if isSelected {
            ZStack(alignment: .topTrailing) {
                RoundedRectangle(cornerRadius: 3)
                    .strokeBorder(Duck.yellow, lineWidth: 4)
                Image(systemName: "checkmark.circle.fill")
                    .font(.system(size: 22, weight: .bold))
                    .foregroundStyle(Duck.yellow)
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
