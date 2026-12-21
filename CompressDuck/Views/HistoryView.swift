import SwiftUI
import SwiftData
import Charts

struct HistoryView: View {
    @Environment(\.modelContext) private var modelContext
    @State private var retryRecord: CompressionRecord?
    @State private var showRetryImporter = false
    @State private var retryError: String?
    @State private var isDeletingOriginals = false
    @State private var recentlyDeletedCount = 0
    @State private var recentlyDeletedBytes: Int64 = 0
    @State private var onlyPendingDelete = false
    @Query(sort: \CompressionRecord.createdAt, order: .reverse)
    private var records: [CompressionRecord]

    var body: some View {
        NavigationStack {
            Group {
                if records.isEmpty {
                    emptyView
                } else {
                    list
                }
            }
            .navigationTitle("历史记录")
            .background(Duck.paper.ignoresSafeArea())
            .fileImporter(
                isPresented: $showRetryImporter,
                allowedContentTypes: [.movie, .video, .image],
                allowsMultipleSelection: false
            ) { result in
                handleRetryImport(result)
            }
            .alert("重选失败", isPresented: Binding(
                get: { retryError != nil },
                set: { if !$0 { retryError = nil } }
            ), actions: {
                Button("好的", role: .cancel) {}
            }, message: {
                Text(retryError ?? "")
            })
        }
    }

    private var emptyView: some View {
        VStack(spacing: 12) {
            Image(systemName: "clock.arrow.circlepath")
                .font(.system(size: 40, weight: .light))
                .foregroundStyle(Duck.muted)
            Text("还没有记录")
                .font(.headline.weight(.semibold))
                .foregroundStyle(Duck.ink)
            Text("去压缩第一个视频或照片试试")
                .font(.subheadline)
                .foregroundStyle(Duck.muted)
        }
        .frame(maxWidth: .infinity, maxHeight: .infinity)
    }

    private var doneRecords: [CompressionRecord] {
        records.filter { r in r.status == .done }
    }

    private var totalFreed: Int64 {
        doneRecords.reduce(Int64(0)) { acc, r in acc + r.savedBytes }
    }

    private var totalInput: Int64 {
        doneRecords.reduce(Int64(0)) { acc, r in acc + r.inputBytes }
    }

    private var pendingDeleteRecords: [CompressionRecord] {
        doneRecords.filter { r in
            !r.replacedOriginal
                && r.outputAssetLocalID != nil
                && !r.assetLocalID.isEmpty
        }
    }

    private var pendingDeleteBytes: Int64 {
        pendingDeleteRecords.reduce(Int64(0)) { acc, r in acc + r.savedBytes }
    }

    private var visibleRecords: [CompressionRecord] {
        onlyPendingDelete ? pendingDeleteRecords : records
    }

