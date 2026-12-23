import SwiftUI
import Photos
import UniformTypeIdentifiers

/// 素材选择器（VideoDuck 式）：液态玻璃顶栏、按类型/大小筛选、按时间/大小排序、文件导入
struct LibraryPickerView: View {
    var onStart: ([PickedItem], CompressionOptions) -> Void

    @Environment(\.dismiss) private var dismiss
    @Environment(\.accessibilityReduceMotion) private var reduceMotion

    private enum SortOrder: String, CaseIterable, Identifiable {
        case timeDesc        // 默认：最新在前
        case timeAsc
        case sizeDesc
        case sizeAsc
        var id: String { rawValue }
        var title: String {
            switch self {
            case .timeDesc: return "时间从新到旧"
            case .timeAsc: return "时间从旧到新"
            case .sizeDesc: return "大小从大到小"
            case .sizeAsc: return "大小从小到大"
            }
        }
        static var defaultOrder: SortOrder { .timeDesc }
    }

    private struct SizeOption: Identifiable {
        let id: Int
        let label: String
        let bytes: Int64
    }

    @State private var authStatus = PHPhotoLibrary.authorizationStatus(for: .readWrite)
    @State private var filter: MediaKind?
    @State private var sort: SortOrder = SortOrder.defaultOrder
    @State private var sizeFilterBytes: Int64 = 0
    @State private var fetchResult: PHFetchResult<PHAsset>?
    /// 素材总数（从 fetchResult 取，惰性）
    private var assetCount: Int { fetchResult?.count ?? 0 }
    @State private var sizes: [String: Int64] = [:]
    @State private var names: [String: String] = [:]
    @State private var selectedOrder: [String] = []
    @State private var selectedSet: Set<String> = []
    @State private var selectedIndexMap: [String: Int] = [:]
    @State private var pickedFiles: [PickedItem] = []
    @State private var showSetup = false
    @State private var showFileImporter = false
    @State private var isImportingFiles = false
    @State private var importAlertTitle = "导入提示"
    @State private var importError: String?
    @State private var compressMarks: [String: SizeScanCache.CompressMark] = [:]
    @State private var hideCompressed = false
    @State private var previewItem: PickedItem?
    @State private var previewItemSet = false
    @State private var selectLimitReached = false
    @State private var renderCount = 120
    @State private var scanTask: Task<Void, Never>?
    @State private var listBuildTask: Task<Void, Never>?
    @State private var fetchLoadTask: Task<Void, Never>?
    @State private var listGeneration = 0
    @State private var fetchGeneration = 0
    @State private var shareSelected = false
    @State private var shareLimitReached = false
    /// true = sheet 内容已切换为队列页（原位替换，无 present/dismiss 竞态）
    @State private var showQueuePage = false

    /// 默认顺序且无大小/已压缩筛选时，直接按索引分页切片 PHFetchResult，无需全量枚举数万素材
    private var isFastPath: Bool {
        sort == .timeDesc && sizeFilterBytes == 0 && !hideCompressed
    }

    /// localIdentifier -> PickedItem（选中时快照）。跨筛选保留选择的关键：
    /// 之前选中项经当前 filter 的 assetIndex 解析，切换类型筛选必然丢选择。
    @State private var selectedItemsByID: [String: PickedItem] = [:]

    private var picked: [PickedItem] {
        selectedOrder.compactMap { selectedItemsByID[$0] }
    }

    private var allPicked: [PickedItem] {
        picked + pickedFiles
    }

    private var pickedTotal: Int64 {
        allPicked.reduce(Int64(0)) { acc, p in acc + p.size }
    }

