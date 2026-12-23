import SwiftUI
import Photos

/// 压缩队列与结果页：实时进度、取消、保存、批量删原片提示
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
                            optimalSkipped > 0 ? "\(optimalSkipped) 个文件已是最优，未改动" : nil,
                            liveSkipped > 0 ? "\(liveSkipped) 张实况照片已跳过（避免变为静态图）" : nil
                        ].compactMap { $0 }
                        // 已跳过行折叠为摘要，让成功行独占列表
                        Label(summaryParts.joined(separator: " · "), systemImage: "info.circle")
                            .font(.caption)
                            .foregroundStyle(Duck.muted)
                            .frame(maxWidth: .infinity, alignment: .leading)
                            .padding(.vertical, 8)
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
                        // 用户明确要离开时才请求通知权限（入队时无上下文的弹窗体验差）
                        if !queue.allFinished {
                            queue.requestNotificationPermissionIfNeeded()
                        }
                        onFinish()
                    }
                    .foregroundStyle(Duck.accent)
                }
            }
            .safeAreaInset(edge: .bottom) { bottomBar }
            // 删原片提示只走 inline 卡（不打断查看结果）；modal 双通道已移除
            .confirmationDialog(
                "有 \(queue.unsavedJobs.count) 个文件未保存到相册",
                isPresented: $confirmFinish,
                titleVisibility: .visible
            ) {
                Button("保存并完成") {
                    Task {
                        await queue.saveAllUnsaved()
                        // 个别保存失败时不结束：留在任务页重试保存（行内有失败标记）
                        if queue.unsavedJobs.isEmpty { finishNow() }
                    }
                }
                Button("丢弃未保存文件", role: .destructive) { finishNow() }
                Button("取消", role: .cancel) {}
            } message: {
                Text("完成会清理未保存的压缩结果，无法恢复。")
            }
        }
        // 允许下滑返回首页：压缩后台继续，首页“任务进行中”卡片随时可回——不再强制锁死（消除割裂感）

    }

    private var summaryCard: some View {
        VStack(spacing: 8) {
            if queue.allFinished {
                // 只统计真正压缩成功的任务：skipped/failed/canceled 的 outputBytes 为 0，
                // 混进汇总会让"压缩后 zero KB / 腾出 zero KB"——其实什么都没压
                let doneJobs = queue.jobs.filter { $0.phase == .done }
                let totalIn = doneJobs.reduce(Int64(0)) { acc, job in acc + job.record.inputBytes }
                let totalOut = doneJobs.reduce(Int64(0)) { acc, job in acc + job.record.outputBytes }
                let failed = queue.jobs.filter { $0.phase == .failed }.count
                let canceled = queue.jobs.filter { $0.phase == .canceled }.count
                let skipped = queue.jobs.filter { $0.phase == .skipped }.count

                if doneJobs.isEmpty {
                    // 一个都没压成：如实说明原因，不庆祝
                    Text(failed > 0 ? "没能压成" : "无需压缩")
                        .font(.title2.weight(.semibold))
                        .foregroundStyle(Duck.ink)
                    Text(noCompressedReason(failed: failed, canceled: canceled, skipped: skipped))
                        .font(.subheadline)
                        .foregroundStyle(Duck.muted)
                } else {
                    Text(failed > 0 ? "大部分搞定" : "已搞定")
                        .font(.title2.weight(.semibold))
                        .foregroundStyle(Duck.ink)
                    DuckBaseline()
                    Text("原片 \(Fmt.bytes(totalIn)) → 压缩后 \(Fmt.bytes(totalOut))，腾出 \(Fmt.bytes(max(0, totalIn - totalOut)))")
                        .font(.subheadline.monospacedDigit())
                        .foregroundStyle(Duck.muted)
                }
                let summary = [
                    doneJobs.isEmpty ? nil : "完成 \(doneJobs.count)/\(queue.jobs.count)",
                    skipped > 0 ? "已是最优 \(skipped)" : nil,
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

    /// 一个都没压成时，如实说明原因
    private func noCompressedReason(failed: Int, canceled: Int, skipped: Int) -> String {
        if failed > 0 {
            return "\(failed) 个文件压缩失败，可在下方单独重试"
        }
        if canceled > 0 {
            return "\(canceled) 个任务已取消"
        }
        if skipped > 0 {
            return "这些文件已经足够小，压缩后反而更大，保持原样"
        }
        return "没有可压缩的内容"
    }

    /// 保存失败提示卡：autoSave 开启但保存入库失败的任务
    private var saveFailedCard: some View {
        VStack(alignment: .leading, spacing: 8) {
            Label("部分文件保存失败", systemImage: "exclamationmark.triangle.fill")
                .font(.subheadline.weight(.semibold))
                .foregroundStyle(Duck.orange)
            Text("压缩已完成，但保存到相册失败（可能是权限或 iCloud 问题）。你可以在任务列表里单独重试保存或分享。")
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
            Text("压缩件已保存到相册，删除原片还可以再省 \(Fmt.bytes(queue.replaceableBytes))。系统会弹出确认，删除后无法恢复。")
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

    /// 完成收尾：清列表并回首页（"完成"按钮在有未保存文件时先走确认弹窗）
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
                Text("已是最优，未改动")
            case .failed:
                Text(job.record.errorText ?? "失败")
                    .foregroundStyle(Duck.red)
            case .canceled:
                Text("已取消")
            }
        }
        .font(.caption.monospacedDigit())
        .foregroundStyle(job.record.status == .failed ? Duck.red : Duck.muted)
        // 失败原因必须完整可读（用户此刻最需要信息）；其他状态单行
        .lineLimit(job.phase == .failed ? 3 : 1)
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
                    // 未保存行收敛为"对比 + ··· 菜单（分享/保存）"，不再挤占文件名
                    Button {
                        showCompare = true
                    } label: {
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
                        Button {
                            onSave()
                        } label: {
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
                        // 已入库行同样收敛为"对比 + ···（替换原片）"，窄屏不再截断文件名
                        Button {
                            showCompare = true
                        } label: {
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
            TagBadge("已是最优", Duck.muted)
        case .failed:
            HStack(spacing: 8) {
                TagBadge("失败", Duck.red)
                Button {
                    onRetry()
                } label: {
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

// MARK: - 画质对比（原片 vs 压缩后）

struct QualityCompareView: View {
    let originalAsset: PHAsset?
    let originalFileURL: URL?
    /// 压缩件来源二选一：临时文件 URL 或已入库的相册 asset（savedAssetID）
    /// 保存后 outputURL 已清空，此时 compressedURL 为 nil，走 savedAssetID 取图
    var compressedURL: URL? = nil
    var savedAssetID: String? = nil

    @Environment(\.dismiss) private var dismiss
    @State private var originalImage: UIImage?
    @State private var compressedImage: UIImage?

    var body: some View {
        NavigationStack {
            ScrollView {
                VStack(spacing: 12) {
                    HStack(alignment: .top, spacing: 12) {
                        comparePane(
                            title: "原片",
                            image: originalImage,
                            note: (originalAsset == nil && originalFileURL != nil) ? "文件导入的原片已清理，仅显示压缩后" : nil
                        )
                        comparePane(title: "压缩后", image: compressedImage, note: nil)
                    }
                    Text("提示：对齐同一位置，重点看暗部、文字边缘与噪点的差异")
                        .font(.caption)
                        .foregroundStyle(Duck.muted)
                }
                .padding(16)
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
        }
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
            .frame(height: 260)
        }
    }

    private func load() {
        if let asset = originalAsset {
            MediaLibrary.previewImage(asset: asset, maxPixelSize: 1200) { img in
                if Thread.isMainThread {
                    if let img { originalImage = img }
                } else {
                    DispatchQueue.main.async {
                        if let img { originalImage = img }
                    }
                }
            }
        } else if let originalFileURL {
            MediaLibrary.fileThumbnail(url: originalFileURL, pixelSize: CGSize(width: 1200, height: 1200)) { img in
                if Thread.isMainThread {
                    if let img { originalImage = img }
                } else {
                    DispatchQueue.main.async {
                        if let img { originalImage = img }
                    }
                }
            }
        }
        if let savedID = savedAssetID, let asset = MediaLibrary.lookupAsset(id: savedID) {
            MediaLibrary.previewImage(asset: asset, maxPixelSize: 1200) { img in
                if Thread.isMainThread {
                    if let img { compressedImage = img }
                } else {
                    DispatchQueue.main.async {
                        if let img { compressedImage = img }
                    }
                }
            }
        } else if let compressedURL {
            MediaLibrary.fileThumbnail(url: compressedURL, pixelSize: CGSize(width: 1200, height: 1200)) { img in
                if Thread.isMainThread {
                    if let img { compressedImage = img }
                } else {
                    DispatchQueue.main.async {
                        if let img { compressedImage = img }
                    }
                }
            }
        }
    }
}

// MARK: - 批次信息卡（单/多 × 视频/图片/混合）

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