    private var list: some View {
        List {
            Section {
                VStack(alignment: .leading, spacing: 8) {
                    Text("累计腾出")
                        .font(.caption.weight(.medium))
                        .foregroundStyle(Duck.muted)
                    Text(Fmt.bytes(totalFreed))
                        .font(.system(size: 28, weight: .bold, design: .rounded).monospacedDigit())
                        .foregroundStyle(Duck.ink)
                    Rectangle()
                        .fill(Duck.duckYellow)
                        .frame(width: 44, height: 4)
                        .clipShape(Capsule())
                    Text("共 \(doneRecords.count) 个文件，平均省 \(avgText)")
                        .font(.footnote.monospacedDigit())
                        .foregroundStyle(Duck.muted)
                }
                .padding(.vertical, 4)
                .frame(maxWidth: .infinity, alignment: .leading)
                .listRowBackground(Duck.surface)
                .listRowSeparatorTint(Duck.hairline)
            }

            if !pendingDeleteRecords.isEmpty {
                Section {
                    pendingDeleteCard
                        .listRowBackground(Duck.surface)
                        .listRowSeparatorTint(Duck.hairline)
                }
            }

            if recentlyDeletedCount > 0 {
                Section {
                    HStack(alignment: .top, spacing: 10) {
                        Image(systemName: "info.circle.fill")
                            .foregroundStyle(Duck.accent)
                            .font(.subheadline)
                            .padding(.top, 1)
                        VStack(alignment: .leading, spacing: 3) {
                            Text("已移入相册「最近删除」")
                                .font(.subheadline.weight(.semibold))
                                .foregroundStyle(Duck.ink)
                            Text("\(recentlyDeletedCount) 个原片已移入「最近删除」（可释放 \(Fmt.bytes(recentlyDeletedBytes))）。前往系统「照片 → 最近删除」清空后才会立即腾出本机空间。")
                                .font(.caption)
                                .foregroundStyle(Duck.muted)
                        }
                    }
                    .padding(.vertical, 2)
                    .listRowBackground(Duck.surface)
                    .listRowSeparatorTint(Duck.hairline)
                }
            }

            Section("每周腾出空间") {
                if weeklyChart.weeks.contains(where: { $0.value > 0 }) {
                    let latestLabel = weeklyChart.weeks.last?.label
                    Chart(weeklyChart.weeks, id: \.label) { item in
                        BarMark(
                            x: .value("周", item.label),
                            y: .value("节省", item.value)
                        )
                        .foregroundStyle(item.label == latestLabel ? Duck.duckYellow : Duck.primary.opacity(0.45))
                        .cornerRadius(4)
                    }
                    .chartYAxis {
                        AxisMarks(position: .leading) { _ in
                            AxisGridLine(stroke: StrokeStyle(lineWidth: 0.5))
                                .foregroundStyle(Duck.hairline)
                            AxisValueLabel()
                                .font(.caption2.monospacedDigit())
                                .foregroundStyle(Duck.muted)
                        }
                    }
                    .chartXAxis {
                        AxisMarks { _ in
                            AxisValueLabel()
                                .font(.caption2.monospacedDigit())
                                .foregroundStyle(Duck.muted)
                        }
                    }
                    .chartYAxisLabel {
                        Text(weeklyChart.unit)
                            .font(.caption2.monospacedDigit())
                            .foregroundStyle(Duck.muted)
                    }
                    .frame(height: 160)
                    .padding(.vertical, 4)
                    .listRowBackground(Duck.surface)
                    .listRowSeparatorTint(Duck.hairline)
                } else {
                    Text("压缩更多文件后，这里会展示每周节省空间趋势")
                        .font(.caption)
                        .foregroundStyle(Duck.muted)
                        .listRowBackground(Duck.surface)
                        .listRowSeparatorTint(Duck.hairline)
                }
            }

            ForEach(groups, id: \.key) { g in
                Section(g.key) {
                    ForEach(g.items) { r in
                        RecordRow(record: r, showsBackground: false)
                            .listRowBackground(Duck.surface)
                            .listRowSeparatorTint(Duck.hairline)
                            .swipeActions(edge: .trailing, allowsFullSwipe: true) {
                                Button(role: .destructive) {
                                    modelContext.delete(r)
                                } label: {
                                    Label("删除", systemImage: "trash")
                                }
                                if r.status == .failed {
                                    Button {
                                        retryRecord = r
                                        showRetryImporter = true
                                    } label: {
                                        Label("重选文件", systemImage: "folder.badge.plus")
                                    }
                                    .tint(Duck.accent)
                                }
                                if r.status == .done && !r.replacedOriginal && r.outputAssetLocalID != nil && !r.assetLocalID.isEmpty {
                                    Button(role: .destructive) {
                                        Task { await deleteOriginals(for: [r]) }
                                    } label: {
                                        Label("删原片", systemImage: "trash.slash")
                                    }
                                    .tint(Duck.orange)
                                }
                                if r.status == .canceled {
                                    Button {
                                        r.statusRaw = JobStatus.pending.rawValue
                                        try? modelContext.save()
                                        QueueManager.sharedMain?.enqueue(records: [r])
                                    } label: {
                                        Label("重新压缩", systemImage: "arrow.clockwise")
                                    }
                                    .tint(Duck.accent)
                                }
                            }
                    }
                }
            }
        }
        .listStyle(.insetGrouped)
        .scrollContentBackground(.hidden)
        .background(Duck.paper.ignoresSafeArea())
    }

    // MARK: 重选文件（中断恢复：failed 且 sourceGone 的记录）

