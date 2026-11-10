import SwiftUI
import Photos

/// 素材网格单元格：缩略图 + 大小/时长角标 + 选择序号
struct AssetCell: View {
    let asset: PHAsset
    let size: Int64?
    let index: Int?
    let isSelected: Bool
    let onTap: () -> Void

    @State private var image: UIImage?
    @State private var requestID: PHImageRequestID?

    var body: some View {
        Button(action: onTap) {
            ZStack(alignment: .bottomLeading) {
                baseImage
                shade
                badges
                ringOverlay
            }
            .frame(maxWidth: .infinity)
            .frame(height: 108)
            .clipShape(RoundedRectangle(cornerRadius: 12, style: .continuous))
            .overlay(
                RoundedRectangle(cornerRadius: 10)
                    .stroke(Color.accentColor, lineWidth: 3)
                    .opacity(isSelected ? 1 : 0)
            )
        }
        .buttonStyle(.plain)
        .task(id: asset.localIdentifier) { loadImage() }
        .onDisappear {
            if let rid = requestID {
                MediaLibrary.cancelThumbnail(rid)
            }
        }
    }

    private var baseImage: some View {
        ZStack {
            Rectangle().fill(Color(.tertiarySystemFill))
            if let image {
                Image(uiImage: image)
                    .resizable()
                    .scaledToFill()
            }
        }
    }

    private var shade: some View {
        LinearGradient(
            colors: [.black.opacity(0.45), .clear],
            startPoint: .bottom,
            endPoint: .center
        )
    }

    private var badges: some View {
        HStack(spacing: 4) {
            if asset.playbackStyle == .livePhoto {
                Text("实况")
            }
            if asset.mediaType == .video && asset.duration > 0 {
                Text(Fmt.duration(asset.duration))
            }
            if let size, size > 0 {
                Text(Fmt.bytes(size))
            }
        }
        .font(.caption2.weight(.semibold))
        .foregroundStyle(.white)
        .padding(.horizontal, 6)
        .padding(.vertical, 2)
        .background(Capsule().fill(Color.black.opacity(0.5)))
        .padding(6)
    }

    private var ringOverlay: some View {
        ZStack(alignment: .topTrailing) {
            Color.clear
            Circle()
                .fill(Color.white.opacity(isSelected ? 1 : 0.25))
                .frame(width: 24, height: 24)
                .overlay(
                    Circle().strokeBorder(Color.white, lineWidth: 1.5)
                        .opacity(isSelected ? 0 : 1)
                )
                .overlay(
                    Text("\(index ?? 0)")
                        .font(.caption2.weight(.bold))
                        .foregroundStyle(Color.black)
                        .opacity(isSelected ? 1 : 0)
                )
                .padding(6)
        }
    }

    private func loadImage() {
        if requestID != nil { return }
        requestID = MediaLibrary.thumbnail(asset: asset, pixelSize: CGSize(width: 320, height: 320)) { img in
            Task { @MainActor in
                if let img {
                    image = img
                }
            }
        }
    }
}
