import SwiftUI
import Photos
import UniformTypeIdentifiers

struct LibraryPickerView: View {
    var onStart: ([PickedItem]) -> Void

    @Environment(\.dismiss) private var dismiss

    private enum SortOrder: String, CaseIterable, Identifiable {
        case sizeDesc
        case dateDesc
        var id: String { rawValue }
        var title: String {
            if self == .sizeDesc { return "占用最大" }
            return "最新优先"
        }
    }

    private struct SizeOption: Identifiable {
        let id: Int
        let label: String
        let bytes: Int64
    }

    @State private var authStatus = PHPhotoLibrary.authorizationStatus(for: .readWrite)
    @State private var filter: MediaKind?
    @State private var sort: SortOrder = .sizeDesc
    @State private var sizeFilterIndex = 0
    @State private var assets: [PHAsset] = []
    @State private var sortedAssets: [PHAsset] = []
    @State private var sizes: [String: Int64] = [:]
    @State private var names: [String: String] = [:]
    @State private var selectedOrder: [String] = []
    @State private var pickedFiles: [PickedItem] = []
    @State private var showSetup = false
    @State private var showFileImporter = false
    @State private var importError: String?
    @State private var sizeScanDone = false

    private var selectedSet: Set<String> {
        Set(selectedOrder)
    }

    private var picked: [PickedItem] {
        selectedOrder.compactMap { id in
            guard let asset = assets.first(where: { a in a.localIdentifier == id }) else { return nil }
            let name = names[id] ?? Fmt.defaultAssetName(asset)
            return PickedItem(
                id: id,
                kind: asset.mediaType == .video ? .video : .photo,
                size: sizes[id] ?? 0,
                filename: name,
                asset: asset,
                fileURL: nil,
                duration: asset.mediaType == .video ? asset.duration : nil,
                isLivePhoto: asset.playbackStyle == .livePhoto
            )
        }
    }

    private var allPicked: [PickedItem] {
        picked + pickedFiles
    }

    private var pickedTotal: Int64 {
        picked.reduce(Int64(0)) { acc, p in acc + p.size }
    }

    private var filesTotal: Int64 {
        pickedFiles.reduce(Int64(0)) { acc, p in acc + p.size }
    }

    var body: some View {
        NavigationStack {
            Group {
                if authStatus == .authorized || authStatus == .limited {
                    content
                } else if authStatus == .notDetermined {
                    permissionView(isDenied: false)
                } else {
                    permissionView(isDenied: true)
                }
            }
            .navigationTitle("选择素材")
            .navigationBarTitleDisplayMode(.inline)
            .toolbar {
                ToolbarItem(placement: .cancellationAction) {
                    Button("取消") { dismiss() }
                }
            }
            .task { await prepare() }
            .onReceive(NotificationCenter.default.publisher(for: UIApplication.didBecomeActiveNotification)) { _ in
                authStatus = MediaLibrary.authStatus
                refreshIfAuthorized()
            }
            .fileImporter(
                isPresented: $showFileImporter,
                allowedContentTypes: [UTType.movie, UTType.video, UTType.image],
                allowsMultipleSelection: true
            ) { result in
                handleImport(result)
            }
            .alert("导入失败", isPresented: .init(
                get: { importError != nil },
                set: { if !$0 { importError = nil } }
            )) {
                Button("好的", role: .cancel) {}
            } message: {
                Text(importError ?? "")
            }
            .sheet(isPresented: $showSetup) {
                if !allPicked.isEmpty {
                    CompressionSetupView(items: allPicked) { items in
                        onStart(items)
                    }
                }
            }
        }
    }

    private var content: some View {
        VStack(spacing: 0) {
            filterBar
            sizeBar
            if !pickedFiles.isEmpty {
                fileSection
            }
            if sortedAssets.isEmpty {
                emptyView
            } else {
                ScrollView {
                    LazyVGrid(
                        columns: [GridItem(.adaptive(minimum: 108), spacing: 2)],
                        spacing: 2
                    ) {
                        ForEach(sortedAssets, id: \.localIdentifier) { asset in
                            AssetCell(
                                asset: asset,
                                size: sizes[asset.localIdentifier],
                                index: selectedIndex(asset),
                                isSelected: selectedSet.contains(asset.localIdentifier)
                            ) {
                                toggle(asset)
                            }
                        }
                    }
                    .padding(.horizontal, 2)
                    .padding(.bottom, 90)
                }
            }
        }
        .safeAreaInset(edge: .bottom) { bottomBar }
    }

