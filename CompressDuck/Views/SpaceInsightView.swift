import SwiftUI
import Photos

/// 空间洞察工作台：渐进式首帧即显 + 6 路并发扫描 + 缓存复用本机状态 + 按特征分组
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
    @State private var rankedItems: [PickedItem] = []
    @State private var itemsByID: [String: PickedItem] = [:]
    @State private var localFlags: [String: Bool] = [:]
    @State private var compressMarks: [String: SizeScanCache.CompressMark] = [:]
    @State private var selected: Set<String> = []
    @State private var category: Category = .all
    @State private var localOnly = false
    @State private var hideCompressed = false
    @State private var scanDone = false
    @State private var scanTask: Task<Void, Never>?
    @State private var authStatus = PHPhotoLibrary.authorizationStatus(for: .readWrite)
    @State private var showSetup = false
    @State private var pendingItems: [PickedItem] = []

    private func matchesCategory(_ item: PickedItem) -> Bool {
        guard let asset = item.asset else { return false }
        switch category {
        case .all: return true
        case .largeVideo: return item.kind == .video
        case .video4K: return MediaLibrary.is4KVideo(asset: asset)
        case .screenRecording: return MediaLibrary.isScreenRecording(asset: asset, filename: item.filename)
        case .largePhoto: return item.kind == .photo
        }
    }

    private var filteredItems: [PickedItem] {
        Array(
            rankedItems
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
        filteredItems.filter { isLocal($0.id) }.reduce(Int64(0)) { $0 + $1.size }
    }

    private var cloudTotalBytes: Int64 {
        filteredItems.filter { !isLocal($0.id) }.reduce(Int64(0)) { $0 + $1.size }
    }

    private var selectedItems: [PickedItem] {
        selected.compactMap { itemsByID[$0] }.sorted { $0.size > $1.size }
    }

    private var selectedTotal: Int64 {
        selectedItems.reduce(Int64(0)) { $0 + $1.size }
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
            .onDisappear {
                scanTask?.cancel()
                scanTask = nil
            }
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
                        Text("正在补充未缓存素材的大小与本机状态…")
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
                        DuckFeedback.selection()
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
                        DuckFeedback.selection()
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
                Rectangle()
                    .fill(Duck.hairline)
                    .frame(width: 1, height: 20)
                    .padding(.horizontal, 4)
                Button {
                    DuckFeedback.selection()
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
                    DuckFeedback.selection()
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
                Text("当前 Top \(filteredItems.count) 本机占用 \(Fmt.bytes(localTotalBytes))")
                    .font(.subheadline.weight(.semibold).monospacedDigit())
                    .foregroundStyle(Duck.ink)
                Text(cloudTotalBytes > 0 ? "另有 \(Fmt.bytes(cloudTotalBytes)) 仅存 iCloud 云端（仅统计当前展示项）" : "当前展示项均为本机文件")
                    .font(.caption.monospacedDigit())
                    .foregroundStyle(Duck.muted)
            }
            Spacer()
            if !recommendedItems.isEmpty {
                Button {
                    DuckFeedback.light()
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
                .fill(isSelected ? Duck.duckYellow.opacity(0.06) : Duck.surface)
                .overlay(
                    RoundedRectangle(cornerRadius: 14, style: .continuous)
                        .strokeBorder(isSelected ? Duck.duckYellow : Duck.hairline, lineWidth: isSelected ? 1.5 : 0.5)
                )
        )
    }

    private func badge(_ text: String, color: Color) -> some View {
        Text(text)
            .font(.caption2.weight(.semibold))
            .padding(.horizontal, 6)
            .padding(.vertical, 2)
            .background(Capsule().fill(color.opacity(0.14)))
            .foregroundStyle(color)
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
            for id in ids { selected.remove(id) }
        } else {
            for id in ids { selected.insert(id) }
        }
    }

    private struct RankedEntry {
        let asset: PHAsset
        let size: Int64
        let name: String
        let isLocal: Bool?
    }

    private static func buildTopSnapshot(
        from measured: [RankedEntry]
    ) -> (items: [PickedItem], lookup: [String: PickedItem], localMap: [String: Bool]) {
        let sorted = measured.sorted { $0.size > $1.size }
        let keepPerCategory = 150
        let probeLocalPerCategory = 50
        var allCount = 0
        var videoCount = 0
        var uhdCount = 0
        var screenCount = 0
        var photoCount = 0
        var seen = Set<String>()
        var topItems: [PickedItem] = []
        var lookup: [String: PickedItem] = [:]
        var localMap: [String: Bool] = [:]

        for entry in sorted {
            if allCount >= keepPerCategory
                && videoCount >= keepPerCategory
                && uhdCount >= keepPerCategory
                && screenCount >= keepPerCategory
                && photoCount >= keepPerCategory {
                break
            }
            let a = entry.asset
            let isVideo = a.mediaType == .video
            let is4K = isVideo && MediaLibrary.is4KVideo(asset: a)
            let isScreen = isVideo && MediaLibrary.isScreenRecording(asset: a, filename: entry.name)

            var keep = false
            var shouldProbeLocal = false
            if allCount < keepPerCategory {
                if allCount < probeLocalPerCategory { shouldProbeLocal = true }
                allCount += 1
                keep = true
            }
            if isVideo && videoCount < keepPerCategory {
                if videoCount < probeLocalPerCategory { shouldProbeLocal = true }
                videoCount += 1
                keep = true
            }
            if is4K && uhdCount < keepPerCategory {
                if uhdCount < probeLocalPerCategory { shouldProbeLocal = true }
                uhdCount += 1
                keep = true
            }
            if isScreen && screenCount < keepPerCategory {
                if screenCount < probeLocalPerCategory { shouldProbeLocal = true }
                screenCount += 1
                keep = true
            }
            if !isVideo && photoCount < keepPerCategory {
                if photoCount < probeLocalPerCategory { shouldProbeLocal = true }
                photoCount += 1
                keep = true
            }

            guard keep else { continue }
            let id = a.localIdentifier
            if seen.insert(id).inserted {
                let item = PickedItem(
                    id: id,
                    kind: isVideo ? .video : .photo,
                    size: entry.size,
                    filename: entry.name,
                    asset: a,
                    fileURL: nil,
                    duration: isVideo ? a.duration : nil,
                    isLivePhoto: a.playbackStyle == .livePhoto
                )
                topItems.append(item)
                lookup[id] = item
            }
            if let cachedLocal = entry.isLocal {
                localMap[id] = cachedLocal
            } else if shouldProbeLocal && localMap[id] == nil {
                localMap[id] = MediaLibrary.isLocallyAvailable(of: a)
            }
        }
        return (topItems, lookup, localMap)
    }

    private func load() {
        guard authStatus == .authorized || authStatus == .limited else { return }
        guard rankedItems.isEmpty, scanTask == nil else { return }

        scanTask = Task.detached(priority: .userInitiated) {
            let fetched = MediaLibrary.sharedFetchResult(filter: nil)
            let cached = SizeScanCache.load().entries
            let initialMarks = SizeScanCache.loadMarks()

            var measured: [RankedEntry] = []
            measured.reserveCapacity(fetched.count)
            var need: [PHAsset] = []

            fetched.enumerateObjects { a, _, stop in
                if Task.isCancelled {
                    stop.pointee = true
                    return
                }
                let id = a.localIdentifier
                let modAt = a.modificationDate?.timeIntervalSince1970
                if let e = cached[id], SizeScanCache.isFresh(entry: e, assetModifiedAt: modAt) {
                    if e.size > 0 {
                        measured.append(RankedEntry(asset: a, size: e.size, name: e.name, isLocal: e.isLocal))
                    }
                } else {
                    need.append(a)
                }
            }
            guard !Task.isCancelled else { return }

            // 渐进式首帧：有缓存时立刻展示 Top 列表，无需等待剩余未缓存素材扫完
            if !measured.isEmpty && !need.isEmpty {
                let preview = Self.buildTopSnapshot(from: measured)
                await MainActor.run {
                    self.rankedItems = preview.items
                    self.itemsByID = preview.lookup
                    self.localFlags = preview.localMap
                    self.compressMarks = initialMarks
                }
            }

            if !need.isEmpty {
                var offset = 0
                while offset < need.count {
                    if Task.isCancelled { break }
                    let end = min(offset + 600, need.count)
                    let slice = Array(need[offset..<end])
                    offset = end
                    let scanned = await MediaLibrary.scanResourceBatch(slice, concurrency: 6)
                    if Task.isCancelled { break }
                    SizeScanCache.mergeAndSave(entries: scanned)
                    for asset in slice {
                        if let entry = scanned[asset.localIdentifier], entry.size > 0 {
                            measured.append(RankedEntry(
                                asset: asset,
                                size: entry.size,
                                name: entry.name,
                                isLocal: entry.isLocal
                            ))
                        }
                    }
                }
            }
            guard !Task.isCancelled else { return }

            let finalSnapshot = Self.buildTopSnapshot(from: measured)
            let finalMarks = SizeScanCache.loadMarks()
            await MainActor.run {
                self.rankedItems = finalSnapshot.items
                self.itemsByID = finalSnapshot.lookup
                self.localFlags = finalSnapshot.localMap
                self.compressMarks = finalMarks
                self.scanDone = true
                self.scanTask = nil
            }
        }
    }
}
