import SwiftUI
import Photos

/// 空间洞察工作台：按特征分组（大视频/4K/录屏/大照片）、区分本机与 iCloud 占位、一键选中推荐本机文件
struct SpaceInsightView: View {
    var onStart: ([PickedItem], CompressionOptions) -> Void

    private enum Category: String, CaseIterable, Identifiable {
        case all
        case largeVideo
        case video4K
        case screenRecording
        case largePhoto

        var id: String { rawValue }
        var title: String {
            switch self {
            case .all: return "全部"
            case .largeVideo: return "大视频"
            case .video4K: return "4K 视频"
            case .screenRecording: return "录屏"
            case .largePhoto: return "大照片"
            }
        }
    }

    @Environment(\.dismiss) private var dismiss
    @AppStorage(SettingsKeys.skipLivePhoto) private var skipLivePhoto: Bool = true
    @State private var assets: [PHAsset] = []
    @State private var sizes: [String: Int64] = [:]
    @State private var names: [String: String] = [:]
    @State private var localFlags: [String: Bool] = [:]
    @State private var compressMarks: [String: SizeScanCache.CompressMark] = [:]
    @State private var selected: Set<String> = []
    @State private var category: Category = .all
    @State private var localOnly = false
    @State private var hideCompressed = false
    @State private var scanDone = false
    @State private var authStatus = PHPhotoLibrary.authorizationStatus(for: .readWrite)
    @State private var showSetup = false
    @State private var pendingItems: [PickedItem] = []

