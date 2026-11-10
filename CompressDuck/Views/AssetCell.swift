import SwiftUI
import Photos

/// 素材网格单元格（参考 VideoDuck）：无边距满贴缩略图 + 大小角标 + 选中态右上角✓
struct AssetCell: View {
    let asset: PHAsset
    let size: Int64?
    let index: Int?
    let isSelected: Bool
    let onTap: () -> Void

    @State private var image: UIImage?
    @State private var loadedKey: String = ""

    var body: some View {
        Button(action: onTap) {
            ZStack(alignment: .bottomTrailing) {
                baseImage
                sizeBadge
                selectionOverlay
            }
            .aspectRatio(1, contentMode: .fill)
            .frame(maxWidth: .infinity)
            .clipped()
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
                    .foregroundStyle(.white.opacity(0.8))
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
        .padding(8)
    }

    @ViewBuilder
    private var selectionOverlay: some View {
        if isSelected {
            ZStack(alignment: .topTrailing) {
                RoundedRectangle(cornerRadius: 4)
                    .strokeBorder(Duck.yellow, lineWidth: 4)
                Image(systemName: "checkmark.circle.fill")
                    .font(.system(size: 24, weight: .bold))
                    .foregroundStyle(Duck.yellow)
                    .background(Circle().fill(Color.black.opacity(0.35)))
                    .padding(6)
            }
        }
    }

    private func loadImage() {
        let key = asset.localIdentifier
        guard loadedKey != key else { return }
        loadedKey = key
        image = nil
        MediaLibrary.thumbnail(asset: asset, pixelSize: CGSize(width: 480, height: 480)) { img in
            Task { @MainActor in
                if loadedKey == key, let img {
                    image = img
                }
            }
        }
    }
}