    var body: some View {
        Group {
            if showQueuePage {
                // 队列页原位替换 picker 内容：点击"开始压缩"后零竞态直达队列（无 sheet 关闭动画窗口期）
                QueueView(onFinish: { dismiss() })
            } else {
                NavigationStack { rootContent }
            .frame(maxWidth: .infinity, maxHeight: .infinity)
            .background(Duck.paper.ignoresSafeArea())
            .navigationTitle("选择素材")
            .navigationBarTitleDisplayMode(.inline)
            .toolbar { toolbarContent }
            .task { await prepare() }
            .onDisappear {
                scanTask?.cancel()
                listBuildTask?.cancel()
                fetchLoadTask?.cancel()
            }
            .onReceive(NotificationCenter.default.publisher(for: UIApplication.didBecomeActiveNotification)) { _ in
                authStatus = MediaLibrary.authStatus
                refreshIfAuthorized()
            }
            .onReceive(NotificationCenter.default.publisher(for: AlbumChangeWatcher.didChangeNotification)) { _ in
                guard authStatus == .authorized || authStatus == .limited else { return }
                if let latest = MediaLibrary.cachedFetchResultIfReady(filter: filter) {
                    fetchResult = latest
                    rebuildDisplayList()
                }
            }
            .onChange(of: sort) { _, _ in
                renderCount = 120
                rebuildDisplayList()
            }
            .onChange(of: sizeFilterBytes) { _, _ in
                renderCount = 120
                rebuildDisplayList()
            }
            .onChange(of: hideCompressed) { _, _ in
                renderCount = 120
                rebuildDisplayList()
            }
            .fileImporter(
                isPresented: $showFileImporter,
                allowedContentTypes: [UTType.movie, UTType.video, UTType.image, UTType.folder],
                allowsMultipleSelection: true
            ) { result in
                handleImport(result)
            }
            .overlay {
                if isImportingFiles {
                    ZStack {
                        Color.black.opacity(0.22).ignoresSafeArea()
                        VStack(spacing: 12) {
                            ProgressView()
                            Text("正在读取所选文件")
                                .font(.subheadline.weight(.medium))
                                .foregroundStyle(Duck.ink)
                        }
                        .padding(.horizontal, 24)
                        .padding(.vertical, 20)
                        .background(RoundedRectangle(cornerRadius: 16, style: .continuous).fill(Duck.surface))
                    }
                }
            }
            .alert(importAlertTitle, isPresented: Binding(
                get: { importError != nil },
                set: { if !$0 { importError = nil } }
            ), actions: {
                Button("好的", role: .cancel) {}
            }, message: {
                Text(importError ?? "")
            })
            .alert("最多同时选择 500 项", isPresented: $selectLimitReached) {
                Button("知道了", role: .cancel) {}
            } message: {
                Text("已选中前 500 项。想清理更多，请先用大小筛选缩小范围，再分批处理。")
            }
            .alert("一次最多分享 100 项", isPresented: $shareLimitReached) {
                Button("知道了", role: .cancel) {}
            } message: {
                Text("一次分享太多素材容易失败，请分批分享（每批不超过 100 项）。")
            }
            .sheet(isPresented: $showSetup) {
                CompressionSetupView(items: allPicked) { items, options in
                    showQueuePage = true   // 先原位切到队列页（在 setup sheet 背后完成替换）
                    showSetup = false      // 再收起设置页：滑下即见队列，不经过首页
                    onStart(items, options)
                }
            }
            .sheet(isPresented: $previewItemSet, onDismiss: { previewItem = nil }) {
                if let item = previewItem {
                    AssetPreviewView(item: item)
                }
            }
            .sheet(isPresented: $shareSelected) {
                if !allPicked.isEmpty {
                    MediaShareSheet(items: allPicked)
                }
            }
            }
        }
    }

    @ViewBuilder
    private var rootContent: some View {
        Group {
            if authStatus == .authorized || authStatus == .limited {
                content
            } else if !pickedFiles.isEmpty {
                VStack(spacing: 0) {
                    HStack {
                        Text("已从文件导入 \(pickedFiles.count) 项")
                            .font(.subheadline.weight(.semibold))
                            .foregroundStyle(Duck.ink)
                        Spacer()
                        Button {
                            showFileImporter = true
                        } label: {
                            glassIcon(systemName: "folder.badge.plus", label: "继续导入", highlight: true)
                        }
                        .buttonStyle(SquishButtonStyle())
                    }
                    .padding(.horizontal, 16)
                    .padding(.vertical, 8)
                    fileSection
                    Spacer()
                }
                .safeAreaInset(edge: .bottom) { bottomBar }
            } else if authStatus == .notDetermined {
                permissionView(isDenied: false)
            } else {
                permissionView(isDenied: true)
            }
        }
        .frame(maxWidth: .infinity, maxHeight: .infinity)
        .background(Duck.paper.ignoresSafeArea())
    }

    @ToolbarContentBuilder
    private var toolbarContent: some ToolbarContent {
        ToolbarItem(placement: .cancellationAction) {
            Button {
                cleanupAndDismiss()
            } label: {
                Image(systemName: "xmark")
                    .font(.system(.body, design: .rounded).weight(.semibold))
            }
            .accessibilityLabel("关闭")
        }
    }

