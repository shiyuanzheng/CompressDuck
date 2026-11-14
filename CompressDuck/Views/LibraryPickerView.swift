import SwiftUI
import Photos
import UniformTypeIdentifiers

/// 素材选择器（VideoDuck 式）：液态玻璃顶栏、按类型/大小筛选、按时间/大小排序、文件导入
struct LibraryPickerView: View {
    var onStart: ([PickedItem], CompressionOptions) -> Void

    @Environment(\.dismiss) private var dismiss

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
    @State private var pickedFiles: [PickedItem] = []
    @State private var showSetup = false
    @State private var showFileImporter = false
    @State private var importError: String?
    @State private var compressMarks: [String: SizeScanCache.CompressMark] = [:]
    @State private var showSortMenu = false
    @State private var previewItem: PickedItem?
    @State private var previewItemSet = false
    @State private var selectLimitReached = false
    @State private var isLoadingAssets = false
    @State private var renderCount = 120
    @State private var scanVersion = 0
    @State private var shareSelected = false
    @State private var shareLimitReached = false
    /// true = sheet 内容已切换为队列页（原位替换，无 present/dismiss 竞态）
    @State private var showQueuePage = false

    private var selectedSet: Set<String> {
        Set(selectedOrder)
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
            .alert("导入失败", isPresented: Binding(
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
                Text("素材太多，需要先把每一项拷出临时文件，系统分享面板会扛不住。请分批分享。")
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
                HStack(spacing: 7) {
                    Text(headerTitle)
                        .font(.system(.body, design: .rounded).weight(.semibold))
                    Image(systemName: "chevron.down")
                        .font(.caption.weight(.bold))
                }
                .foregroundStyle(Duck.ink)
                .padding(.horizontal, 16)
                .padding(.vertical, 11)
                .background(Capsule().fill(Duck.surface).glassEffect(.regular.interactive()))
            }

            Spacer()

            Menu {
                Picker("大小", selection: $sizeFilterBytes) {
                    ForEach(sizeOptions()) { opt in
                        Text(opt.label).tag(opt.bytes)
                    }
                }
                Divider()
                Button {
                    selectAllFiltered()
                } label: {
                    Label("全选当前筛选结果", systemImage: "checkmark.circle")
                }
                if !selectedOrder.isEmpty {
                    Button(role: .destructive) {
                        selectedOrder.removeAll()
                        selectedItemsByID.removeAll()
                    } label: {
                        Label("取消全部选择", systemImage: "xmark.circle")
                    }
                }
            } label: {
                glassIcon(systemName: "line.3.horizontal.decrease.circle", label: "大小筛选", highlight: sizeFilterBytes > 0)
            }

            Button {
                showFileImporter = true
            } label: {
                glassIcon(systemName: "folder", label: "从文件导入", highlight: !pickedFiles.isEmpty)
            }
            .buttonStyle(SquishButtonStyle())
        }
        .padding(.horizontal, 14)
        .padding(.vertical, 8)
    }

    private var headerTitle: String {
        let count = assetCount
        let kindName: String
        switch filter {
        case .video: kindName = "视频"
        case .photo: kindName = "照片"
        case nil: kindName = "文件"
        }
        return "\(count) 个\(kindName)"
    }

    private func glassIcon(systemName: String, label: String, highlight: Bool = false) -> some View {
        Image(systemName: systemName)
            .font(.system(.body, design: .rounded).weight(.semibold))
            .foregroundStyle(highlight ? Duck.yellowDeep : Duck.ink)
            .frame(width: 44, height: 44)
            .background(Circle().fill(Duck.surface).glassEffect(.regular.interactive()))
            .accessibilityLabel(label)
    }

    @ViewBuilder
    private var typeMenuItems: some View {
        Button("全部") { switchKind(nil) }
        Button("视频") { switchKind(.video) }
        Button("照片") { switchKind(.photo) }
    }

    private func switchKind(_ kind: MediaKind?) {
        DuckFeedback.selection()
        withAnimation(.snappy(duration: 0.25)) {
            filter = kind
            sizeFilterBytes = 0
        }
        renderCount = 120
        // 切换类型：PHFetchResult 直接换数据源（惰性，瞬时）。
        // 选中项保留在 selectedItemsByID 里，跨筛选不清空（与系统相册多选一致）。
        reloadFetchResult()
    }

