import SwiftUI
import Photos

/// 公共小组件：主/次按钮、进度环、徽章、缩略图
struct DuckPrimaryButtonStyle: ButtonStyle {
    @Environment(\.accessibilityReduceMotion) private var reduceMotion
    func makeBody(configuration: Configuration) -> some View {
        configuration.label
            .font(.headline.weight(.semibold))
            .foregroundStyle(.white)
            .frame(maxWidth: .infinity)
            .padding(.vertical, 16)
            .background(Capsule().fill(Duck.primary))
            .scaleEffect(configuration.isPressed ? 0.98 : 1)
            .opacity(configuration.isPressed ? 0.9 : 1)
            .animation(
                reduceMotion ? nil : DuckMotion.press,
                value: configuration.isPressed
            )
    }
}

struct DuckSecondaryButtonStyle: ButtonStyle {
    @Environment(\.accessibilityReduceMotion) private var reduceMotion
    var foreground: Color = Duck.ink
    func makeBody(configuration: Configuration) -> some View {
        configuration.label
            .font(.subheadline.weight(.semibold))
            .foregroundStyle(foreground)
            .frame(maxWidth: .infinity)
            .padding(.vertical, 12)
            .background(
                Capsule()
                    .fill(Duck.surfaceRaised)
                    .overlay(Capsule().strokeBorder(Duck.hairline, lineWidth: 0.5))
            )
            .scaleEffect(configuration.isPressed ? 0.98 : 1)
            .opacity(configuration.isPressed ? 0.88 : 1)
            .animation(
                reduceMotion ? nil : DuckMotion.press,
                value: configuration.isPressed
            )
    }
}

struct ProgressRing: View {
    var progress: Double
    var lineWidth: CGFloat = 4

    var body: some View {
        ZStack {
            Circle()
                .stroke(Duck.primary.opacity(0.25), lineWidth: lineWidth)
            Circle()
                .trim(from: 0, to: max(0.001, min(1, progress)))
                .stroke(
                    Duck.accent,
                    style: StrokeStyle(lineWidth: lineWidth, lineCap: .round)
                )
                .rotationEffect(.degrees(-90))
        }
    }
}

struct TagBadge: View {
    var text: String
    var color: Color

    init(_ text: String, _ color: Color = .secondary) {
        self.text = text
        self.color = color
    }

    var body: some View {
        Text(text)
            .font(.caption.weight(.medium).monospacedDigit())
            .padding(.horizontal, 8)
            .padding(.vertical, 4)
            .background(Capsule().fill(color.opacity(0.14)))
            .foregroundStyle(color)
    }
}

/// 缩略图（列表/任务行用的小尺寸版本）：支持相册素材与"文件"导入的文件
struct AssetThumbView: View {
    var asset: PHAsset?
    var fileURL: URL?
    @State private var image: UIImage?

    private var thumbKey: String {
        asset?.localIdentifier ?? fileURL?.absoluteString ?? "empty"
    }

    var body: some View {
        ZStack {
            Rectangle().fill(Duck.surfaceRaised)
            if let image {
                Image(uiImage: image)
                    .resizable()
                    .scaledToFill()
            } else {
                Image(systemName: placeholderName)
                    .foregroundStyle(Duck.muted)
            }
        }
        .task(id: thumbKey) { load() }
    }

    private var placeholderName: String {
        if let asset {
            return asset.mediaType == .video ? "video" : "photo"
        }
        if let fileURL, MediaLibrary.mediaKind(of: fileURL) == .video {
            return "video"
        }
        return "doc"
    }

    private func load() {
        if let asset {
            MediaLibrary.thumbnail(asset: asset, pixelSize: CGSize(width: 200, height: 200)) { img in
                Task { @MainActor in
                    self.image = img
                }
            }
            return
        }
        guard let fileURL else { return }
        MediaLibrary.fileThumbnail(url: fileURL, pixelSize: CGSize(width: 200, height: 200)) { img in
            Task { @MainActor in
                self.image = img
            }
        }
    }
}

/// 统一「已移入最近删除」说明卡（QueueView 与 HistoryView 共用，保证图标、间距与文案完全一致）
struct RecentlyDeletedHintCard: View {
    let count: Int
    let bytes: Int64
    var showBackground: Bool = true

    var body: some View {
        HStack(alignment: .top, spacing: 12) {
            Image(systemName: "info.circle")
                .foregroundStyle(Duck.accent)
                .font(.subheadline)
                .padding(.top, 2)
            VStack(alignment: .leading, spacing: 4) {
                Text("已移入相册「最近删除」")
                    .font(.subheadline.weight(.semibold))
                    .foregroundStyle(Duck.ink)
                Text("\(count) 个原片已移入「最近删除」，预计可腾出 \(Fmt.bytes(bytes))。前往系统「照片 → 最近删除」清空后才会立即释放本机空间。")
                    .font(.caption.monospacedDigit())
                    .foregroundStyle(Duck.muted)
            }
        }
        .frame(maxWidth: .infinity, alignment: .leading)
        .padding(showBackground ? 16 : 0)
        .background {
            if showBackground {
                RoundedRectangle(cornerRadius: 16, style: .continuous)
                    .fill(Duck.surface)
                    .overlay(
                        RoundedRectangle(cornerRadius: 16, style: .continuous)
                            .strokeBorder(Duck.hairline, lineWidth: 0.5)
                    )
            }
        }
    }
}