    private var filterBar: some View {
        HStack(spacing: 8) {
            Picker("类型", selection: $filter) {
                Text("全部").tag(MediaKind?.none)
                Text("视频").tag(MediaKind?.some(.video))
                Text("照片").tag(MediaKind?.some(.photo))
            }
            .labelsHidden()
            .pickerStyle(.segmented)
            .frame(width: 210)
            Spacer()
            Menu {
                Picker("排序", selection: $sort) {
                    ForEach(SortOrder.allCases) { o in
                        Text(o.title).tag(o)
                    }
                }
            } label: {
                Image(systemName: "arrow.up.arrow.down")
            }
            Button {
                showFileImporter = true
            } label: {
                Image(systemName: "folder")
            }
            .accessibilityLabel("从文件导入")
        }
        .padding(.horizontal, 16)
        .padding(.vertical, 8)
        .onChange(of: filter) { _, _ in
            sizeFilterIndex = 0
            reload()
        }
        .onChange(of: sort) { _, _ in resort() }
    }

    private var sizeBar: some View {
        ScrollView(.horizontal, showsIndicators: false) {
            HStack(spacing: 8) {
                ForEach(sizeOptions()) { opt in
                    Button {
                        sizeFilterIndex = opt.id
                        resort()
                    } label: {
                        Text(opt.label)
                            .font(.caption.weight(.semibold))
                            .padding(.horizontal, 12)
                            .padding(.vertical, 6)
                            .background(
                                Capsule().fill(
                                    sizeFilterIndex == opt.id
                                        ? Color.accentColor
                                        : Color(.tertiarySystemFill)
                                )
                            )
                            .foregroundStyle(sizeFilterIndex == opt.id ? Color.black : Color.primary)
                    }
                    .buttonStyle(.plain)
                }
                Spacer(minLength: 0)
            }
            .padding(.horizontal, 16)
        }
        .padding(.bottom, 6)
    }

    private var fileSection: some View {
        VStack(spacing: 6) {
            ForEach(pickedFiles) { f in
                HStack(spacing: 10) {
                    Image(systemName: f.kind == .video ? "video.fill" : "photo")
                        .foregroundStyle(Color.accentColor)
                        .frame(width: 22)
                    Text(f.filename)
                        .font(.subheadline)
                        .lineLimit(1)
                    Spacer()
                    Text(Fmt.bytes(f.size))
                        .font(.caption)
                        .foregroundStyle(.secondary)
                    Button {
                        removeFile(id: f.id)
                    } label: {
                        Image(systemName: "xmark.circle.fill")
                            .foregroundStyle(.tertiary)
                    }
                }
            }
        }
        .padding(10)
        .background(RoundedRectangle(cornerRadius: 12).fill(Color(.secondarySystemGroupedBackground)))
        .padding(.horizontal, 12)
        .padding(.bottom, 6)
    }

    private var emptyView: some View {
        VStack(spacing: 10) {
            Text("🦆")
                .font(.system(size: 52))
            Text("这里空空如也")
                .font(.headline)
            Text(sizeFilterIndex > 0 ? "没有符合大小筛选的素材，试试放宽条件" : "相册里没有符合条件的素材")
                .font(.subheadline)
                .foregroundStyle(.secondary)
        }
        .frame(maxWidth: .infinity, minHeight: 320)
    }

    private func permissionView(isDenied: Bool) -> some View {
        VStack(spacing: 16) {
            Text("🦆")
                .font(.system(size: 56))
            Text(isDenied ? "没有相册权限" : "需要访问你的相册")
                .font(.title3.weight(.semibold))
            Text("压缩鸭需要读取相册来选择要压缩的视频和照片，所有处理都在本机完成。")
                .font(.subheadline)
                .foregroundStyle(.secondary)
                .multilineTextAlignment(.center)
                .padding(.horizontal, 32)
            if isDenied {
                Button("去系统设置授权") { openSettings() }
                    .buttonStyle(.borderedProminent)
            }
        }
        .frame(maxWidth: .infinity, maxHeight: .infinity)
    }

    private var bottomBar: some View {
        HStack {
            VStack(alignment: .leading, spacing: 2) {
                Text("已选 \(allPicked.count) 项 · 共 \(Fmt.bytes(pickedTotal + filesTotal))")
                    .font(.subheadline.weight(.semibold))
                if !sizeScanDone {
                    Text("正在统计文件大小…")
                        .font(.caption2)
                        .foregroundStyle(.secondary)
                }
            }
            Spacer()
            Button {
                showSetup = true
            } label: {
                Text("下一步")
                    .font(.headline)
                    .padding(.horizontal, 22)
                    .padding(.vertical, 10)
            }
            .buttonStyle(.borderedProminent)
            .disabled(allPicked.isEmpty)
        }
        .padding(.horizontal, 16)
        .padding(.vertical, 12)
        .background(.bar)
    }

    // MARK: 数据