    // MARK: 主内容（VideoDuck 式玻璃顶栏 + 满贴网格 + 底部操作条）

    private var content: some View {
        VStack(spacing: 0) {
            glassHeader
            if !pickedFiles.isEmpty {
                fileSection
            }
            if fetchResult == nil {
                loadingView
            } else if assetCount == 0 {
                emptyView
            } else {
                grid
            }
        }
        .background(Duck.paper.ignoresSafeArea())
        .safeAreaInset(edge: .bottom) { bottomBar }
    }

    /// 顶栏：类型胶囊 + 排序菜单 + 大小筛选菜单 + 文件导入（玻璃质感大按钮）
    private var glassHeader: some View {
        HStack(spacing: 12) {
            Menu {
                Button {
                    switchKind(nil)
                } label: {
                    if filter == nil {
                        Label("全部", systemImage: "checkmark")
                    } else {
                        Text("全部")
                    }
                }
                Button {
                    switchKind(.video)
                } label: {
                    if filter == .video {
                        Label("视频", systemImage: "checkmark")
                    } else {
                        Text("视频")
                    }
                }
                Button {
                    switchKind(.photo)
                } label: {
                    if filter == .photo {
                        Label("照片", systemImage: "checkmark")
                    } else {
                        Text("照片")
                    }
                }
            } label: {
                HStack(spacing: 8) {
                    Text(headerTitle)
                        .font(.subheadline.weight(.semibold).monospacedDigit())
                    Image(systemName: "chevron.down")
                        .font(.caption.weight(.semibold))
                }
                .foregroundStyle(Duck.ink)
                .padding(.horizontal, 16)
                .frame(minHeight: 44)
                .background(
                    Capsule()
                        .fill(Duck.surface)
                        .overlay(Capsule().strokeBorder(Duck.hairline, lineWidth: 0.5))
                )
            }

            Spacer()

            Menu {
                Picker("排序", selection: $sort) {
                    ForEach(SortOrder.allCases) { order in
                        Text(order.title).tag(order)
                    }
                }
                Divider()
                Picker("大小", selection: $sizeFilterBytes) {
                    ForEach(sizeOptions()) { opt in
                        Text(opt.label).tag(opt.bytes)
                    }
                }
                Divider()
                Toggle("隐藏已压缩", isOn: $hideCompressed)
                Divider()
                Button {
                    selectAllFiltered()
                } label: {
                    Label("全选当前筛选结果", systemImage: "checkmark.circle")
                }
                if !selectedOrder.isEmpty {
                    Button(role: .destructive) {
                        selectedOrder.removeAll()
                        selectedSet.removeAll()
                        selectedIndexMap.removeAll()
                        selectedItemsByID.removeAll()
                    } label: {
                        Label("取消全部选择", systemImage: "xmark.circle")
                    }
                }
            } label: {
                glassIcon(systemName: "line.3.horizontal.decrease.circle", label: "大小筛选", highlight: sizeFilterBytes > 0 || hideCompressed)
            }

            Button {
                showFileImporter = true
            } label: {
                glassIcon(systemName: "folder", label: "从文件导入", highlight: !pickedFiles.isEmpty)
            }
            .buttonStyle(SquishButtonStyle())
        }
        .padding(.horizontal, 16)
        .padding(.vertical, 8)
    }

    private var headerTitle: String {
        let count = assetCount
        switch filter {
        case .video: return "视频 · \(count)"
        case .photo: return "照片 · \(count)"
        case nil: return "全部 · \(count)"
        }
    }

    private func glassIcon(systemName: String, label: String, highlight: Bool = false) -> some View {
        Image(systemName: systemName)
            .font(.body.weight(.medium))
            .foregroundStyle(highlight ? Duck.accent : Duck.ink)
            .frame(width: 44, height: 44)
            .background(
                Circle()
                    .fill(Duck.surface)
                    .overlay(Circle().strokeBorder(highlight ? Duck.accent.opacity(0.45) : Duck.hairline, lineWidth: 0.5))
            )
            .accessibilityLabel(label)
    }

    private func switchKind(_ kind: MediaKind?) {
        DuckFeedback.selection()
        withAnimation(reduceMotion ? nil : DuckMotion.snap) {
            filter = kind
            sizeFilterBytes = 0
        }
        renderCount = 120
        // 切换类型：优先复用已缓存 PHFetchResult，未完成扫描时切换为当前类型优先扫描
        reloadFetchResult(triggerScan: true)
    }

