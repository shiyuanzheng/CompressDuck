import SwiftUI
import Photos

/// 空间洞察：相册里最大的 20 个文件，勾选后直接入队
struct SpaceInsightView: View {
    var onStart: ([PickedItem], CompressionOptions) -> Void

    @Environment(\.dismiss) private var dismiss
    @State private var assets: [PHAsset] = []
    @State private var sizes: [String: Int64] = [:]
    @State private var names: [String: String] = [:]
    @State private var selected: Set<String> = []
    @State private var scanDone = false
    @State private var authStatus = PHPhotoLibrary.authorizationStatus(for: .readWrite)

    private var topItems: [PickedItem] {
        assets
            .filter { (sizes[$0.localIdentifier] ?? 0) > 0 }
            .sorted { (sizes[$0.localIdentifier] ?? 0) > (sizes[$1.localIdentifier] ?? 0) }
            .prefix(20)
            .map { a in
                PickedItem(
                    id: a.localIdentifier,
                    kind: a.mediaType == .video ? .video : .photo,
                    size: sizes[a.localIdentifier] ?? 0,
                    filename: names[a.localIdentifier] ?? Fmt.defaultAssetName(a),
                    asset: a,
                    fileURL: nil,
                    duration: a.mediaType == .video ? a.duration : nil,
                    isLivePhoto: a.playbackStyle == .livePhoto
                )
            }
    }

    private var selectedItems: [PickedItem] {
        topItems.filter { selected.contains($0.id) }
    }

    private var selectedTotal: Int64 {
        selectedItems.reduce(Int64(0)) { acc, p in acc + p.size }
    }

    var body: some View {
        NavigationStack {
            Group {
                if authStatus == .authorized || authStatus == .limited {
                    list
                } else {
                    VStack(spacing: 12) {
                        Text("🦆")
                            .font(.system(size: 52))
                        Text("需要相册权限")
                            .font(.headline)
                        Button("去授权") {
                            Task {
                                authStatus = await MediaLibrary.requestAccess()
                            }
                        }
                        .buttonStyle(.borderedProminent)
                    }
                }
            }
            .navigationTitle("空间洞察")
            .navigationBarTitleDisplayMode(.inline)
            .toolbar {
                ToolbarItem(placement: .cancellationAction) {
                    Button("关闭") { dismiss() }
                }
            }
            .task { load() }
            .safeAreaInset(edge: .bottom) { bottomBar }
        }
    }

    private var list: some View {
        ScrollView {
            VStack(spacing: 8) {
                if !scanDone {
                    HStack {
                        Text("正在统计文件大小…")
                            .font(.caption)
                            .foregroundStyle(.secondary)
                        Spacer()
                    }
                    .padding(.horizontal, 16)
                }
                ForEach(topItems) { item in
                    Button {
                        toggle(item.id)
                    } label: {
                        insightRow(item)
                    }
                    .buttonStyle(.plain)
                }
                if scanDone && topItems.isEmpty {
                    Text("相册是空的 🦆")
                        .font(.subheadline)
                        .foregroundStyle(.secondary)
                        .padding(.vertical, 40)
                }
            }
            .padding(.vertical, 8)
        }
        .background(Color(.systemGroupedBackground))
    }

    private func insightRow(_ item: PickedItem) -> some View {
        HStack(spacing: 12) {
            AssetThumbView(asset: item.asset, fileURL: nil)
                .frame(width: 52, height: 52)
                .clipShape(RoundedRectangle(cornerRadius: 12, style: .continuous))
            VStack(alignment: .leading, spacing: 3) {
                Text(item.filename)
                    .font(.subheadline.weight(.medium))
                    .lineLimit(1)
                Text(item.kind == .video ? "视频" : "照片")
                    .font(.caption)
                    .foregroundStyle(.secondary)
            }
            Spacer()
            Text(Fmt.bytes(item.size))
                .font(.subheadline.weight(.semibold))
            Image(systemName: selected.contains(item.id) ? "checkmark.circle.fill" : "circle")
                .font(.title3)
                .foregroundStyle(selected.contains(item.id) ? Color.accentColor : Color.secondary)
        }
        .padding(12)
        .background(
            RoundedRectangle(cornerRadius: 14)
                .fill(Color(.secondarySystemGroupedBackground))
        )
    }

    private var bottomBar: some View {
        HStack {
            Text("已选 \(selectedItems.count) 项 · 共 \(Fmt.bytes(selectedTotal))")
                .font(.subheadline.weight(.semibold))
            Spacer()
            Button {
                onStart(selectedItems, effectiveOptions)
            } label: {
                Text("压缩所选")
                    .font(.headline)
                    .padding(.horizontal, 22)
                    .padding(.vertical, 10)
            }
            .buttonStyle(.borderedProminent)
            .disabled(selectedItems.isEmpty)
        }
        .padding(.horizontal, 16)
        .padding(.vertical, 12)
        .background(.bar)
    }


    /// 洞察页默认走用户上次保存的设置（与设置页初始值一致）
    private var effectiveOptions: CompressionOptions {
        let d = UserDefaults.standard
        let tier = QualityTier(rawValue: d.string(forKey: SettingsKeys.defaultTier) ?? "") ?? .medium
        let cap = ResolutionCap(rawValue: d.string(forKey: SettingsKeys.defaultCap) ?? "") ?? .original
        let format = OutputFormat(rawValue: d.string(forKey: SettingsKeys.defaultFormat) ?? "") ?? .hevc
        let audio = AudioOption(rawValue: d.string(forKey: SettingsKeys.defaultAudio) ?? "") ?? .keep
        let fps = FpsCap(rawValue: d.string(forKey: SettingsKeys.defaultFps) ?? "") ?? .original
        return CompressionOptions(tier: tier, cap: cap, format: format, audio: audio, fps: fps)
    }
    private func toggle(_ id: String) {
        if selected.contains(id) {
            selected.remove(id)
        } else {
            selected.insert(id)
        }
    }

    private func load() {
        guard authStatus == .authorized || authStatus == .limited else { return }
        if assets.isEmpty {
            assets = MediaLibrary.fetchAssets(filter: nil)
            Task.detached {
                var s: [String: Int64] = [:]
                var n: [String: String] = [:]
                let store = SizeScanCache.load()
                let tokenOK = store.modToken == SizeScanCache.currentToken()
                var need: [PHAsset] = []
                for a in self.assets {
                    if tokenOK, let e = store.entries[a.localIdentifier] {
                        s[a.localIdentifier] = e.size
                        n[a.localIdentifier] = e.name
                    } else {
                        need.append(a)
                    }
                }
                if !need.isEmpty {
                    for a in need {
                        s[a.localIdentifier] = MediaLibrary.fileSize(of: a) ?? 0
                        n[a.localIdentifier] = MediaLibrary.originalFilename(of: a) ?? Fmt.defaultAssetName(a)
                    }
                    var store = SizeScanCache.load()
                    for a in need {
                        store.entries[a.localIdentifier] = SizeScanCache.Entry(
                            size: s[a.localIdentifier] ?? 0,
                            name: n[a.localIdentifier] ?? Fmt.defaultAssetName(a)
                        )
                    }
                    store.modToken = SizeScanCache.currentToken()
                    SizeScanCache.save(store)
                }
                let finalS = s
                let finalN = n
                await MainActor.run {
                    self.sizes = finalS
                    self.names = finalN
                    self.scanDone = true
                }
            }
        }
    }
}
