import SwiftUI
import AVKit
import Photos

/// 素材全屏预览：视频（本地/拷贝后播放）、照片大图；分享
struct AssetPreviewView: View {
    let item: PickedItem

    @Environment(\.dismiss) private var dismiss
    @State private var player: AVPlayer?
    @State private var previewUIImage: UIImage?
    @State private var imageRequestID: PHImageRequestID = PHInvalidImageRequestID
    @State private var videoURL: URL?
    @State private var videoNeedsCleanup = false
    @State private var loadError: String?

    var body: some View {
        NavigationStack {
            ZStack {
                Color.black.ignoresSafeArea()
                if let loadError {
                    VStack(spacing: 12) {
                        Image(systemName: "exclamationmark.triangle")
                            .font(.system(size: 36, weight: .light))
                            .foregroundStyle(.white.opacity(0.75))
                        Text(loadError)
                            .font(.subheadline)
                            .foregroundStyle(.white.opacity(0.85))
                            .multilineTextAlignment(.center)
                            .padding(.horizontal, 32)
                    }
                } else if item.kind == .video {
                    if let player {
                        VideoPlayer(player: player)
                            .ignoresSafeArea()
                    } else {
                        ProgressView().tint(.white)
                    }
                } else if let previewUIImage {
                    Image(uiImage: previewUIImage)
                        .resizable()
                        .scaledToFit()
                } else {
                    ProgressView().tint(.white)
                }
            }
            .navigationTitle(item.filename)
            .navigationBarTitleDisplayMode(.inline)
            .toolbarColorScheme(.dark, for: .navigationBar)
            .toolbar {
                ToolbarItem(placement: .cancellationAction) {
                    Button("完成") { dismiss() }
                        .foregroundStyle(.white)
                }
                ToolbarItem(placement: .confirmationAction) {
                    Group {
                        if let url = videoURL ?? item.fileURL {
                            ShareLink(item: url) {
                                Image(systemName: "square.and.arrow.up")
                                    .foregroundStyle(.white)
                            }
                            .accessibilityLabel("分享")
                        }
                    }
                }
            }
            .task { await loadMedia() }
            .onDisappear {
                player?.pause()
                player = nil
                if imageRequestID != PHInvalidImageRequestID {
                    MediaLibrary.cancelThumbnail(imageRequestID)
                    imageRequestID = PHInvalidImageRequestID
                }
                if videoNeedsCleanup, let url = videoURL {
                    try? FileManager.default.removeItem(at: url)
                }
            }
        }
    }

    private func loadMedia() async {
        if item.kind == .video {
            if let local = item.fileURL {
                videoURL = local
                videoNeedsCleanup = false
                let p = AVPlayer(url: local)
                p.isMuted = false
                player = p
                p.play()
                return
            }
            guard let asset = item.asset else {
                loadError = "找不到该视频源文件"
                return
            }
            do {
                let resolved = try await MediaLibrary.resolveVideo(asset: asset)
                guard !Task.isCancelled else {
                    if resolved.needsCleanup {
                        try? FileManager.default.removeItem(at: resolved.url)
                    }
                    return
                }
                videoURL = resolved.url
                videoNeedsCleanup = resolved.needsCleanup
                let p = AVPlayer(url: resolved.url)
                p.isMuted = false
                player = p
                p.play()
            } catch {
                loadError = "无法加载视频：\(error.localizedDescription)"
            }
            return
        }

        if let local = item.fileURL {
            if let img = UIImage(contentsOfFile: local.path) {
                previewUIImage = img
            } else {
                loadError = "无法读取该图片文件"
            }
            return
        }
        guard let asset = item.asset else {
            loadError = "找不到该照片源文件"
            return
        }
        imageRequestID = MediaLibrary.previewImage(asset: asset, maxPixelSize: 1600) { img in
            if Thread.isMainThread {
                if let img { self.previewUIImage = img }
            } else {
                DispatchQueue.main.async {
                    if let img { self.previewUIImage = img }
                }
            }
        }
    }
}