    /// 按 filter 重建 fetchResult（惰性集合，瞬时完成）
    private func reloadFetchResult() {
        // app 级共享缓存：sheet 重复打开直接复用（第二次进入秒开的关键）
        fetchResult = MediaLibrary.sharedFetchResult(filter: filter)
        rebuildDisplayList()
    }

    /// 网格：3 列满贴（间距 1pt，与 VideoDuck 一致）；扫描未完成时已扫到的照样显示
    private var grid: some View {
        ScrollView {
            LazyVGrid(columns: [GridItem(.flexible(), spacing: 1), GridItem(.flexible(), spacing: 1), GridItem(.flexible(), spacing: 1)], spacing: 1) {
                ForEach(displayAssets.prefix(renderCount), id: \.localIdentifier) { asset in
                    AssetCell(
                        asset: asset,
                        size: sizes[asset.localIdentifier],
                        index: selectedIndex(asset),
                        isSelected: selectedSet.contains(asset.localIdentifier),
                        compressMark: compressMarks[asset.localIdentifier]?.savedPercent
                    ) {
                        toggle(asset)
                    }
                }
                if renderCount < displayAssets.count {
                    Color.clear
                        .frame(height: 1)
                        .onAppear {
                            renderCount += 120
                        }
                }
            }
            .padding(.horizontal, 1)
            .onChange(of: sort) { _, _ in
                renderCount = 120
                rebuildDisplayList()
            }
            .onChange(of: sizeFilterBytes) { _, _ in
                renderCount = 120
                rebuildDisplayList()
            }
        }
    }
    /// 通过筛选 + 排序后的素材（缓存版：仅在输入变化时重算，body 不再每帧排序 2.9 万条）
    /// displayAssets 已由 rebuildDisplayList() 显式维护（@State），body 只读不重算
    @State private var displayAssets: [PHAsset] = []

    private func rebuildDisplayList() {
        var list: [PHAsset] = []
        fetchResult?.enumerateObjects { asset, _, _ in
            list.append(asset)
        }
        if sizeFilterBytes > 0 {
            list = list.filter { asset in (sizes[asset.localIdentifier] ?? 0) >= sizeFilterBytes }
        }
        switch sort {
        case .timeDesc:
            // fetchResult 已按 creationDate 降序——直接采用，零排序（29k 项比较器排序会拖死主线程）
            break
        case .timeAsc:
            list.reverse()
        case .sizeDesc, .sizeAsc:
            // 排序键预计算成元组：比较器里不碰 PHAsset 惰性属性（每次访问都走 PhotoKit）
            let desc = (sort == .sizeDesc)
            var keyed = list.map { a in (a, sizes[a.localIdentifier] ?? (desc ? Int64(-1) : Int64.max)) }
            keyed.sort { desc ? $0.1 > $1.1 : $0.1 < $1.1 }
            list = keyed.map { $0.0 }
        }
        displayAssets = list
    }

    private var fileSection: some View {
        VStack(spacing: 6) {
            ForEach(pickedFiles) { f in
                HStack(spacing: 10) {
                    Image(systemName: f.kind == .video ? "video.fill" : "photo")
                        .foregroundStyle(Duck.yellowDeep)
                        .frame(width: 24)
                    Text(f.filename)
                        .font(.subheadline)
                        .lineLimit(1)
                    Spacer()
                    Text(Fmt.bytes(f.size))
                        .font(.caption.monospacedDigit())
                        .foregroundStyle(Duck.muted)
                    Button {
                        removeFile(id: f.id)
                    } label: {
                        Image(systemName: "xmark.circle.fill")
                            .font(.system(size: 18))
                            .foregroundStyle(.tertiary)
                            .frame(width: 34, height: 34)   // 44pt 可命中区（图标视觉不变）
                            .contentShape(Rectangle())
                    }
                    .accessibilityLabel("移除 \(f.filename)")
                }
            }
        }
        .padding(12)
        .duckCard()
        .padding(.horizontal, 12)
        .padding(.top, 6)
    }

    /// 加载态：fetchResult 尚未就绪（首帧到 prepare 完成之间），全出血铺满
    private var loadingView: some View {
        VStack(spacing: 12) {
            ProgressView()
            Text("正在整理相册…")
                .font(.subheadline)
                .foregroundStyle(.secondary)
        }
        .frame(maxWidth: .infinity, maxHeight: .infinity)
        .background(Duck.paper.ignoresSafeArea())
    }