    private func prepare() async {
        if authStatus == .notDetermined {
            authStatus = await MediaLibrary.requestAccess()
        }
        refreshIfAuthorized()
    }

    private func refreshIfAuthorized() {
        guard authStatus == .authorized || authStatus == .limited else { return }
        if assets.isEmpty {
            assets = MediaLibrary.fetchAssets(filter: filter)
            resort()
            scanSizes()
        }
    }

    private func reload() {
        selectedOrder.removeAll()
        assets = MediaLibrary.fetchAssets(filter: filter)
        resort()
    }

    private func sizeOptions() -> [SizeOption] {
        let mb: Int64 = 1024 * 1024
        let gb: Int64 = 1024 * mb
        if filter == MediaKind.video {
            return [
                SizeOption(id: 0, label: "大小不限", bytes: 0),
                SizeOption(id: 1, label: "≥100MB", bytes: 100 * mb),
                SizeOption(id: 2, label: "≥500MB", bytes: 500 * mb),
                SizeOption(id: 3, label: "≥1GB", bytes: gb)
            ]
        }
        if filter == MediaKind.photo {
            return [
                SizeOption(id: 0, label: "大小不限", bytes: 0),
                SizeOption(id: 1, label: "≥1MB", bytes: mb),
                SizeOption(id: 2, label: "≥5MB", bytes: 5 * mb),
                SizeOption(id: 3, label: "≥10MB", bytes: 10 * mb)
            ]
        }
        return [
            SizeOption(id: 0, label: "大小不限", bytes: 0),
            SizeOption(id: 1, label: "≥10MB", bytes: 10 * mb),
            SizeOption(id: 2, label: "≥100MB", bytes: 100 * mb),
            SizeOption(id: 3, label: "≥500MB", bytes: 500 * mb)
        ]
    }

    private func currentSizeThreshold() -> Int64 {
        let opts = sizeOptions()
        let idx = min(max(0, sizeFilterIndex), opts.count - 1)
        return opts[idx].bytes
    }

    private func resort() {
        let threshold = currentSizeThreshold()
        var list = assets
        if threshold > 0 {
            list = assets.filter { a in
                (sizes[a.localIdentifier] ?? 0) >= threshold
            }
        }
        if sort == .dateDesc {
            sortedAssets = list.sorted { a, b in
                (a.creationDate ?? .distantPast) > (b.creationDate ?? .distantPast)
            }
        } else {
            sortedAssets = list.sorted { a, b in
                (sizes[a.localIdentifier] ?? -1) > (sizes[b.localIdentifier] ?? -1)
            }
        }
    }

    private func scanSizes() {
        let snapshot = assets
        Task.detached {
            var s: [String: Int64] = [:]
            var n: [String: String] = [:]
            for a in snapshot {
                s[a.localIdentifier] = MediaLibrary.fileSize(of: a) ?? 0
                n[a.localIdentifier] = MediaLibrary.originalFilename(of: a) ?? Fmt.defaultAssetName(a)
            }
            let finalS = s
            let finalN = n
            await MainActor.run {
                self.sizes.merge(finalS) { _, new in new }
                self.names.merge(finalN) { _, new in new }
                self.sizeScanDone = true
                self.resort()
            }
        }
    }

    private func toggle(_ asset: PHAsset) {
        let id = asset.localIdentifier
        if let idx = selectedOrder.firstIndex(of: id) {
            selectedOrder.remove(at: idx)
        } else {
            selectedOrder.append(id)
        }
    }

    private func selectedIndex(_ asset: PHAsset) -> Int? {
        selectedOrder.firstIndex(of: asset.localIdentifier).map { i in i + 1 }
    }

    private func removeFile(id: String) {
        guard let idx = pickedFiles.firstIndex(where: { f in f.id == id }) else { return }
        let item = pickedFiles.remove(at: idx)
        if let url = item.fileURL {
            try? FileManager.default.removeItem(at: url)
        }
    }

    private func handleImport(_ result: Result<[URL], Error>) {
        switch result {
        case .success(let urls):
            for url in urls {
                let scoped = url.startAccessingSecurityScopedResource()
                defer {
                    if scoped {
                        url.stopAccessingSecurityScopedResource()
                    }
                }
                do {
                    let item = try MediaLibrary.importFile(from: url)
                    if !pickedFiles.contains(where: { f in f.id == item.id }) {
                        pickedFiles.append(item)
                    }
                } catch {
                    importError = error.localizedDescription
                }
            }
        case .failure(let error):
            importError = error.localizedDescription
        }
    }

    private func openSettings() {
        guard let url = URL(string: UIApplication.openSettingsURLString) else { return }
        UIApplication.shared.open(url)
    }
}
