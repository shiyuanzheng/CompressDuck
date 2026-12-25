import SwiftUI
import Photos

/// 压缩队列与结果页：实时进度、取消、智能重试、保存、批量删原片提示、交互式滑动/并排画质对比
struct QueueView: View {
    var onFinish: () -> Void
    @State private var confirmFinish = false

    @Environment(QueueManager.self) private var queue
    @Environment(\.accessibilityReduceMotion) private var reduceMotion

    var body: some View {
        NavigationStack {
            ScrollView {
                VStack(spacing: 12) {
                    summaryCard
                    if let group = queue.batchSummary {
                        batchInfoCard(group)
                    }
                    ForEach(queue.jobs.filter { $0.phase != .skipped }) { job in
                        JobRow(
                            job: job,
                            onCancel: { queue.cancel(id: job.id) },
                            onRetry: { queue.retry(id: job.id) },
                            onSave: { Task { await queue.saveJob(id: job.id) } },
                            onReplace: { Task { await queue.replaceOriginal(id: job.id) } }
                        )
                    }
                    let skippedJobs = queue.jobs.filter { $0.phase == .skipped }
                    if !skippedJobs.isEmpty {
                        let liveSkipped = skippedJobs.filter { ($0.record.errorText ?? "").contains("实况") }.count
                        let optimalSkipped = skippedJobs.count - liveSkipped
                        let summaryParts = [
                            optimalSkipped > 0 ? "\(optimalSkipped) 个文件压缩后没能再变小" : nil,
                            liveSkipped > 0 ? "\(liveSkipped) 张实况照片已跳过（避免变为静态图）" : nil
                        ].compactMap { $0 }
                        Label(summaryParts.joined(separator: " · "), systemImage: "info.circle")
                            .font(.caption)
                            .foregroundStyle(Duck.muted)
                            .frame(maxWidth: .infinity, alignment: .leading)
                            .padding(.vertical, 8)
                        // 逐条给出原因：只留一句笼统的"未改动"，用户分不清
                        // "本来就很小"和"压出来反而更大"
                        ForEach(skippedJobs.prefix(3)) { job in
                            Text("\(job.record.filename)：\(job.record.errorText ?? "压缩后没能再变小")")
                                .font(.caption2.monospacedDigit())
                                .foregroundStyle(Duck.muted)
                                .frame(maxWidth: .infinity, alignment: .leading)
                                .lineLimit(2)
                        }
                        if skippedJobs.count > 3 {
                            Text("还有 \(skippedJobs.count - 3) 个同类文件")
                                .font(.caption2.monospacedDigit())
                                .foregroundStyle(Duck.muted)
                                .frame(maxWidth: .infinity, alignment: .leading)
                        }
                    }
                    if queue.deletedOriginalsCount > 0 {
                        RecentlyDeletedHintCard(
                            count: queue.deletedOriginalsCount,
                            bytes: queue.deletedOriginalsBytes
                        )
                    }
                    if queue.allFinished && !queue.deletePromptDismissed {
                        if !queue.replaceableJobs.isEmpty {
                            deletePromptCard
                        } else if queue.saveFailedCount > 0 {
                            saveFailedCard
                        }
                    }
                }
                .padding(16)
            }
            .background(Duck.paper.ignoresSafeArea())
            .navigationTitle(queue.allFinished ? "压缩完成" : "压缩中")
            .navigationBarTitleDisplayMode(.inline)
            .toolbar {
                ToolbarItem(placement: .cancellationAction) {
                    Button(queue.allFinished ? "完成" : "后台运行") {
                        if !queue.allFinished {
                            queue.requestNotificationPermissionIfNeeded()
                        }
                        onFinish()
                    }
                    .foregroundStyle(Duck.accent)
                }
            }
            .safeAreaInset(edge: .bottom) { bottomBar }
            .confirmationDialog(
                "有 \(queue.unsavedJobs.count) 个文件未保存到相册",
                isPresented: $confirmFinish,
                titleVisibility: .visible
            ) {
                Button("保存并完成") {
                    Task {
                        await queue.saveAllUnsaved()
                        if queue.unsavedJobs.isEmpty { finishNow() }
                    }
                }
                Button("丢弃未保存文件", role: .destructive) { finishNow() }
                Button("取消", role: .cancel) {}
            } message: {
                Text("完成会清理未保存的压缩结果，无法恢复。")
            }
        }
    }

