import SwiftUI
import AVKit
import Photos

/// 素材全屏预览：视频（本地/拷贝后播放）、照片大图；分享
struct AssetPreviewView: View {
    let item: PickedItem

    @Environment(\.dismiss) private var dismiss
    @State private var player: AVPlayer?
    @State private var tempVideoURL: URL?

    var body: some View {
        NavigationStack {
            ZStack {
                Color.black.ignoresSafeArea()
                if item.kind == .video {
                    if let player {
                        VideoPlayer(player: player)
                            .ignoresSafeArea()
                    } else {
                        ProgressView().tint(.white)
                    }
                } else if let asset = item.asset {
                    AssetThumbView(asset: asset, fileURL: nil)
                        .frame(maxWidth: .infinity, maxHeight: .infinity)
                        .scaledToFit()
                } else if let url = item.fileURL {
                    if let img = UIImage(contentsOfFile: url.path) {
                        Image(uiImage: img)
                            .resizable()
                            .scaledToFit()
                    }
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
                        if let url = tempVideoURL ?? item.fileURL {
                            ShareLink(item: url) {
                                Image(systemName: "square.and.arrow.up")
                                    .foregroundStyle(.white)
                            }
                            .accessibilityLabel("分享")
                        }
                    }
                }
            }
            .task {
                guard item.kind == .video else { return }
                // 相册视频先拷临时文件再播；文件来源直接用本地路径
                let url: URL
                if let local = item.fileURL {
                    url = local
                } else if let asset = item.asset {
                    url = (try? await MediaLibrary.copyVideoToFile(asset: asset)) ?? URL(fileURLWithPath: "/dev/null")
                } else {
                    return
                }
                tempVideoURL = url
                let p = AVPlayer(url: url)
                p.isMuted = false
                player = p
                p.play()
            }
            .onDisappear {
                player?.pause()
                if item.fileURL == nil, let temp = tempVideoURL, temp.path.contains("duckTemp") || temp.path.contains(NSTemporaryDirectory()) {
                    try? FileManager.default.removeItem(at: temp)
                }
            }
        }
    }
}