    private var emptyView: some View {
        VStack(spacing: 10) {
            Text("🦆")
                .font(.system(size: 52))
            Text(sizeFilterBytes > 0 ? "没有符合大小筛选的素材" : "这里空空如也")
                .font(.headline)
            Text(sizeFilterBytes > 0 ? "试试放宽条件" : "相册里没有符合条件的素材")
                .font(.subheadline)
                .foregroundStyle(.secondary)
        }
        .frame(maxWidth: .infinity, maxHeight: .infinity)
        .background(Duck.paper.ignoresSafeArea())
    }

    private var permissionView: some View {
        VStack(spacing: 16) {
            Text("🦆")
                .font(.system(size: 56))
            Text("需要访问你的相册")
                .font(.title3.weight(.semibold))
            Text("压缩鸭需要读取相册来选择要压缩的视频和照片，所有处理都在本机完成。")
                .font(.subheadline)
                .foregroundStyle(.secondary)
                .multilineTextAlignment(.center)
                .padding(.horizontal, 32)
        }
        .frame(maxWidth: .infinity, maxHeight: .infinity)
        .background(Duck.paper.ignoresSafeArea())
    }

    private func permissionView(isDenied: Bool) -> some View {
        VStack(spacing: 16) {
            permissionView
            if isDenied {
                Button("去系统设置授权") { openSettings() }
                    .buttonStyle(.borderedProminent)
            }
        }
    }