    private var summaryCard: some View {
        VStack(spacing: 8) {
            if queue.allFinished {
                let doneJobs = queue.jobs.filter { $0.phase == .done }
                let totalIn = doneJobs.reduce(Int64(0)) { $0 + $1.record.inputBytes }
                let totalOut = doneJobs.reduce(Int64(0)) { $0 + $1.record.outputBytes }
                let freed = max(0, totalIn - totalOut)
                let ratio = totalIn > 0 ? Double(freed) / Double(totalIn) : 0
                let failed = queue.jobs.filter { $0.phase == .failed }.count
                let canceled = queue.jobs.filter { $0.phase == .canceled }.count
                let skipped = queue.jobs.filter { $0.phase == .skipped }.count

                if doneJobs.isEmpty {
                    Text(failed > 0 ? "没能压成" : "无需压缩")
                        .font(.title2.weight(.semibold))
                        .foregroundStyle(Duck.ink)
                    Text(noCompressedReason(failed: failed, canceled: canceled, skipped: skipped))
                        .font(.subheadline)
                        .foregroundStyle(Duck.muted)
                        .multilineTextAlignment(.center)
                } else {
                    HStack(spacing: 8) {
                        Text(failed > 0 ? "大部分搞定" : "本次腾出 \(Fmt.bytes(freed))")
                            .font(.title2.weight(.bold).monospacedDigit())
                            .foregroundStyle(Duck.ink)
                        if ratio > 0 {
                            TagBadge("省 \(Fmt.percent(ratio))", Duck.green)
                        }
                    }
                    DuckBaseline()
                    Text("原片 \(Fmt.bytes(totalIn)) → 压缩后 \(Fmt.bytes(totalOut))")
                        .font(.subheadline.monospacedDigit())
                        .foregroundStyle(Duck.muted)
                }
                let summary = [
                    doneJobs.isEmpty ? nil : "完成 \(doneJobs.count)/\(queue.jobs.count)",
                    skipped > 0 ? "未能再变小 \(skipped)" : nil,
                    failed > 0 ? "失败 \(failed)" : nil,
                    canceled > 0 ? "取消 \(canceled)" : nil
                ].compactMap { $0 }.joined(separator: "，")
                if !summary.isEmpty {
                    Text(summary)
                        .font(.caption.monospacedDigit())
                        .foregroundStyle(Duck.muted)
                }
            } else {
                Text("\(Int(queue.overallProgress * 100))%")
                    .font(.system(size: 36, weight: .bold, design: .rounded).monospacedDigit())
                    .foregroundStyle(Duck.ink)
                    .contentTransition(.numericText(value: queue.overallProgress))
                    .animation(reduceMotion ? nil : .snappy(duration: 0.3), value: queue.overallProgress)
                Text("正在处理第 \(queue.busyJobText) 项 · 本次已腾出 \(Fmt.bytes(queue.freedThisSession))")
                    .font(.subheadline.monospacedDigit())
                    .foregroundStyle(Duck.muted)
                ProgressView(value: queue.overallProgress)
                    .tint(Duck.accent)
            }
        }
        .frame(maxWidth: .infinity)
        .padding(20)
        .duckCard()
    }

    private func noCompressedReason(failed: Int, canceled: Int, skipped: Int) -> String {
        if failed > 0 { return "\(failed) 个文件压缩失败，可在下方单独重试" }
        if canceled > 0 { return "\(canceled) 个任务已取消" }
        if skipped > 0 { return "这些文件压缩后没能再变小，保持原样" }
        return "没有可压缩的内容"
    }

    private var saveFailedCard: some View {
        VStack(alignment: .leading, spacing: 8) {
            Label("部分文件保存失败", systemImage: "exclamationmark.triangle.fill")
                .font(.subheadline.weight(.semibold))
                .foregroundStyle(Duck.orange)
            Text("压缩已完成，但保存到相册失败（可能是权限或 iCloud 问题）。点击下方重试将直接重试保存，无需重新压缩。")
                .font(.caption)
                .foregroundStyle(Duck.muted)
        }
        .padding(16)
        .duckCard()
    }

