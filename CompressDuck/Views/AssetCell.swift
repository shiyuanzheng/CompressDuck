import SwiftUI
import Photos

/// 素材网格单元格：响应式正方形缩略图 + 底部柔暗护底 + 左上已压缩角标 + 实况标识 + 底部时长/大小 + 选中黄框序号
struct AssetCell: View {
    let asset: PHAsset
    let size: Int64?
    let index: Int?
    let isSelected: Bool
    let compressMark: Double?
    let onTap: () -> Void

    @Environment(\.accessibilityReduceMotion) private var reduceMotion
    @State private var image: UIImage?
    @State private var loadedKey: String = ""
    @State private var requestID: PHImageRequestID = PHInvalidImageRequestID

    /// 3 列网格在 3x 超视网膜屏下的高清缩略图目标像素（告别已废弃的 UIScreen.main）
    static let thumbnailPixelSize = CGSize(width: 360, height: 360)

    private var hasBottomBadges: Bool {
        (asset.mediaType == .video && asset.duration > 0.5) || (size ?? 0) > 0
    }

    var body: some View {
        Button {
            DuckFeedback.selection()
            onTap()
        } label: {
            Color.clear
                .aspectRatio(1, contentMode: .fit)
                .overlay {
                    baseImage
                }
                .clipped()
                .overlay(alignment: .bottom) {
                    if hasBottomBadges {
                        LinearGradient(
                            colors: [.clear, Color.black.opacity(0.45)],
                            startPoint: .top,
                            endPoint: .bottom
                        )
                        .frame(height: 36)
                        .allowsHitTesting(false)
                    }
                }
                .overlay(alignment: .topLeading) {
                    compressBadge
                        .padding(5)
                }
                .overlay(alignment: .topTrailing) {
                    if !isSelected && asset.playbackStyle == .livePhoto {
                        Image(systemName: "livephoto")
                            .font(.system(size: 12, weight: .semibold))
                            .foregroundStyle(.white)
                            .padding(4)
                            .background(Circle().fill(Color.black.opacity(0.45)))
                            .padding(5)
                    }
                }
                .overlay(alignment: .bottom) {
                    HStack(alignment: .bottom, spacing: 4) {
                        durationBadge
                        Spacer(minLength: 0)
                        sizeBadge
                    }
                    .padding(5)
                }
                .overlay {
                    selectionOverlay
                }
                .contentShape(Rectangle())
        }
        .buttonStyle(.plain)
        .accessibilityLabel(accessibilityText)
        .accessibilityAddTraits(isSelected ? .isSelected : [])
        .task(id: asset.localIdentifier) { loadImage() }
        .onDisappear { cancelRequest() }
    }

    private var accessibilityText: String {
        let kindText: String
        if asset.mediaType == .video {
            kindText = "视频"
        } else if asset.playbackStyle == .livePhoto {
            kindText = "实况照片"
        } else {
            kindText = "照片"
        }
        if let size, size > 0 {
            return "\(kindText)，\(Fmt.bytesShort(size))"
        }
        return kindText
    }

    private var baseImage: some View {
        ZStack {
            Rectangle().fill(Duck.surfaceRaised)
            if let image {
                Image(uiImage: image)
                    .resizable()
                    .scaledToFill()
            } else {
                Image(systemName: asset.mediaType == .video ? "video" : "photo")
                    .font(.system(size: 20))
                    .foregroundStyle(Duck.muted)
            }
        }
    }

    @ViewBuilder
    private var compressBadge: some View {
        if let mark = compressMark, mark > 0.05 {
            Text("-\(Int(mark * 100))%")
                .font(.caption2.weight(.semibold).monospacedDigit())
                .foregroundStyle(.white)
                .padding(.horizontal, 6)
                .padding(.vertical, 2)
                .background(Capsule().fill(Duck.primary.opacity(0.92)))
        }
    }

    @ViewBuilder
    private var durationBadge: some View {
        if asset.mediaType == .video && asset.duration > 0.5 {
            Text(Fmt.durationShort(asset.duration))
                .font(.caption2.weight(.medium).monospacedDigit())
                .foregroundStyle(.white)
                .padding(.horizontal, 5)
                .padding(.vertical, 2)
                .background(Capsule().fill(Color.black.opacity(0.55)))
        }
    }

    @ViewBuilder
    private var sizeBadge: some View {
        if let size, size > 0 {
            Text(Fmt.bytesShort(size))
                .font(.caption2.weight(.medium).monospacedDigit())
                .foregroundStyle(.white)
                .padding(.horizontal, 5)
                .padding(.vertical, 2)
                .background(Capsule().fill(Color.black.opacity(0.55)))
        }
    }

    @ViewBuilder
    private var selectionOverlay: some View {
        if isSelected {
            ZStack(alignment: .topTrailing) {
                Rectangle()
                    .fill(Duck.duckYellow.opacity(0.10))
                    .overlay(Rectangle().strokeBorder(Duck.duckYellow, lineWidth: 3))
                if let index {
                    Text("\(index)")
                        .font(.caption.weight(.bold).monospacedDigit())
                        .foregroundStyle(Duck.onYellow)
                        .frame(minWidth: 22, minHeight: 22)
                        .padding(.horizontal, index >= 100 ? 4 : 0)
                        .background(Capsule().fill(Duck.duckYellow))
                        .padding(5)
                } else {
                    Image(systemName: "checkmark.circle.fill")
                        .font(.system(size: 22, weight: .semibold))
                        .foregroundStyle(Duck.onYellow, Duck.duckYellow)
                        .padding(5)
                }
            }
            .transition(reduceMotion ? .opacity : .opacity.combined(with: .scale(scale: 0.96)))
        }
    }

    private func loadImage() {
        let key = asset.localIdentifier
        guard loadedKey != key else { return }
        cancelRequest()
        loadedKey = key
        image = nil
        requestID = MediaLibrary.thumbnail(asset: asset, pixelSize: Self.thumbnailPixelSize) { img in
            guard let img else { return }
            if Thread.isMainThread {
                if loadedKey == key { image = img }
            } else {
                DispatchQueue.main.async {
                    if loadedKey == key { image = img }
                }
            }
        }
    }

    private func cancelRequest() {
        if requestID != PHInvalidImageRequestID {
            MediaLibrary.cancelThumbnail(requestID)
            requestID = PHInvalidImageRequestID
        }
        if image == nil {
            loadedKey = ""
        }
    }
}
