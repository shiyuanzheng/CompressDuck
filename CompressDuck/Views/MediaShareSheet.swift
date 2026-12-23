import SwiftUI
import Photos

/// 多选分享：相册素材需临时拷出（ShareLink 只吃文件 URL）
struct MediaShareSheet: View {
    let items: [PickedItem]

    @Environment(\.dismiss) private var dismiss
    @State private var shareURLs: [URL] = []
    @State private var tempURLs: [URL] = []
    @State private var preparedCount = 0
    @State private var loading = true
    @State private var prepareTask: Task<Void, Never>?

    var body: some View {
        Group {
            if loading {
                NavigationStack {
                    VStack(spacing: 12) {
                        ProgressView(value: Double(preparedCount), total: Double(max(1, items.count)))
                            .tint(Duck.accent)
                            .frame(maxWidth: 200)
                        Text("正在准备分享 \(preparedCount)/\(items.count)")
                            .font(.subheadline.monospacedDigit())
                            .foregroundStyle(Duck.muted)
                    }
                    .frame(maxWidth: .infinity, maxHeight: .infinity)
                    .background(Duck.paper.ignoresSafeArea())
                    .navigationTitle("准备分享")
                    .navigationBarTitleDisplayMode(.inline)
                    .toolbar {
                        ToolbarItem(placement: .cancellationAction) {
                            Button("取消") {
                                prepareTask?.cancel()
                                cleanupTempFiles()
                                dismiss()
                            }
                        }
                    }
                }
            } else if shareURLs.isEmpty {
                NavigationStack {
                    VStack(spacing: 12) {
                        Image(systemName: "exclamationmark.triangle")
                            .font(.system(size: 36, weight: .light))
                            .foregroundStyle(Duck.muted)
                        Text("没有可分享的文件")
                            .font(.headline.weight(.semibold))
                            .foregroundStyle(Duck.ink)
                        Text("所选素材暂时无法导出（可能仅存于 iCloud 且无网络）。")
                            .font(.subheadline)
                            .foregroundStyle(Duck.muted)
                            .multilineTextAlignment(.center)
                            .padding(.horizontal, 32)
                    }
                    .frame(maxWidth: .infinity, maxHeight: .infinity)
                    .background(Duck.paper.ignoresSafeArea())
                    .toolbar {
                        ToolbarItem(placement: .confirmationAction) {
                            Button("关闭") { dismiss() }
                        }
                    }
                }
            } else {
                ShareSheetWrapper(items: shareURLs) {
                    cleanupTempFiles()
                    dismiss()
                }
            }
        }
        .onAppear {
            guard prepareTask == nil else { return }
            prepareTask = Task {
                await prepareShareFiles()
            }
        }
        .onDisappear {
            prepareTask?.cancel()
            cleanupTempFiles()
        }
    }

    private func prepareShareFiles() async {
        CleanupService.ensureDir()
        var urls: [URL] = []
        var temps: [URL] = []
        for item in items {
            if Task.isCancelled {
                for url in temps {
                    try? FileManager.default.removeItem(at: url)
                }
                return
            }
            if let local = item.fileURL {
                urls.append(local)
            } else if let asset = item.asset {
                if item.kind == .video,
                   let url = try? await MediaLibrary.copyVideoToFile(asset: asset) {
                    urls.append(url)
                    temps.append(url)
                } else if item.kind == .photo,
                          let data = try? await MediaLibrary.photoData(asset: asset) {
                    let ext = (MediaLibrary.originalFilename(of: asset) as NSString?)?.pathExtension ?? "jpg"
                    let finalExt = ext.isEmpty ? "jpg" : ext
                    let url = FileManager.duckTemp.appending(path: "share_\(UUID().uuidString).\(finalExt)")
                    try? data.write(to: url, options: .atomic)
                    urls.append(url)
                    temps.append(url)
                }
            }
            preparedCount += 1
        }
        guard !Task.isCancelled else {
            for url in temps {
                try? FileManager.default.removeItem(at: url)
            }
            return
        }
        shareURLs = urls
        tempURLs = temps
        loading = false
    }

    private func cleanupTempFiles() {
        for url in tempURLs {
            try? FileManager.default.removeItem(at: url)
        }
        tempURLs.removeAll()
    }
}

/// UIActivityViewController 包装
struct ShareSheetWrapper: UIViewControllerRepresentable {
    let items: [URL]
    var onComplete: () -> Void

    func makeUIViewController(context: Context) -> UIActivityViewController {
        let controller = UIActivityViewController(activityItems: items, applicationActivities: nil)
        controller.completionWithItemsHandler = { _, _, _, _ in
            onComplete()
        }
        return controller
    }

    func updateUIViewController(_ uiViewController: UIActivityViewController, context: Context) {}
}