    private var deletePromptCard: some View {
        VStack(alignment: .leading, spacing: 12) {
            Label("删除原片？", systemImage: "trash")
                .font(.subheadline.weight(.semibold))
                .foregroundStyle(Duck.ink)
            Text("压缩件已保存到相册，删除原片还可以再省 \(Fmt.bytes(queue.replaceableBytes))。系统会弹出确认，删除后将移入相册「最近删除」。")
                .font(.caption.monospacedDigit())
                .foregroundStyle(Duck.muted)
            HStack(spacing: 12) {
                Button {
                    Task { await queue.deleteOriginalsForDoneJobs() }
                } label: {
                    Text("删除 \(queue.replaceableJobs.count) 个原片")
                        .font(.subheadline.weight(.semibold).monospacedDigit())
                        .foregroundStyle(Duck.red)
                        .frame(maxWidth: .infinity)
                        .padding(.vertical, 12)
                        .background(Capsule().fill(Duck.red.opacity(0.12)))
                }
                .buttonStyle(SquishButtonStyle())
                Button {
                    queue.deletePromptDismissed = true
                } label: {
                    Text("保留原片")
                }
                .buttonStyle(DuckSecondaryButtonStyle())
            }
        }
        .padding(16)
        .duckCard()
    }

    private var bottomBar: some View {
        HStack(spacing: 12) {
            if queue.allFinished {
                if !queue.unsavedJobs.isEmpty {
                    Button {
                        Task { await queue.saveAllUnsaved() }
                    } label: {
                        Text("全部保存到相册")
                    }
                    .buttonStyle(DuckSecondaryButtonStyle())
                }
                Button {
                    if queue.unsavedJobs.isEmpty {
                        finishNow()
                    } else {
                        confirmFinish = true
                    }
                } label: {
                    Text("完成")
                }
                .buttonStyle(DuckPrimaryButtonStyle())
            } else {
                Button(role: .destructive) {
                    queue.cancelAll()
                } label: {
                    Text("全部取消")
                }
                .buttonStyle(DuckSecondaryButtonStyle(foreground: Duck.red))
            }
        }
        .padding(.horizontal, 16)
        .padding(.vertical, 12)
        .background(Duck.paper.overlay(alignment: .top) { duckHairline() })
    }

    private func finishNow() {
        queue.clearFinished()
        onFinish()
    }
}

// MARK: - JobRow

struct JobRow: View {
    let job: QueueManager.Job
    var onCancel: () -> Void
    var onRetry: () -> Void
    var onSave: () -> Void
    var onReplace: () -> Void

    @State private var confirmReplace = false
    @State private var showCompare = false

    var body: some View {
        HStack(spacing: 12) {
            AssetThumbView(asset: job.asset, fileURL: job.fileURL)
                .frame(width: 52, height: 52)
                .clipShape(RoundedRectangle(cornerRadius: 12, style: .continuous))
            VStack(alignment: .leading, spacing: 4) {
                Text(job.record.filename)
                    .font(.subheadline.weight(.medium))
                    .foregroundStyle(Duck.ink)
                    .lineLimit(1)
                statusLine
                if job.phase == .compressing {
                    ProgressView(value: job.progress)
                        .tint(Duck.accent)
                        .padding(.top, 2)
                }
            }
            Spacer()
            actions
        }
        .padding(12)
        .duckCard(cornerRadius: 16)
        .sheet(isPresented: $showCompare) {
            QualityCompareView(
                originalAsset: job.asset,
                originalFileURL: job.fileURL,
                compressedURL: job.outputURL,
                savedAssetID: job.savedLocalID
            )
        }
        .confirmationDialog(
            "替换原片？",
            isPresented: $confirmReplace,
            titleVisibility: .visible
        ) {
            Button("保存压缩件并删除原片", role: .destructive) { onReplace() }
            Button("取消", role: .cancel) {}
        } message: {
            Text("压缩件会先保存到相册，原片将从相册删除，系统会再次确认。")
        }
    }
}