    /// 底部操作条：单行统计 + 大按钮（大小扫描静默后台进行，大小逐格原位补上）
    private var bottomBar: some View {
        VStack(spacing: 0) {
            HStack(spacing: 12) {
                Button {
                    if let first = allPicked.first {
                        previewItem = first
                        previewItemSet = true
                    }
                } label: {
                    Image(systemName: "play.circle")
                        .font(.system(size: 22))
                        .foregroundStyle(Duck.ink)
                        .frame(width: 40, height: 40)
                        .contentShape(Rectangle())
                }
                .buttonStyle(SquishButtonStyle())
                .disabled(allPicked.isEmpty)
                .accessibilityLabel("预览第一个选中项")
                .opacity(allPicked.isEmpty ? 0.4 : 1)
                Text(bottomSummary)
                    .font(.subheadline.weight(.semibold).monospacedDigit())
                    .foregroundStyle(Duck.ink)
                Spacer()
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
                        .frame(width: 40, height: 40)
                        .contentShape(Rectangle())
                }
                .buttonStyle(SquishButtonStyle())
                .disabled(allPicked.isEmpty)
                .opacity(allPicked.isEmpty ? 0.4 : 1)
                .accessibilityLabel("分享选中项")
                Button {
                    showSetup = true
                } label: {
                    HStack(spacing: 7) {
                        Image(systemName: "arrow.down.circle.fill")
                            .font(.system(.body, design: .rounded).weight(.bold))
                        Text("下一步")
                            .font(.system(.body, design: .rounded).weight(.bold))
                            .fixedSize()
                    }
                        .foregroundStyle(allPicked.isEmpty ? Duck.muted : Duck.ink)
                        .padding(.horizontal, 26)
                        .padding(.vertical, 13)
                        .background(Capsule().fill(allPicked.isEmpty ? Duck.hairline : Duck.yellow))
                }
                .buttonStyle(SquishButtonStyle())
                .disabled(allPicked.isEmpty)
            }
            .padding(.horizontal, 16)
            .padding(.top, 12)
            .padding(.bottom, 8)
        }
        .background(.ultraThinMaterial)
    }

    private var bottomSummary: String {
        if allPicked.isEmpty {
            return assetCount > 0 ? "共 \(assetCount) 项 · 点选要压缩的素材" : "相册里没有符合条件的素材"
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
        reloadFetchResult()
        compressMarks = SizeScanCache.loadMarks()
        scanSizes()
    }

    /// 大小扫描：后台线程分批（每 40 个）回传，网格与筛选渐进更新，不再卡死主线程
    /// 大小扫描：持久缓存优先。
    /// 相册标记未变 → 直接复用缓存，零扫描（VideoDuck"打开即用"的关键）；
    /// 标记变了 → 先用缓存打底，只重扫缓存里没有的素材，扫完写回缓存。
    /// 大小扫描：持久缓存优先，静默后台进行（网格即时显示，大小逐格原位补上）。
    /// 相册标记未变 → 直接复用缓存，零扫描；变了 → 缓存打底只实扫缺失项，扫完写回。
    private func scanSizes() {
        var snapshot: [PHAsset] = []
        fetchResult?.enumerateObjects { asset, _, _ in
            snapshot.append(asset)
        }

        Task { @MainActor in
        // 缓存读取放后台：2.9 万条 JSON 解码约 100-400ms，不放主线程（首开"卡很久"元凶之一）
        let store = await Task.detached(priority: .userInitiated) { SizeScanCache.load() }.value
        let cachedTokenMatch = store.modToken == SizeScanCache.currentToken()
        let cached = store.entries

        // 缓存打底（主线程只做字典合并，毫秒级）
        if !cached.isEmpty {
            var bootS: [String: Int64] = [:]
            var bootN: [String: String] = [:]
            for a in snapshot {
                if let e = cached[a.localIdentifier] {
                    bootS[a.localIdentifier] = e.size
                    bootN[a.localIdentifier] = e.name
                }
            }
            sizes.merge(bootS) { _, new in new }
            names.merge(bootN) { _, new in new }
            rebuildDisplayList()
        }

        // 需要实扫的：缓存缺失，或相册标记变了（缓存整体不可信）
        let needScan = snapshot.filter { a in
            if !cachedTokenMatch { return true }
            return cached[a.localIdentifier] == nil
        }
        guard !needScan.isEmpty else { return }

        Task.detached {
            var s: [String: Int64] = [:]
            var n: [String: String] = [:]
            var sinceFlush = 0
            for a in needScan {
                if let info = MediaLibrary.resourceInfo(of: a) {
                    s[a.localIdentifier] = info.size
                    n[a.localIdentifier] = info.name ?? Fmt.defaultAssetName(a)
                } else {
                    s[a.localIdentifier] = 0
                    n[a.localIdentifier] = Fmt.defaultAssetName(a)
                }
                sinceFlush += 1
                // 渐进回传：每 500 条刷新一次 UI（而不是全部扫完才回传）
                if sinceFlush >= 500 {
                    let batchS = s
                    let batchN = n
                    sinceFlush = 0
                    await MainActor.run {
                        self.sizes.merge(batchS) { _, new in new }
                        self.names.merge(batchN) { _, new in new }
                        // 仅当排序/筛选依赖大小时才全量重排；时间排序下 sizes 是 @State，
                        // 可见格子会自动原位更新——每批重排 2.9 万项正是首开卡死的元凶
                        if self.sort == .sizeDesc || self.sort == .sizeAsc || self.sizeFilterBytes > 0 {
                            self.rebuildDisplayList()
                        }
                    }
                }
            }
            // 写回缓存（合并到旧缓存上，更新 token）
            var store = SizeScanCache.load()
            for a in needScan {
                store.entries[a.localIdentifier] = SizeScanCache.Entry(
                    size: s[a.localIdentifier] ?? 0,
                    name: n[a.localIdentifier] ?? Fmt.defaultAssetName(a)
                )
            }
            store.modToken = SizeScanCache.currentToken()
            SizeScanCache.save(store)
            let finalS = s
            let finalN = n
            await MainActor.run {
                self.sizes.merge(finalS) { _, new in new }
                self.names.merge(finalN) { _, new in new }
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
        for asset in displayAssets where !selectedSet.contains(asset.localIdentifier) {
            if selectedOrder.count >= Self.selectAllLimit {
                selectLimitReached = true
                break
            }
            let id = asset.localIdentifier
            selectedOrder.append(id)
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
        if let idx = selectedOrder.firstIndex(of: id) {
            selectedOrder.remove(at: idx)
            selectedItemsByID.removeValue(forKey: id)
        } else {
            if selectedOrder.count >= Self.selectAllLimit {
                selectLimitReached = true
                return
            }
            selectedOrder.append(id)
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
            for url in urls {
                let scoped = url.startAccessingSecurityScopedResource()
                defer {
                    if scoped {
                        url.stopAccessingSecurityScopedResource()
                    }
                }
                do {
                    let item = try MediaLibrary.importFile(from: url)
                    if !pickedFiles.contains(where: { f in f.filename == item.filename && f.size == item.size }) {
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