    private func handleRetryImport(_ result: Result<[URL], Error>) {
        guard let record = retryRecord else { return }
        switch result {
        case .success(let urls):
            guard let url = urls.first else { return }
            Task.detached(priority: .userInitiated) {
                let scoped = url.startAccessingSecurityScopedResource()
                defer {
                    if scoped {
                        url.stopAccessingSecurityScopedResource()
                    }
                }
                do {
                    let item = try MediaLibrary.importFile(from: url)
                    await MainActor.run {
                        // 清空原相册 ID，避免后续误将其当作相册素材触发"替换原片"删除
                        record.assetLocalID = ""
                        record.sourceFilePath = item.fileURL?.path
                        record.inputBytes = item.size
                        record.statusRaw = JobStatus.pending.rawValue
                        record.errorText = nil
                        try? modelContext.save()
                        QueueManager.sharedMain?.enqueue(records: [record])
                        retryRecord = nil
                    }
                } catch {
                    await MainActor.run {
                        retryError = error.localizedDescription
                    }
                }
            }
        case .failure(let error):
            retryError = error.localizedDescription
        }
    }

    private var avgText: String {
        guard totalInput > 0 else { return "0%" }
        let ratio = Double(totalFreed) / Double(totalInput)
        return Fmt.percent(ratio)
    }

    /// 周节省量：单位自适应（峰值 <500MB 用 MB，否则 GB），断档周补 0
    private var weeklyChart: (weeks: [(label: String, value: Double)], unit: String) {
        let cal = Calendar.current
        var buckets: [Date: Int64] = [:]
        for r in doneRecords {
            let weekStart = cal.dateInterval(of: .weekOfYear, for: r.createdAt)?.start ?? r.createdAt
            buckets[weekStart, default: 0] += r.savedBytes
        }
        guard let thisWeek = cal.dateInterval(of: .weekOfYear, for: Date())?.start else { return ([], "MB") }
        let weeks = (0..<8).reversed().compactMap { w -> (date: Date, bytes: Int64)? in
            guard let start = cal.date(byAdding: .weekOfYear, value: -w, to: thisWeek) else { return nil }
            return (start, buckets[start] ?? 0)
        }
        let useGB = (weeks.map(\.bytes).max() ?? 0) >= 500_000_000
        let unit = useGB ? "GB" : "MB"
        let weeksScaled = weeks.map { week in
            (label: week.date.formatted(.dateTime.month().day()),
             value: useGB ? Double(week.bytes) / 1_000_000_000.0 : Double(week.bytes) / 1_000_000.0)
        }
        return (weeksScaled, unit)
    }

    private var pendingDeleteCard: some View {
        VStack(alignment: .leading, spacing: 10) {
            HStack {
                Label("待删原片", systemImage: "trash.circle.fill")
                    .font(.subheadline.weight(.bold))
                    .foregroundStyle(Duck.ink)
                Spacer()
                Button(onlyPendingDelete ? "显示全部" : "仅看这些") {
                    onlyPendingDelete.toggle()
                }
                .font(.caption.weight(.semibold))
                .foregroundStyle(Duck.accent)
            }
            Text("有 \(pendingDeleteRecords.count) 个已压缩原片尚未删除，删掉可再腾出 \(Fmt.bytes(pendingDeleteBytes))。")
                .font(.caption)
                .foregroundStyle(Duck.muted)
            Button {
                Task { await deleteOriginals(for: pendingDeleteRecords) }
            } label: {
                HStack(spacing: 6) {
                    if isDeletingOriginals {
                        ProgressView()
                            .controlSize(.small)
                    }
                    Text(isDeletingOriginals ? "等待系统确认…" : "批量删除 \(pendingDeleteRecords.count) 个原片")
                        .font(.subheadline.weight(.semibold))
                }
                .frame(maxWidth: .infinity)
                .padding(.vertical, 9)
                .background(RoundedRectangle(cornerRadius: 10).fill(Color.red.opacity(0.12)))
                .foregroundStyle(Color.red)
            }
            .buttonStyle(.plain)
            .disabled(isDeletingOriginals)
        }
        .padding(.vertical, 2)
    }