extension JobRow {
    var statusLine: some View {
        Group {
            switch job.phase {
            case .waiting:
                Text("排队中")
            case .preparing:
                Text("准备中")
            case .downloading:
                Text("获取原片中（iCloud 素材需要下载，会慢一些）")
            case .compressing:
                Text("压缩中 \(Int(job.progress * 100))% · \(Fmt.bytes(job.record.inputBytes))")
            case .saving:
                Text("保存到相册中")
            case .done:
                if let q = job.record.qualityScore {
                    Text("\(Fmt.bytes(job.record.inputBytes)) → \(Fmt.bytes(job.outputBytes)) · 省 \(Fmt.percent(savedRatio)) · 画质 \(q) 分")
                } else {
                    Text("\(Fmt.bytes(job.record.inputBytes)) → \(Fmt.bytes(job.outputBytes)) · 省 \(Fmt.percent(savedRatio))")
                }
            case .skipped:
                Text(job.record.errorText ?? "压缩后没能再变小，保持原样")
            case .failed:
                Text(job.record.errorText ?? "失败")
                    .foregroundStyle(Duck.red)
            case .canceled:
                Text("已取消")
            }
        }
        .font(.caption.monospacedDigit())
        .foregroundStyle(job.record.status == .failed ? Duck.red : Duck.muted)
        .lineLimit(job.phase == .failed ? 3 : (job.phase == .skipped ? 2 : 1))
    }

    var savedRatio: Double {
        guard job.record.inputBytes > 0 else { return 0 }
        return max(0, Double(job.record.inputBytes - job.outputBytes) / Double(job.record.inputBytes))
    }

    @ViewBuilder
    var actions: some View {
        switch job.phase {
        case .waiting, .preparing, .downloading, .compressing:
            Button(action: onCancel) {
                Image(systemName: "xmark.circle.fill")
                    .foregroundStyle(Duck.muted)
                    .frame(minWidth: 44, minHeight: 44)
                    .contentShape(Rectangle())
            }
            .buttonStyle(.plain)
            .accessibilityLabel("取消此任务")
        case .saving:
            ProgressView()
                .frame(minWidth: 44, minHeight: 44)
        case .done:
            HStack(spacing: 4) {
                if job.savedLocalID == nil, let url = job.outputURL {
                    Button { showCompare = true } label: {
                        Text("对比")
                            .font(.caption.weight(.semibold))
                            .foregroundStyle(Duck.accent)
                            .padding(.horizontal, 12)
                            .padding(.vertical, 6)
                            .background(Capsule().fill(Duck.surfaceRaised))
                    }
                    .buttonStyle(.plain)
                    Menu {
                        ShareLink(item: url) {
                            Label("分享", systemImage: "square.and.arrow.up")
                        }
                        Button { onSave() } label: {
                            Label("保存到相册", systemImage: "square.and.arrow.down")
                        }
                    } label: {
                        Image(systemName: "ellipsis.circle")
                            .frame(minWidth: 44, minHeight: 44)
                            .contentShape(Rectangle())
                    }
                    .tint(Duck.accent)
                    .accessibilityLabel("更多操作（分享/保存）")
                } else if job.savedLocalID != nil {
                    if job.record.replacedOriginal {
                        TagBadge("已替换", Duck.orange)
                    } else {
                        Button { showCompare = true } label: {
                            Text("对比")
                                .font(.caption.weight(.semibold))
                                .foregroundStyle(Duck.accent)
                                .padding(.horizontal, 12)
                                .padding(.vertical, 6)
                                .background(Capsule().fill(Duck.surfaceRaised))
                        }
                        .buttonStyle(.plain)
                        Menu {
                            Button(role: .destructive) {
                                confirmReplace = true
                            } label: {
                                Label("替换原片", systemImage: "trash")
                            }
                        } label: {
                            Image(systemName: "ellipsis.circle")
                                .frame(minWidth: 44, minHeight: 44)
                                .contentShape(Rectangle())
                        }
                        .tint(Duck.accent)
                        .accessibilityLabel("更多操作（替换原片）")
                    }
                }
            }
        case .skipped:
            TagBadge(job.record.errorText?.contains("实况") == true ? "已跳过" : "未改动", Duck.muted)
        case .failed:
            HStack(spacing: 8) {
                TagBadge("失败", Duck.red)
                Button { onRetry() } label: {
                    Image(systemName: "arrow.clockwise")
                        .frame(minWidth: 44, minHeight: 44)
                        .contentShape(Rectangle())
                }
                .tint(Duck.accent)
                .accessibilityLabel("重试此任务")
            }
        case .canceled:
            EmptyView()
        }
    }
}