    /// 按 filter 重建 fetchResult：已缓存时零等待直接复用；未缓存时后台构建避免阻塞主线程
    private func reloadFetchResult(triggerScan: Bool = false) {
        let targetFilter = filter
        fetchGeneration += 1
        let gen = fetchGeneration
        fetchLoadTask?.cancel()

        if let cached = MediaLibrary.cachedFetchResultIfReady(filter: targetFilter) {
            fetchResult = cached
            rebuildDisplayList()
            if triggerScan {
                scanSizes()
            }
            return
        }

        fetchResult = nil
        displayAssets = []
        fetchLoadTask = Task.detached(priority: .userInitiated) {
            let result = MediaLibrary.sharedFetchResult(filter: targetFilter)
            guard !Task.isCancelled else { return }
            await MainActor.run {
                guard gen == self.fetchGeneration else { return }
                self.fetchResult = result
                self.rebuildDisplayList()
                if triggerScan {
                    self.scanSizes()
                }
            }
        }
    }

    /// 网格：3 列满贴（间距 1pt，与 VideoDuck 一致）；扫描未完成时已扫到的照样显示
    private var grid: some View {
        let totalCount = isFastPath ? assetCount : displayAssets.count
        return ScrollView {
            LazyVGrid(columns: [GridItem(.flexible(), spacing: 1), GridItem(.flexible(), spacing: 1), GridItem(.flexible(), spacing: 1)], spacing: 1) {
                ForEach(displayAssets.prefix(renderCount), id: \.localIdentifier) { asset in
                    AssetCell(
                        asset: asset,
                        size: sizes[asset.localIdentifier],
                        index: selectedIndexMap[asset.localIdentifier],
                        isSelected: selectedSet.contains(asset.localIdentifier),
                        compressMark: compressMarks[asset.localIdentifier]?.savedPercent
                    ) {
                        toggle(asset)
                    }
                }
                if renderCount < totalCount {
                    Color.clear
                        .frame(height: 1)
                        .onAppear {
                            loadMore()
                        }
                }
            }
            .padding(.horizontal, 1)
        }
    }

    /// 通过筛选 + 排序后的素材（fast path 仅切片前 renderCount 项，自定义排序/筛选在后台线程执行）
    @State private var displayAssets: [PHAsset] = []

    private func loadMore() {
        let previous = renderCount
        renderCount += 120
        guard isFastPath, let result = fetchResult else { return }
        let total = result.count
        guard previous < total else { return }
        let end = min(renderCount, total)
        let slice = result.objects(at: IndexSet(integersIn: previous..<end))
        displayAssets.append(contentsOf: slice)
        MediaLibrary.preheatThumbnails(for: Array(slice.prefix(60)), pixelSize: AssetCell.thumbnailPixelSize)
    }

    private func rebuildDisplayList() {
        listBuildTask?.cancel()
        listGeneration += 1
        let gen = listGeneration

        guard let result = fetchResult else {
            displayAssets = []
            return
        }

        if isFastPath {
            let end = min(renderCount, result.count)
            guard end > 0 else {
                displayAssets = []
                return
            }
            let slice = result.objects(at: IndexSet(integersIn: 0..<end))
            displayAssets = slice
            MediaLibrary.preheatThumbnails(for: Array(slice.prefix(60)), pixelSize: AssetCell.thumbnailPixelSize)
            return
        }

        let currentFilter = filter
        let currentSort = sort
        let currentSizeFilter = sizeFilterBytes
        let currentHideCompressed = hideCompressed
        let sizesSnapshot = sizes
        let marksSnapshot = compressMarks

        listBuildTask = Task.detached(priority: .userInitiated) {
            let fetched = MediaLibrary.sharedFetchResult(filter: currentFilter)
            var list: [PHAsset] = []
            list.reserveCapacity(fetched.count)
            fetched.enumerateObjects { asset, _, stop in
                if Task.isCancelled {
                    stop.pointee = true
                    return
                }
                if currentSizeFilter > 0 && (sizesSnapshot[asset.localIdentifier] ?? 0) < currentSizeFilter {
                    return
                }
                if currentHideCompressed && marksSnapshot[asset.localIdentifier] != nil {
                    return
                }
                list.append(asset)
            }
            guard !Task.isCancelled else { return }
            switch currentSort {
            case .timeDesc:
                break
            case .timeAsc:
                list.reverse()
            case .sizeDesc, .sizeAsc:
                let desc = (currentSort == .sizeDesc)
                var keyed = list.map { a in (a, sizesSnapshot[a.localIdentifier] ?? (desc ? Int64(-1) : Int64.max)) }
                keyed.sort { desc ? $0.1 > $1.1 : $0.1 < $1.1 }
                list = keyed.map { $0.0 }
            }
            guard !Task.isCancelled else { return }
            let finalList = list
            await MainActor.run {
                guard gen == self.listGeneration else { return }
                self.displayAssets = finalList
            }
        }
    }