    private func deleteOriginals(for targets: [CompressionRecord]) async {
        guard !targets.isEmpty, !isDeletingOriginals else { return }
        isDeletingOriginals = true
        defer { isDeletingOriginals = false }
        let existingTargets = targets.filter { MediaLibrary.lookupAsset(id: $0.assetLocalID) != nil }
        let goneTargets = targets.filter { MediaLibrary.lookupAsset(id: $0.assetLocalID) == nil }
        if !goneTargets.isEmpty {
            for r in goneTargets {
                r.replacedOriginal = true
            }
            try? modelContext.save()
        }
        guard !existingTargets.isEmpty else { return }
        let ids = existingTargets.map(\.assetLocalID)
        do {
            try await MediaLibrary.deleteAssets(localIDs: ids)
            var freedSum: Int64 = 0
            for r in existingTargets {
                r.replacedOriginal = true
                freedSum += r.savedBytes
            }
            recentlyDeletedCount += existingTargets.count
            recentlyDeletedBytes += freedSum
            try? modelContext.save()
            if onlyPendingDelete && pendingDeleteRecords.isEmpty {
                onlyPendingDelete = false
            }
        } catch {
            // 用户在系统确认框取消：保持原片状态不变
        }
    }

    private var groups: [(key: String, items: [CompressionRecord])] {
        let cal = Calendar.current
        let byDay = Dictionary(grouping: visibleRecords) { r in
            cal.startOfDay(for: r.createdAt)
        }
        let days = byDay.keys.sorted { a, b in a > b }
        return days.map { day in
            let items = (byDay[day] ?? []).sorted { a, b in a.createdAt > b.createdAt }
            return (key: dayTitle(day), items: items)
        }
    }

    private func dayTitle(_ d: Date) -> String {
        if Calendar.current.isDateInToday(d) { return "今天" }
        if Calendar.current.isDateInYesterday(d) { return "昨天" }
        return d.formatted(.dateTime.month().day())
    }
}

/// 历史记录行（首页与历史页共用）
struct RecordRow: View {
    let record: CompressionRecord
    var showsBackground: Bool = true

    var body: some View {
        HStack(spacing: 12) {
            ZStack {
                RoundedRectangle(cornerRadius: 10, style: .continuous)
                    .fill(Duck.surfaceRaised)
                Image(systemName: record.kind == .video ? "video" : "photo")
                    .font(.body.weight(.medium))
                    .foregroundStyle(Duck.ink)
            }
            .frame(width: 44, height: 44)
            VStack(alignment: .leading, spacing: 4) {
                Text(record.filename)
                    .font(.subheadline.weight(.medium))
                    .foregroundStyle(Duck.ink)
                    .lineLimit(1)
                statusText
            }
            Spacer()
            badge
        }
        .padding(showsBackground ? 12 : 0)
        .background(
            Group {
                if showsBackground {
                    RoundedRectangle(cornerRadius: 14, style: .continuous).fill(Duck.surfaceRaised)
                }
            }
        )
    }

    @ViewBuilder
    private var statusText: some View {
        switch record.status {
        case .done:
            HStack(spacing: 0) {
                Text("\(Fmt.bytes(record.inputBytes)) → \(Fmt.bytes(record.outputBytes))")
                    .font(.caption.monospacedDigit())
                    .foregroundStyle(Duck.muted)
                if let q = record.qualityScore {
                    Text(" · 画质 \(q) 分")
                        .font(.caption.monospacedDigit())
                        .foregroundStyle(Duck.muted)
                }
            }
        case .skipped:
            Text("已是最优，未改动")
                .font(.caption)
                .foregroundStyle(Duck.muted)
        case .failed:
            Text(record.errorText ?? "失败")
                .font(.caption)
                .foregroundStyle(Duck.red)
        case .pending:
            Text("待处理")
                .font(.caption)
                .foregroundStyle(Duck.muted)
        case .running:
            Text("处理中")
                .font(.caption)
                .foregroundStyle(Duck.muted)
        case .canceled:
            Text("已取消")
                .font(.caption)
                .foregroundStyle(Duck.muted)
        }
    }

    @ViewBuilder
    private var badge: some View {
        switch record.status {
        case .done:
            if let p = record.savingsPercent {
                TagBadge("省 \(Fmt.percent(p))", Duck.green)
            } else {
                TagBadge("完成", .secondary)
            }
        case .skipped:
            TagBadge("已是最优", Duck.muted)
        case .failed:
            TagBadge("失败", Duck.red)
        case .pending:
            TagBadge("待处理", Duck.orange)
        case .running:
            TagBadge("处理中", Duck.orange)
        case .canceled:
            TagBadge("已取消", Duck.muted)
        }
    }
}