// MARK: - 画质对比（交互式滑动分屏 + 并排双模式）

struct QualityCompareView: View {
    let originalAsset: PHAsset?
    let originalFileURL: URL?
    var compressedURL: URL? = nil
    var savedAssetID: String? = nil

    private enum CompareMode: String, CaseIterable, Identifiable {
        case slider
        case sideBySide
        var id: String { rawValue }
        var title: String { self == .slider ? "滑动对比" : "并排对比" }
    }

    @Environment(\.dismiss) private var dismiss
    @State private var mode: CompareMode = .slider
    @State private var splitRatio: CGFloat = 0.5
    @State private var originalImage: UIImage?
    @State private var compressedImage: UIImage?
    @State private var originalReqID: PHImageRequestID = PHInvalidImageRequestID
    @State private var compressedReqID: PHImageRequestID = PHInvalidImageRequestID

    var body: some View {
        NavigationStack {
            VStack(spacing: 16) {
                Picker("对比模式", selection: $mode) {
                    ForEach(CompareMode.allCases) { m in
                        Text(m.title).tag(m)
                    }
                }
                .pickerStyle(.segmented)
                .padding(.horizontal, 16)
                .padding(.top, 8)

                if mode == .slider, let orig = originalImage, let comp = compressedImage {
                    splitCompareStage(original: orig, compressed: comp)
                        .padding(.horizontal, 16)
                } else {
                    HStack(alignment: .top, spacing: 12) {
                        comparePane(
                            title: "原片",
                            image: originalImage,
                            note: (originalAsset == nil && originalFileURL != nil) ? "文件导入的原片已清理，仅显示压缩后" : nil
                        )
                        comparePane(title: "压缩后", image: compressedImage, note: nil)
                    }
                    .padding(.horizontal, 16)
                }

                Text(mode == .slider ? "左右拖动中线实时对比原片与压缩画质，重点看暗部与文字边缘" : "并排查看原片与压缩后细节差异")
                    .font(.caption)
                    .foregroundStyle(Duck.muted)
                    .multilineTextAlignment(.center)
                    .padding(.horizontal, 24)

                Spacer(minLength: 0)
            }
            .background(Duck.paper.ignoresSafeArea())
            .navigationTitle("画质对比")
            .navigationBarTitleDisplayMode(.inline)
            .toolbar {
                ToolbarItem(placement: .confirmationAction) {
                    Button("完成") { dismiss() }
                }
            }
            .task { load() }
            .onDisappear { cancelRequests() }
        }
    }

    private func splitCompareStage(original: UIImage, compressed: UIImage) -> some View {
        GeometryReader { geo in
            let w = geo.size.width
            let h = geo.size.height
            let dividerX = w * splitRatio

            ZStack {
                Image(uiImage: compressed)
                    .resizable()
                    .scaledToFit()
                    .frame(width: w, height: h)

                Image(uiImage: original)
                    .resizable()
                    .scaledToFit()
                    .frame(width: w, height: h)
                    .mask(alignment: .leading) {
                        Rectangle().frame(width: max(0, dividerX))
                    }

                // 分隔线与把手
                Rectangle()
                    .fill(.white)
                    .frame(width: 2, height: h)
                    .shadow(color: .black.opacity(0.35), radius: 2)
                    .position(x: dividerX, y: h / 2)

                Circle()
                    .fill(Duck.duckYellow)
                    .frame(width: 34, height: 34)
                    .overlay(
                        Image(systemName: "arrow.left.and.right")
                            .font(.caption.weight(.bold))
                            .foregroundStyle(Duck.onYellow)
                    )
                    .shadow(color: .black.opacity(0.28), radius: 4, y: 1)
                    .position(x: dividerX, y: h / 2)

                // 左右角标
                HStack {
                    pillLabel("原片")
                    Spacer()
                    pillLabel("压缩后")
                }
                .padding(10)
                .frame(maxWidth: .infinity, maxHeight: .infinity, alignment: .top)
            }
            .background(Duck.surfaceRaised)
            .clipShape(RoundedRectangle(cornerRadius: 16, style: .continuous))
            .contentShape(Rectangle())
            .gesture(
                DragGesture(minimumDistance: 0)
                    .onChanged { value in
                        splitRatio = min(0.95, max(0.05, value.location.x / max(1, w)))
                    }
            )
        }
        .frame(maxHeight: 420)
    }

