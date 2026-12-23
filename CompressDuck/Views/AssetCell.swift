import SwiftUI
import Photos

/// 素材网格单元格：响应式正方形缩略图 + 左上已压缩角标 + 底部时长/大小 + 选中黄框右上✓
struct AssetCell: View {
    let asset: PHAsset
    let size: Int64?
    let index: Int?
    let isSelected: Bool
    let compressMark: Double?
    let onTap: () -> Void

    @State private var image: UIImage?
    @State private var loadedKey: String = ""
    @State private var requestID: PHImageRequestID = PHInvalidImageRequestID

    static let thumbnailPixelSize: CGSize = {
        let scale = UIScreen.main.scale
        let side = min(400, max(200, Int((UIScreen.main.bounds.width / 3.0) * scale)))
        return CGSize(width: side, height: side)
    }()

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
                .overlay(alignment: .topLeading) {
                    compressBadge
                        .padding(4)
                }
                .overlay(alignment: .bottom) {
                    HStack(alignment: .bottom, spacing: 4) {
                        durationBadge
                        Spacer(minLength: 0)
                        sizeBadge
                    }
                    .padding(4)
                }
                .overlay {
                    selectionOverlay
                }
                .contentShape(Rectangle())
        }
        .buttonStyle(.plain)
        .accessibilityLabel(asset.mediaType == .video ? "视频，\(size.map { Fmt.bytesShort($0) } ?? "")" : "照片，\(size.map { Fmt.bytesShort($0) } ?? "")")
        .accessibilityAddTraits(isSelected ? .isSelected : [])
        .task(id: asset.localIdentifier) { loadImage() }
        .onDisappear { cancelRequest() }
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

    /// 左上：已压缩标记（ink 深底白字，告别紫角标）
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

    /// 左下：视频时长
    @ViewBuilder
    private var durationBadge: some View {
        if asset.mediaType == .video && asset.duration > 0.5 {
            Text(Fmt.durationShort(asset.duration))
                .font(.caption2.weight(.medium).monospacedDigit())
                .foregroundStyle(.white)
                .padding(.horizontal, 6)
                .padding(.vertical, 2)
                .background(Capsule().fill(Color.black.opacity(0.58)))
        }
    }

    /// 右下：文件大小
    @ViewBuilder
    private var sizeBadge: some View {
        if let size, size > 0 {
            Text(Fmt.bytesShort(size))
                .font(.caption2.weight(.medium).monospacedDigit())
                .foregroundStyle(.white)
                .padding(.horizontal, 6)
                .padding(.vertical, 2)
                .background(Capsule().fill(Color.black.opacity(0.58)))
        }
    }

    @ViewBuilder
    private var selectionOverlay: some View {
        if isSelected {
            ZStack(alignment: .topTrailing) {
                Rectangle()
                    .strokeBorder(Duck.duckYellow, lineWidth: 3)
                if let index {
                    Text("\(index)")
                        .font(.caption.weight(.semibold).monospacedDigit())
                        .foregroundStyle(Duck.onYellow)
                        .frame(minWidth: 22, minHeight: 22)
                        .padding(.horizontal, index >= 100 ? 4 : 0)
                        .background(Capsule().fill(Duck.duckYellow))
                        .padding(4)
                } else {
                    Image(systemName: "checkmark.circle.fill")
                        .font(.system(size: 22, weight: .semibold))
                        .foregroundStyle(Duck.onYellow, Duck.duckYellow)
                        .padding(4)
                }
            }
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