    private var fileSection: some View {
        ScrollView {
            VStack(spacing: 4) {
                ForEach(pickedFiles) { f in
                    HStack(spacing: 12) {
                        Image(systemName: f.kind == .video ? "video" : "photo")
                            .foregroundStyle(Duck.accent)
                            .frame(width: 24)
                        Text(f.filename)
                            .font(.subheadline)
                            .foregroundStyle(Duck.ink)
                            .lineLimit(1)
                        Spacer()
                        Text(Fmt.bytes(f.size))
                            .font(.caption.monospacedDigit())
                            .foregroundStyle(Duck.muted)
                        Button {
                            removeFile(id: f.id)
                        } label: {
                            Image(systemName: "xmark.circle.fill")
                                .font(.body)
                                .foregroundStyle(Duck.muted)
                                .frame(minWidth: 44, minHeight: 44)
                                .contentShape(Rectangle())
                        }
                        .accessibilityLabel("移除 \(f.filename)")
                    }
                }
            }
            .padding(.horizontal, 12)
            .padding(.vertical, 8)
        }
        .frame(maxHeight: pickedFiles.count > 3 ? 168 : nil)
        .fixedSize(horizontal: false, vertical: pickedFiles.count <= 3)
        .duckCard()
        .padding(.horizontal, 16)
        .padding(.top, 8)
        .padding(.bottom, 8)
    }

    /// 加载态：fetchResult 尚未就绪（首帧到 prepare 完成之间），全出血铺满
    private var loadingView: some View {
        VStack(spacing: 12) {
            ProgressView()
            Text("正在整理相册")
                .font(.subheadline)
                .foregroundStyle(Duck.muted)
        }
        .frame(maxWidth: .infinity, maxHeight: .infinity)
        .background(Duck.paper.ignoresSafeArea())
    }

    private var emptyView: some View {
        VStack(spacing: 12) {
            Image(systemName: "photo.on.rectangle.angled")
                .font(.system(size: 40, weight: .light))
                .foregroundStyle(Duck.muted)
            Text(sizeFilterBytes > 0 ? "没有符合大小筛选的素材" : "这里空空如也")
                .font(.headline.weight(.semibold))
                .foregroundStyle(Duck.ink)
            Text(sizeFilterBytes > 0 ? "试试放宽条件" : "相册里没有符合条件的素材")
                .font(.subheadline)
                .foregroundStyle(Duck.muted)
        }
        .frame(maxWidth: .infinity, maxHeight: .infinity)
        .background(Duck.paper.ignoresSafeArea())
    }

    private func permissionView(isDenied: Bool) -> some View {
        VStack(spacing: 16) {
            Image(systemName: "photo.stack")
                .font(.system(size: 44, weight: .light))
                .foregroundStyle(Duck.muted)
            Text("需要访问你的相册")
                .font(.title3.weight(.semibold))
                .foregroundStyle(Duck.ink)
            Text("压缩鸭需要读取相册来选择要压缩的视频和照片，所有处理都在本机完成。")
                .font(.subheadline)
                .foregroundStyle(Duck.muted)
                .multilineTextAlignment(.center)
                .padding(.horizontal, 32)
            if isDenied {
                Button {
                    openSettings()
                } label: {
                    Text("去系统设置授权")
                        .font(.subheadline.weight(.semibold))
                        .foregroundStyle(.white)
                        .padding(.horizontal, 24)
                        .padding(.vertical, 12)
                        .background(Capsule().fill(Duck.primary))
                }
                .buttonStyle(SquishButtonStyle())
                .padding(.top, 8)
            }
            Button {
                showFileImporter = true
            } label: {
                Label("从文件或文件夹导入", systemImage: "folder")
                    .font(.subheadline.weight(.semibold))
                    .foregroundStyle(Duck.ink)
                    .padding(.horizontal, 24)
                    .padding(.vertical, 12)
                    .background(Capsule().fill(Duck.surfaceRaised))
            }
            .buttonStyle(SquishButtonStyle())
            .padding(.top, 4)
        }
        .frame(maxWidth: .infinity, maxHeight: .infinity)
        .background(Duck.paper.ignoresSafeArea())
    }

