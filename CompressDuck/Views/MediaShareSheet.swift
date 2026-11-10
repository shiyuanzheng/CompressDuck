import SwiftUI
import Photos

/// 多选分享：相册素材需临时拷出（ShareLink 只吃文件 URL）
struct MediaShareSheet: View {
    let items: [PickedItem]

    @Environment(\.dismiss) private var dismiss
    @State private var shareURLs: [URL] = []
    @State private var loading = true

    var body: some View {
        Group {
            if loading {
                ProgressView("正在准备分享…")
            } else {
                ShareSheetWrapper(items: shareURLs)
            }
        }
        .task {
            CleanupService.ensureDir()
            var urls: [URL] = []
            for item in items {
                if let local = item.fileURL {
                    urls.append(local)
                    continue
                }
                if let asset = item.asset {
                    if item.kind == .video,
                       let url = try? await MediaLibrary.copyVideoToFile(asset: asset) {
                        urls.append(url)
                    } else if item.kind == .photo,
                              let data = try? await MediaLibrary.photoData(asset: asset) {
                        let ext = (MediaLibrary.originalFilename(of: asset) as NSString?)?.pathExtension ?? "jpg"
                        let finalExt = ext.isEmpty ? "jpg" : ext
                        let url = FileManager.duckTemp.appending(path: "share_\(UUID().uuidString).\(finalExt)")
                        try? data.write(to: url, options: .atomic)
                        urls.append(url)
                    }
                }
            }
            shareURLs = urls
            loading = false
        }
    }
}

/// UIActivityViewController 包装
struct ShareSheetWrapper: UIViewControllerRepresentable {
    let items: [URL]

    func makeUIViewController(context: Context) -> UIActivityViewController {
        UIActivityViewController(activityItems: items, applicationActivities: nil)
    }

    func updateUIViewController(_ uiViewController: UIActivityViewController, context: Context) {}
}
