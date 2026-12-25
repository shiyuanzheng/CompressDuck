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
        let stats = RecordStats(records: records)
        NavigationStack {
            Group {
                if records.isEmpty {
                    emptyView
                } else {
                    list(stats: stats)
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
        VStack(spacing: 14) {
            Image("DuckEmpty")
                .resizable()
                .scaledToFit()
                .frame(maxWidth: 200)
                .clipShape(RoundedRectangle(cornerRadius: 20, style: .continuous))
            Text("还没有记录")
                .font(.headline.weight(.semibold))
                .foregroundStyle(Duck.ink)
            Text("去压缩第一个视频或照片，看看能腾出多少空间")
                .font(.subheadline)
                .foregroundStyle(Duck.muted)
        }
        .padding(.horizontal, 32)
        .frame(maxWidth: .infinity, maxHeight: .infinity)
    }

    private func list(stats: RecordStats) -> some View {
        let visibleRecords = onlyPendingDelete ? stats.pendingDeleteRecords : records
        let chart = weeklyChart
        return List {
            Section {
                VStack(alignment: .leading, spacing: 8) {
                    Text("累计腾出")
                        .font(.caption.weight(.medium))
                        .foregroundStyle(Duck.muted)
                    Text(Fmt.bytes(stats.totalFreed))
                        .font(.system(size: 28, weight: .bold, design: .rounded).monospacedDigit())
                        .foregroundStyle(Duck.ink)
                    DuckBaseline()
                    Text("共 \(stats.doneCount) 个文件，平均省 \(stats.avgSaving.map(Fmt.percent) ?? "0%")")
                        .font(.footnote.monospacedDigit())
                        .foregroundStyle(Duck.muted)
                }
                .padding(.vertical, 4)
                .frame(maxWidth: .infinity, alignment: .leading)
                .listRowBackground(Duck.surface)
                .listRowSeparatorTint(Duck.hairline)
            }

            if !stats.pendingDeleteRecords.isEmpty {
                Section {
                    pendingDeleteCard(stats: stats)
                        .listRowBackground(Duck.surface)
                        .listRowSeparatorTint(Duck.hairline)
                }
            }

            if recentlyDeletedCount > 0 {
                Section {
                    RecentlyDeletedHintCard(
                        count: recentlyDeletedCount,
                        bytes: recentlyDeletedBytes,
                        showBackground: false
                    )
                    .padding(.vertical, 4)
                    .listRowBackground(Duck.surface)
                    .listRowSeparatorTint(Duck.hairline)
                }
            }

            Section {
                if chart.totalBytes > 0 {
                    let latestLabel = chart.weeks.last?.label
                    VStack(alignment: .leading, spacing: 8) {
                        HStack {
                            Text("近 8 周共腾出")
                                .font(.caption)
                                .foregroundStyle(Duck.muted)
                            Spacer()
                            Text(Fmt.bytes(chart.totalBytes))
                                .font(.caption.weight(.semibold).monospacedDigit())
                                .foregroundStyle(Duck.ink)
                        }
                        Chart(chart.weeks, id: \.label) { item in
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
                            Text(chart.unit)
                                .font(.caption2.monospacedDigit())
                                .foregroundStyle(Duck.muted)
                        }
                        .frame(height: 156)
                    }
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
            } header: {
                Text("每周腾出空间")
            }

            ForEach(grouped(visibleRecords), id: \.key) { g in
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

    private func handleRetryImport(_ result: Result<[URL], Error>) {
        guard let record = retryRecord else { return }
        switch result {
        case .success(let urls):
            guard let url = urls.first else { return }
            Task.detached(priority: .userInitiated) {
                let scoped = url.startAccessingSecurityScopedResource()
                defer {
                    if scoped { url.stopAccessingSecurityScopedResource() }
                }
                do {
                    let item = try MediaLibrary.importFile(from: url)
                    await MainActor.run {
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

    private var weeklyChart: (weeks: [(label: String, value: Double)], unit: String, totalBytes: Int64) {
        let cal = Calendar.current
        guard let thisWeek = cal.dateInterval(of: .weekOfYear, for: Date())?.start else { return ([], "MB", 0) }
        var buckets: [Date: Int64] = [:]
        for r in records where r.status == .done {
            let weekStart = cal.dateInterval(of: .weekOfYear, for: r.createdAt)?.start ?? r.createdAt
            buckets[weekStart, default: 0] += r.savedBytes
        }
        let weeks = (0..<8).reversed().compactMap { w -> (date: Date, bytes: Int64)? in
            guard let start = cal.date(byAdding: .weekOfYear, value: -w, to: thisWeek) else { return nil }
            return (start, buckets[start] ?? 0)
        }
        let total = weeks.reduce(Int64(0)) { $0 + $1.bytes }
        let useGB = (weeks.map(\.bytes).max() ?? 0) >= 500_000_000
        let unit = useGB ? "GB" : "MB"
        let weeksScaled = weeks.map { week in
            (
                label: week.date.formatted(.dateTime.month().day()),
                value: useGB ? Double(week.bytes) / 1_000_000_000.0 : Double(week.bytes) / 1_000_000.0
            )
        }
        return (weeksScaled, unit, total)
    }

    private func pendingDeleteCard(stats: RecordStats) -> some View {
        VStack(alignment: .leading, spacing: 12) {
            HStack {
                Label("待删原片", systemImage: "trash.circle")
                    .font(.subheadline.weight(.semibold))
                    .foregroundStyle(Duck.ink)
                Spacer()
                Button(onlyPendingDelete ? "显示全部" : "仅看这些") {
                    DuckFeedback.selection()
                    onlyPendingDelete.toggle()
                }
                .font(.caption.weight(.semibold))
                .foregroundStyle(Duck.accent)
            }
            Text("有 \(stats.pendingDeleteRecords.count) 个已压缩原片尚未删除，删掉可再腾出 \(Fmt.bytes(stats.pendingDeleteBytes))。")
                .font(.caption.monospacedDigit())
                .foregroundStyle(Duck.muted)
            Button {
                Task { await deleteOriginals(for: stats.pendingDeleteRecords) }
            } label: {
                HStack(spacing: 8) {
                    if isDeletingOriginals {
                        ProgressView()
                            .controlSize(.small)
                    }
                    Text(isDeletingOriginals ? "等待系统确认" : "批量删除 \(stats.pendingDeleteRecords.count) 个原片")
                        .font(.subheadline.weight(.semibold).monospacedDigit())
                }
                .frame(maxWidth: .infinity)
                .padding(.vertical, 12)
                .background(Capsule().fill(Duck.red.opacity(0.12)))
                .foregroundStyle(Duck.red)
            }
            .buttonStyle(.plain)
            .disabled(isDeletingOriginals)
        }
        .padding(.vertical, 4)
    }

    /// 批量删除原片：单次批量查询 PHAsset（替代 2N 次逐条 lookupAsset）
    private func deleteOriginals(for targets: [CompressionRecord]) async {
        guard !targets.isEmpty, !isDeletingOriginals else { return }
        isDeletingOriginals = true
        defer { isDeletingOriginals = false }

        let existingMap = MediaLibrary.lookupAssets(ids: targets.map(\.assetLocalID))
        var existingTargets: [CompressionRecord] = []
        var goneCount = 0
        for r in targets {
            if existingMap[r.assetLocalID] != nil {
                existingTargets.append(r)
            } else {
                r.replacedOriginal = true
                goneCount += 1
            }
        }
        if goneCount > 0 {
            try? modelContext.save()
        }
        guard !existingTargets.isEmpty else { return }

        do {
            try await MediaLibrary.deleteAssets(localIDs: existingTargets.map(\.assetLocalID))
            var freedSum: Int64 = 0
            for r in existingTargets {
                r.replacedOriginal = true
                freedSum += r.savedBytes
            }
            recentlyDeletedCount += existingTargets.count
            recentlyDeletedBytes += freedSum
            try? modelContext.save()
            if onlyPendingDelete && RecordStats(records: records).pendingDeleteRecords.isEmpty {
                onlyPendingDelete = false
            }
        } catch {
            // 用户取消系统确认框：保持原片状态不变
        }
    }

    private func grouped(_ items: [CompressionRecord]) -> [(key: String, items: [CompressionRecord])] {
        let cal = Calendar.current
        let byDay = Dictionary(grouping: items) { cal.startOfDay(for: $0.createdAt) }
        return byDay.keys.sorted(by: >).map { day in
            let dayItems = (byDay[day] ?? []).sorted { $0.createdAt > $1.createdAt }
            return (key: dayTitle(day), items: dayItems)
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
            Text(record.errorText ?? "压缩后没能再变小，保持原样")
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
            TagBadge(record.errorText?.contains("实况") == true ? "已跳过" : "未改动", Duck.muted)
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