    /// 底部操作条：单行统计 + 大按钮（大小扫描静默后台进行，大小逐格原位补上）
    private var bottomBar: some View {
        VStack(spacing: 0) {
            HStack(spacing: 8) {
                Button {
                    if let first = allPicked.first {
                        previewItem = first
                        previewItemSet = true
                    }
                } label: {
                    Image(systemName: "play.circle")
                        .font(.system(size: 22))
                        .foregroundStyle(Duck.ink)
                        .frame(minWidth: 44, minHeight: 44)
                        .contentShape(Rectangle())
                }
                .buttonStyle(SquishButtonStyle())
                .disabled(allPicked.isEmpty)
                .accessibilityLabel("预览第一个选中项")
                .opacity(allPicked.isEmpty ? 0.35 : 1)
                Text(bottomSummary)
                    .font(.subheadline.weight(.semibold).monospacedDigit())
                    .foregroundStyle(Duck.ink)
                    .lineLimit(1)
                    .minimumScaleFactor(0.8)
                Spacer(minLength: 4)
                Button {
                    if allPicked.count > Self.shareLimit {
                        shareLimitReached = true
                    } else {
                        shareSelected = true
                    }
                } label: {
                    Image(systemName: "square.and.arrow.up")
                        .font(.system(size: 20))
                        .foregroundStyle(Duck.ink)
                        .frame(minWidth: 44, minHeight: 44)
                        .contentShape(Rectangle())
                }
                .buttonStyle(SquishButtonStyle())
                .disabled(allPicked.isEmpty)
                .opacity(allPicked.isEmpty ? 0.35 : 1)
                .accessibilityLabel("分享选中项")
                Button {
                    showSetup = true
                } label: {
                    HStack(spacing: 8) {
                        Image(systemName: "arrow.down.circle.fill")
                            .font(.subheadline.weight(.semibold))
                        Text("下一步")
                            .font(.subheadline.weight(.semibold))
                            .fixedSize()
                    }
                    .foregroundStyle(allPicked.isEmpty ? Duck.muted : .white)
                    .padding(.horizontal, 20)
                    .padding(.vertical, 12)
                    .background(Capsule().fill(allPicked.isEmpty ? Duck.surfaceRaised : Duck.primary))
                }
                .buttonStyle(SquishButtonStyle())
                .disabled(allPicked.isEmpty)
            }
            .padding(.horizontal, 12)
            .padding(.vertical, 12)
        }
        .background(Duck.paper.overlay(alignment: .top) { duckHairline() })
    }

    private var bottomSummary: String {
        if allPicked.isEmpty {
            return assetCount > 0 ? "共 \(assetCount) 项" : "暂无素材"
        }
        return "已选 \(allPicked.count) 项 · \(Fmt.bytes(pickedTotal))"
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
        guard fetchResult == nil else { return }
        compressMarks = SizeScanCache.loadMarks()
        reloadFetchResult(triggerScan: true)
    }