    private func pillLabel(_ title: String) -> some View {
        Text(title)
            .font(.caption2.weight(.semibold))
            .foregroundStyle(.white)
            .padding(.horizontal, 8)
            .padding(.vertical, 4)
            .background(Capsule().fill(Color.black.opacity(0.55)))
    }

    private func comparePane(title: String, image: UIImage?, note: String?) -> some View {
        VStack(spacing: 8) {
            Text(title)
                .font(.caption.weight(.semibold))
                .foregroundStyle(Duck.muted)
            ZStack {
                RoundedRectangle(cornerRadius: 12, style: .continuous)
                    .fill(Duck.surfaceRaised)
                if let image {
                    Image(uiImage: image)
                        .resizable()
                        .scaledToFit()
                        .clipShape(RoundedRectangle(cornerRadius: 12, style: .continuous))
                } else if note == nil {
                    ProgressView()
                }
                if image == nil, let note {
                    Text(note)
                        .font(.caption)
                        .foregroundStyle(Duck.muted)
                        .padding(8)
                }
            }
            .frame(maxWidth: .infinity)
            .frame(height: 300)
        }
    }

    private func load() {
        if let asset = originalAsset {
            originalReqID = MediaLibrary.previewImage(asset: asset, maxPixelSize: 1600) { img in
                if Thread.isMainThread {
                    if let img { originalImage = img }
                } else {
                    DispatchQueue.main.async {
                        if let img { originalImage = img }
                    }
                }
            }
        } else if let originalFileURL {
            MediaLibrary.fileThumbnail(url: originalFileURL, pixelSize: CGSize(width: 1600, height: 1600)) { img in
                if let img { originalImage = img }
            }
        }
        if let savedID = savedAssetID, let asset = MediaLibrary.lookupAsset(id: savedID) {
            compressedReqID = MediaLibrary.previewImage(asset: asset, maxPixelSize: 1600) { img in
                if Thread.isMainThread {
                    if let img { compressedImage = img }
                } else {
                    DispatchQueue.main.async {
                        if let img { compressedImage = img }
                    }
                }
            }
        } else if let compressedURL {
            MediaLibrary.fileThumbnail(url: compressedURL, pixelSize: CGSize(width: 1600, height: 1600)) { img in
                if let img { compressedImage = img }
            }
        }
    }

    private func cancelRequests() {
        if originalReqID != PHInvalidImageRequestID {
            MediaLibrary.cancelThumbnail(originalReqID)
            originalReqID = PHInvalidImageRequestID
        }
        if compressedReqID != PHInvalidImageRequestID {
            MediaLibrary.cancelThumbnail(compressedReqID)
            compressedReqID = PHInvalidImageRequestID
        }
    }
}

// MARK: - 批次信息卡

extension QueueView {
    @ViewBuilder
    func batchInfoCard(_ group: QueueManager.BatchSummary) -> some View {
        HStack(spacing: 12) {
            Image(systemName: group.videos > 0 && group.photos > 0 ? "square.stack.3d.up" : (group.videos > 0 ? "video" : "photo"))
                .font(.body.weight(.medium))
                .foregroundStyle(Duck.accent)
            Text("\(group.countLabel) · \(group.kindLabel)\(group.sourceLabel)")
                .font(.subheadline.weight(.semibold).monospacedDigit())
                .foregroundStyle(Duck.ink)
            Spacer()
        }
        .padding(12)
        .duckCard(cornerRadius: 12)
    }
}
