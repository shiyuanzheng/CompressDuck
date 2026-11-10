import SwiftUI
import Photos

/// 公共小组件：主按钮、进度环、徽章、缩略图
struct DuckPrimaryButtonStyle: ButtonStyle {
    func makeBody(configuration: Configuration) -> some View {
        configuration.label
            .font(.system(.headline, design: .rounded).weight(.bold))
            .foregroundStyle(Duck.ink)
            .frame(maxWidth: .infinity)
            .padding(.vertical, 15)
            .background(Capsule().fill(Duck.yellow))
            .scaleEffect(configuration.isPressed ? 0.97 : 1)
            .opacity(configuration.isPressed ? 0.88 : 1)
            .animation(.spring(response: 0.28, dampingFraction: 0.6), value: configuration.isPressed)
    }
}

/// 与 DuckPrimaryButtonStyle 同款手感的通用按压样式
struct SquishButtonStyle: ButtonStyle {
    func makeBody(configuration: Configuration) -> some View {
        configuration.label
            .scaleEffect(configuration.isPressed ? 0.97 : 1)
            .opacity(configuration.isPressed ? 0.88 : 1)
            .animation(.spring(response: 0.28, dampingFraction: 0.6), value: configuration.isPressed)
    }
}

struct ProgressRing: View {
    var progress: Double
    var lineWidth: CGFloat = 4

    var body: some View {
        ZStack {
            Circle()
                .stroke(Duck.yellow.opacity(0.25), lineWidth: lineWidth)
            Circle()
                .trim(from: 0, to: max(0.001, min(1, progress)))
                .stroke(
                    Duck.yellowDeep,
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
            .font(.caption2.weight(.semibold))
            .padding(.horizontal, 7)
            .padding(.vertical, 3)
            .background(Capsule().fill(color.opacity(0.15)))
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
            Rectangle().fill(Color(.tertiarySystemFill))
            if let image {
                Image(uiImage: image)
                    .resizable()
                    .scaledToFill()
            } else {
                Image(systemName: placeholderName)
                    .foregroundStyle(.secondary)
            }
        }
        .task(id: thumbKey) { load() }
    }

    private var placeholderName: String {
        if let asset {
            return asset.mediaType == .video ? "video.fill" : "photo"
        }
        if let fileURL, MediaLibrary.mediaKind(of: fileURL) == .video {
            return "video.fill"
        }
        return "doc.fill"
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