    /// 大小扫描：内存/持久缓存优先 + 按素材 modificationDate 增量判断，不再因单张变更全库重扫。
    /// 首屏 120 项优先回传，每 2000 条新扫描增量落盘，关闭页面也会保留进度。
    private func scanSizes() {
        scanTask?.cancel()
        let currentFilter = filter
        scanTask = Task.detached(priority: .utility) {
            let fetched = MediaLibrary.sharedFetchResult(filter: currentFilter)
            let store = SizeScanCache.load()
            let cached = store.entries

            var bootS: [String: Int64] = [:]
            var bootN: [String: String] = [:]
            var needScan: [PHAsset] = []

            fetched.enumerateObjects { a, _, stop in
                if Task.isCancelled {
                    stop.pointee = true
                    return
                }
                let id = a.localIdentifier
                let modAt = a.modificationDate?.timeIntervalSince1970
                if let e = cached[id], SizeScanCache.isFresh(entry: e, assetModifiedAt: modAt) {
                    bootS[id] = e.size
                    bootN[id] = e.name
                } else {
                    needScan.append(a)
                }
            }
            guard !Task.isCancelled else { return }

            if !bootS.isEmpty {
                let s0 = bootS
                let n0 = bootN
                await MainActor.run {
                    self.sizes.merge(s0) { _, new in new }
                    self.names.merge(n0) { _, new in new }
                    if self.sort == .sizeDesc || self.sort == .sizeAsc || self.sizeFilterBytes > 0 {
                        self.rebuildDisplayList()
                    }
                }
            }
            guard !needScan.isEmpty else { return }

            var batchS: [String: Int64] = [:]
            var batchN: [String: String] = [:]
            var pendingPersist: [String: SizeScanCache.Entry] = [:]
            var sinceFlush = 0
            var flushedFirstScreen = false

            for a in needScan {
                if Task.isCancelled { break }
                let id = a.localIdentifier
                let modAt = a.modificationDate?.timeIntervalSince1970
                let info = MediaLibrary.resourceInfo(of: a)
                let size = info?.size ?? 0
                let name = info?.name ?? Fmt.defaultAssetName(a)
                batchS[id] = size
                batchN[id] = name
                pendingPersist[id] = SizeScanCache.Entry(size: size, name: name, modifiedAt: modAt)
                sinceFlush += 1

                let threshold = flushedFirstScreen ? 500 : 120
                if sinceFlush >= threshold {
                    flushedFirstScreen = true
                    let flushS = batchS
                    let flushN = batchN
                    batchS.removeAll(keepingCapacity: true)
                    batchN.removeAll(keepingCapacity: true)
                    sinceFlush = 0
                    await MainActor.run {
                        self.sizes.merge(flushS) { _, new in new }
                        self.names.merge(flushN) { _, new in new }
                        if self.sort == .sizeDesc || self.sort == .sizeAsc || self.sizeFilterBytes > 0 {
                            self.rebuildDisplayList()
                        }
                    }
                }
                if pendingPersist.count >= 2000 {
                    let checkpoint = pendingPersist
                    pendingPersist.removeAll(keepingCapacity: true)
                    SizeScanCache.mergeAndSave(entries: checkpoint)
                }
            }

            if !pendingPersist.isEmpty {
                SizeScanCache.mergeAndSave(entries: pendingPersist)
            }
            guard !Task.isCancelled else { return }
            let flushS = batchS
            let flushN = batchN
            await MainActor.run {
                if !flushS.isEmpty {
                    self.sizes.merge(flushS) { _, new in new }
                    self.names.merge(flushN) { _, new in new }
                }
                if self.sort == .sizeDesc || self.sort == .sizeAsc || self.sizeFilterBytes > 0 {
                    self.rebuildDisplayList()
                }
            }
        }
    }

    private func sizeOptions() -> [SizeOption] {
        let mb: Int64 = 1024 * 1024
        if filter == MediaKind.video {
            return [
                SizeOption(id: 0, label: "全部大小", bytes: 0),
                SizeOption(id: 1, label: "大于 50MB", bytes: 50 * mb),
                SizeOption(id: 2, label: "大于 100MB", bytes: 100 * mb),
                SizeOption(id: 3, label: "大于 250MB", bytes: 250 * mb),
                SizeOption(id: 4, label: "大于 500MB", bytes: 500 * mb)
            ]
        }
        if filter == MediaKind.photo {
            return [
                SizeOption(id: 0, label: "全部大小", bytes: 0),
                SizeOption(id: 1, label: "大于 1MB", bytes: mb),
                SizeOption(id: 2, label: "大于 5MB", bytes: 5 * mb),
                SizeOption(id: 3, label: "大于 10MB", bytes: 10 * mb),
                SizeOption(id: 4, label: "大于 50MB", bytes: 50 * mb)
            ]
        }
        return [
            SizeOption(id: 0, label: "全部大小", bytes: 0),
            SizeOption(id: 1, label: "大于 10MB", bytes: 10 * mb),
            SizeOption(id: 2, label: "大于 50MB", bytes: 50 * mb),
            SizeOption(id: 3, label: "大于 100MB", bytes: 100 * mb),
            SizeOption(id: 4, label: "大于 250MB", bytes: 250 * mb)
        ]
    }

    /// 全选上限：超过 500 项时网格渲染与压缩队列都会卡顿；超限只选前 500 并提示
    static let selectAllLimit = 500

    /// 分享上限：MediaShareSheet 需把每项拷出临时文件，太多会拖垮拷贝与系统分享面板
    static let shareLimit = 100