    private var allMeasuredItems: [PickedItem] {
        assets
            .filter { (sizes[$0.localIdentifier] ?? 0) > 0 }
            .sorted { (sizes[$0.localIdentifier] ?? 0) > (sizes[$1.localIdentifier] ?? 0) }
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

    private func matchesCategory(_ item: PickedItem) -> Bool {
        guard let asset = item.asset else { return false }
        switch category {
        case .all:
            return true
        case .largeVideo:
            return item.kind == .video
        case .video4K:
            return MediaLibrary.is4KVideo(asset: asset)
        case .screenRecording:
            return MediaLibrary.isScreenRecording(asset: asset, filename: item.filename)
        case .largePhoto:
            return item.kind == .photo
        }
    }

    private var filteredItems: [PickedItem] {
        Array(
            allMeasuredItems
                .filter { item in
                    guard matchesCategory(item) else { return false }
                    if localOnly && !isLocal(item.id) { return false }
                    if hideCompressed && compressMarks[item.id] != nil { return false }
                    return true
                }
                .prefix(50)
        )
    }

    private var recommendedItems: [PickedItem] {
        filteredItems.filter { item in
            isLocal(item.id)
                && !(skipLivePhoto && item.isLivePhoto)
                && compressMarks[item.id] == nil
        }
    }

    private var localTotalBytes: Int64 {
        filteredItems
            .filter { isLocal($0.id) }
            .reduce(Int64(0)) { $0 + $1.size }
    }

    private var cloudTotalBytes: Int64 {
        filteredItems
            .filter { !isLocal($0.id) }
            .reduce(Int64(0)) { $0 + $1.size }
    }

    private var selectedItems: [PickedItem] {
        allMeasuredItems.filter { selected.contains($0.id) }
    }

    private var selectedTotal: Int64 {
        selectedItems.reduce(Int64(0)) { acc, p in acc + p.size }
    }

    private var selectedCloudCount: Int {
        selectedItems.filter { !isLocal($0.id) }.count
    }

    private var allRecommendedSelected: Bool {
        !recommendedItems.isEmpty && recommendedItems.allSatisfy { selected.contains($0.id) }
    }

    private func isLocal(_ id: String) -> Bool {
        localFlags[id] ?? true
    }

    var body: some View {
        NavigationStack {
            Group {
                if authStatus == .authorized || authStatus == .limited {
                    list
                } else {
                    VStack(spacing: 16) {
                        Image(systemName: "photo.stack")
                            .font(.system(size: 40, weight: .light))
                            .foregroundStyle(Duck.muted)
                        Text("需要相册权限")
                            .font(.headline.weight(.semibold))
                            .foregroundStyle(Duck.ink)
                        Button {
                            Task {
                                authStatus = await MediaLibrary.requestAccess()
                                if authStatus == .authorized || authStatus == .limited {
                                    load()
                                }
                            }
                        } label: {
                            Text("去授权")
                                .font(.subheadline.weight(.semibold))
                                .foregroundStyle(.white)
                                .padding(.horizontal, 24)
                                .padding(.vertical, 12)
                                .background(Capsule().fill(Duck.primary))
                        }
                        .buttonStyle(SquishButtonStyle())
                    }
                    .frame(maxWidth: .infinity, maxHeight: .infinity)
                    .background(Duck.paper.ignoresSafeArea())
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
            .sheet(isPresented: $showSetup) {
                CompressionSetupView(items: pendingItems) { items, options in
                    showSetup = false
                    onStart(items, options)
                }
            }
            .safeAreaInset(edge: .bottom) { bottomBar }
        }
    }

    private var list: some View {
        ScrollView {
            VStack(spacing: 12) {
                filterBar
                summaryBanner
                if !scanDone {
                    HStack(spacing: 8) {
                        ProgressView()
                            .controlSize(.small)
                        Text("正在统计文件大小与本机存储状态…")
                            .font(.caption)
                            .foregroundStyle(Duck.muted)
                        Spacer()
                    }
                    .padding(.horizontal, 16)
                }
                if selectedCloudCount > 0 {
                    HStack(alignment: .top, spacing: 8) {
                        Image(systemName: "icloud.and.arrow.down")
                            .foregroundStyle(Duck.orange)
                            .font(.caption)
                            .padding(.top, 2)
                        Text("已选包含 \(selectedCloudCount) 个仅在 iCloud 的文件：压缩前需下载原片，短期可能反而占用更多本机空间。")
                            .font(.caption.monospacedDigit())
                            .foregroundStyle(Duck.muted)
                    }
                    .frame(maxWidth: .infinity, alignment: .leading)
                    .padding(12)
                    .background(
                        RoundedRectangle(cornerRadius: 12, style: .continuous)
                            .fill(Duck.orange.opacity(0.08))
                            .overlay(
                                RoundedRectangle(cornerRadius: 12, style: .continuous)
                                    .strokeBorder(Duck.orange.opacity(0.24), lineWidth: 0.5)
                            )
                    )
                    .padding(.horizontal, 16)
                }
                ForEach(filteredItems) { item in
                    Button {
                        toggle(item.id)
                    } label: {
                        insightRow(item)
                    }
                    .buttonStyle(.plain)
                    .padding(.horizontal, 16)
                }
                if scanDone && filteredItems.isEmpty {
                    Text(category == .all ? "相册里暂无可统计的大文件" : "当前分组没有符合条件的文件")
                        .font(.subheadline)
                        .foregroundStyle(Duck.muted)
                        .padding(.vertical, 40)
                }
            }
            .padding(.vertical, 12)
        }
        .background(Duck.paper.ignoresSafeArea())
    }

    private var filterBar: some View {
        ScrollView(.horizontal, showsIndicators: false) {
            HStack(spacing: 8) {
                ForEach(Category.allCases) { cat in
                    Button {
                        category = cat
                    } label: {
                        Text(cat.title)
                            .font(.subheadline.weight(category == cat ? .semibold : .regular))
                            .padding(.horizontal, 12)
                            .padding(.vertical, 8)
                            .background(
                                Capsule()
                                    .fill(category == cat ? Duck.ink : Duck.surface)
                                    .overlay(
                                        Capsule().strokeBorder(category == cat ? Color.clear : Duck.hairline, lineWidth: 0.5)
                                    )
                            )
                            .foregroundStyle(category == cat ? Duck.paper : Duck.ink)
                    }
                    .buttonStyle(.plain)
                }
                Button {
                    localOnly.toggle()
                } label: {
                    Label("仅看本机", systemImage: localOnly ? "checkmark.circle.fill" : "internaldrive")
                        .font(.subheadline.weight(localOnly ? .semibold : .regular))
                        .padding(.horizontal, 12)
                        .padding(.vertical, 8)
                        .background(
                            Capsule()
                                .fill(localOnly ? Duck.primary : Duck.surface)
                                .overlay(
                                    Capsule().strokeBorder(localOnly ? Color.clear : Duck.hairline, lineWidth: 0.5)
                                )
                        )
                        .foregroundStyle(localOnly ? .white : Duck.ink)
                }
                .buttonStyle(.plain)
                Button {
                    hideCompressed.toggle()
                } label: {
                    Label("隐藏已压", systemImage: hideCompressed ? "checkmark.circle.fill" : "eye.slash")
                        .font(.subheadline.weight(hideCompressed ? .semibold : .regular))
                        .padding(.horizontal, 12)
                        .padding(.vertical, 8)
                        .background(
                            Capsule()
                                .fill(hideCompressed ? Duck.primary : Duck.surface)
                                .overlay(
                                    Capsule().strokeBorder(hideCompressed ? Color.clear : Duck.hairline, lineWidth: 0.5)
                                )
                        )
                        .foregroundStyle(hideCompressed ? .white : Duck.ink)
                }
                .buttonStyle(.plain)
            }
            .padding(.horizontal, 16)
        }
    }

    private var summaryBanner: some View {
        HStack(spacing: 12) {
            VStack(alignment: .leading, spacing: 4) {
                Text("本机占用 \(Fmt.bytes(localTotalBytes))")
                    .font(.subheadline.weight(.semibold).monospacedDigit())
                    .foregroundStyle(Duck.ink)
                Text(cloudTotalBytes > 0 ? "另有 \(Fmt.bytes(cloudTotalBytes)) 仅存 iCloud 云端" : "当前分组均为本机文件")
                    .font(.caption.monospacedDigit())
                    .foregroundStyle(Duck.muted)
            }
            Spacer()
            if !recommendedItems.isEmpty {
                Button {
                    toggleRecommended()
                } label: {
                    Text(allRecommendedSelected ? "取消推荐" : "全选推荐 (\(recommendedItems.count))")
                        .font(.caption.weight(.semibold).monospacedDigit())
                        .padding(.horizontal, 12)
                        .padding(.vertical, 8)
                        .background(Capsule().fill(Duck.surfaceRaised))
                        .foregroundStyle(Duck.ink)
                }
                .buttonStyle(.plain)
            }
        }
        .padding(16)
        .duckCard()
        .padding(.horizontal, 16)
    }

    private func insightRow(_ item: PickedItem) -> some View {
        let local = isLocal(item.id)
        let isSelected = selected.contains(item.id)
        let is4K = item.asset.map { MediaLibrary.is4KVideo(asset: $0) } ?? false
        let isScreenRec = item.asset.map { MediaLibrary.isScreenRecording(asset: $0, filename: item.filename) } ?? false

        return HStack(spacing: 12) {
            AssetThumbView(asset: item.asset, fileURL: nil)
                .frame(width: 52, height: 52)
                .clipShape(RoundedRectangle(cornerRadius: 10, style: .continuous))
            VStack(alignment: .leading, spacing: 4) {
                Text(item.filename)
                    .font(.subheadline.weight(.medium))
                    .foregroundStyle(Duck.ink)
                    .lineLimit(1)
                HStack(spacing: 6) {
                    Text(item.kind == .video ? "视频" : "照片")
                        .font(.caption)
                        .foregroundStyle(Duck.muted)
                    if is4K {
                        badge("4K", color: Duck.accent)
                    }
                    if isScreenRec {
                        badge("录屏", color: Duck.muted)
                    }
                    if item.isLivePhoto {
                        badge("实况", color: Duck.muted)
                    }
                    if let mark = compressMarks[item.id] {
                        badge("已压 -\(Fmt.percent(mark.savedPercent))", color: Duck.green)
                    }
                    if !local {
                        Label("仅 iCloud", systemImage: "icloud")
                            .font(.caption2.weight(.medium))
                            .foregroundStyle(Duck.orange)
                    }
                }
            }
            Spacer()
            Text(Fmt.bytes(item.size))
                .font(.subheadline.weight(.semibold).monospacedDigit())
                .foregroundStyle(Duck.ink)
            if isSelected {
                Image(systemName: "checkmark.circle.fill")
                    .font(.title3)
                    .foregroundStyle(Duck.onYellow, Duck.duckYellow)
            } else {
                Image(systemName: "circle")
                    .font(.title3)
                    .foregroundStyle(Duck.muted.opacity(0.6))
            }
        }
        .padding(12)
        .background(
            RoundedRectangle(cornerRadius: 14, style: .continuous)
                .fill(Duck.surface)
                .overlay(
                    RoundedRectangle(cornerRadius: 14, style: .continuous)
                        .strokeBorder(isSelected ? Duck.duckYellow : Duck.hairline, lineWidth: isSelected ? 1.5 : 0.5)
                )
        )
    }

    private func badge(_ text: String, color: Color) -> some View {
        Text(text)
            .font(.caption2.weight(.medium))
            .padding(.horizontal, 6)
            .padding(.vertical, 2)
            .background(RoundedRectangle(cornerRadius: 4, style: .continuous).fill(color.opacity(0.14)))
            .foregroundStyle(Duck.ink)
    }

    private var bottomBar: some View {
        HStack(spacing: 12) {
            Text("已选 \(selectedItems.count) 项 · 共 \(Fmt.bytes(selectedTotal))")
                .font(.subheadline.weight(.semibold).monospacedDigit())
                .foregroundStyle(Duck.ink)
                .lineLimit(1)
                .minimumScaleFactor(0.8)
            Spacer()
            Button {
                pendingItems = selectedItems
                showSetup = true
            } label: {
                Text("压缩所选")
                    .font(.subheadline.weight(.semibold))
                    .foregroundStyle(selectedItems.isEmpty ? Duck.muted : .white)
                    .padding(.horizontal, 20)
                    .padding(.vertical, 12)
                    .background(Capsule().fill(selectedItems.isEmpty ? Duck.surfaceRaised : Duck.primary))
            }
            .buttonStyle(SquishButtonStyle())
            .disabled(selectedItems.isEmpty)
        }
        .padding(.horizontal, 16)
        .padding(.vertical, 12)
        .background(Duck.paper.overlay(alignment: .top) { duckHairline() })
    }

    private func toggle(_ id: String) {
        if selected.contains(id) {
            selected.remove(id)
        } else {
            selected.insert(id)
        }
    }

    private func toggleRecommended() {
        let ids = recommendedItems.map(\.id)
        if allRecommendedSelected {
            for id in ids {
                selected.remove(id)
            }
        } else {
            for id in ids {
                selected.insert(id)
            }
        }
    }

    private func load() {
        guard authStatus == .authorized || authStatus == .limited else { return }
        if assets.isEmpty {
            assets = MediaLibrary.fetchAssets(filter: nil)
            Task.detached {
                var s: [String: Int64] = [:]
                var n: [String: String] = [:]
                var localMap: [String: Bool] = [:]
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
                // 仅对最大的前 150 个候选探测本机可用状态，兼顾准确度与扫描速度
                let topCandidates = self.assets
                    .filter { (s[$0.localIdentifier] ?? 0) > 0 }
                    .sorted { (s[$0.localIdentifier] ?? 0) > (s[$1.localIdentifier] ?? 0) }
                    .prefix(150)
                for a in topCandidates {
                    localMap[a.localIdentifier] = MediaLibrary.isLocallyAvailable(of: a)
                }
                let finalS = s
                let finalN = n
                let finalLocal = localMap
                let finalMarks = SizeScanCache.loadMarks()
                await MainActor.run {
                    self.sizes = finalS
                    self.names = finalN
                    self.localFlags = finalLocal
                    self.compressMarks = finalMarks
                    self.scanDone = true
                }
            }
        }
    }
}