    private func selectAllFiltered() {
        DuckFeedback.light()
        if isFastPath, let result = fetchResult {
            result.enumerateObjects { asset, _, stop in
                let id = asset.localIdentifier
                if !selectedSet.contains(id) {
                    if selectedOrder.count >= Self.selectAllLimit {
                        selectLimitReached = true
                        stop.pointee = true
                        return
                    }
                    selectedOrder.append(id)
                    selectedSet.insert(id)
                    selectedIndexMap[id] = selectedOrder.count
                    selectedItemsByID[id] = makePickedItem(asset)
                }
            }
            return
        }
        for asset in displayAssets where !selectedSet.contains(asset.localIdentifier) {
            if selectedOrder.count >= Self.selectAllLimit {
                selectLimitReached = true
                break
            }
            let id = asset.localIdentifier
            selectedOrder.append(id)
            selectedSet.insert(id)
            selectedIndexMap[id] = selectedOrder.count
            selectedItemsByID[id] = makePickedItem(asset)
        }
    }

    /// 选中时快照 PickedItem（size/name 取当前扫描缓存，缺了走估算兜底）
    private func makePickedItem(_ asset: PHAsset) -> PickedItem {
        let id = asset.localIdentifier
        return PickedItem(
            id: id,
            kind: asset.mediaType == .video ? .video : .photo,
            size: sizes[id] ?? MediaLibrary.estimateAssetSize(asset),
            filename: names[id] ?? Fmt.defaultAssetName(asset),
            asset: asset,
            fileURL: nil,
            duration: asset.mediaType == .video ? asset.duration : nil,
            isLivePhoto: asset.playbackStyle == .livePhoto
        )
    }

    private func toggle(_ asset: PHAsset) {
        let id = asset.localIdentifier
        if selectedSet.contains(id) {
            selectedSet.remove(id)
            selectedIndexMap.removeValue(forKey: id)
            if let idx = selectedOrder.firstIndex(of: id) {
                selectedOrder.remove(at: idx)
                for i in idx..<selectedOrder.count {
                    selectedIndexMap[selectedOrder[i]] = i + 1
                }
            }
            selectedItemsByID.removeValue(forKey: id)
        } else {
            if selectedOrder.count >= Self.selectAllLimit {
                selectLimitReached = true
                return
            }
            selectedOrder.append(id)
            selectedSet.insert(id)
            selectedIndexMap[id] = selectedOrder.count
            selectedItemsByID[id] = makePickedItem(asset)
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

    private func cleanupAndDismiss() {
        for f in pickedFiles {
            if let url = f.fileURL {
                try? FileManager.default.removeItem(at: url)
            }
        }
        dismiss()
    }

    private func handleImport(_ result: Result<[URL], Error>) {
        switch result {
        case .success(let urls):
            guard !urls.isEmpty else { return }
            isImportingFiles = true
            Task.detached(priority: .userInitiated) {
                let outcome = MediaLibrary.importFromPickerURLs(urls)
                await MainActor.run {
                    isImportingFiles = false
                    for item in outcome.items {
                        if !pickedFiles.contains(where: { f in f.filename == item.filename && f.size == item.size }) {
                            pickedFiles.append(item)
                        } else if let dupURL = item.fileURL {
                            try? FileManager.default.removeItem(at: dupURL)
                        }
                    }
                    if let err = outcome.firstError {
                        importAlertTitle = outcome.items.isEmpty ? "导入失败" : "部分文件未导入"
                        importError = err
                    } else if outcome.items.isEmpty && outcome.skippedUnsupported > 0 {
                        importAlertTitle = "无法导入"
                        importError = "所选文件夹中没有受支持的视频或照片（已跳过 \(outcome.skippedUnsupported) 个不支持的文件）。"
                    } else if outcome.skippedUnsupported > 0 {
                        importAlertTitle = "部分文件已跳过"
                        importError = "已导入 \(outcome.items.count) 项，跳过 \(outcome.skippedUnsupported) 个不支持的文件（如 MKV / AVI / WebM 或非媒体文件）。"
                    }
                }
            }
        case .failure(let error):
            importAlertTitle = "导入失败"
            importError = error.localizedDescription
        }
    }

    private func openSettings() {
        guard let url = URL(string: UIApplication.openSettingsURLString) else { return }
        UIApplication.shared.open(url)
    }
}
