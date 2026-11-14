import SwiftUI
import SwiftData
import Charts

struct HistoryView: View {
    @Environment(\.modelContext) private var modelContext
    @State private var retryRecord: CompressionRecord?
    @State private var showRetryImporter = false
    @State private var retryError: String?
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
            .background(Color(.systemGroupedBackground))
            .onChange(of: retryRecord) { _, rec in
                if rec != nil { showRetryImporter = true }
            }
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
        VStack(spacing: 10) {
            Text("🦆")
                .font(.system(size: 52))
            Text("还没有记录")
                .font(.headline)
            Text("去压缩第一个视频或照片试试")
                .font(.subheadline)
                .foregroundStyle(.secondary)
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

    private var list: some View {
        List {
            Section {
                VStack(alignment: .leading, spacing: 4) {
                    Text("累计腾出 \(Fmt.bytes(totalFreed))")
                        .font(.title3.weight(.heavy))
                    Text("共 \(doneRecords.count) 个文件，平均省 \(avgText)")
                        .font(.subheadline)
                        .foregroundStyle(.secondary)
                }
                .frame(maxWidth: .infinity, alignment: .leading)
                .listRowBackground(Color.accentColor.opacity(0.15))
            }

            Section("每周腾出空间") {
                if weeklyChart.weeks.contains(where: { $0.value > 0 }) {
                    Chart(weeklyChart.weeks, id: \.label) { item in
                        BarMark(
                            x: .value("周", item.label),
                            y: .value(unit, item.value)
                        )
                        .foregroundStyle(Color.accentColor)
                        .cornerRadius(4)
                    }
                    .chartYAxisLabel(weeklyChart.unit)
                    .frame(height: 140)
                    .listRowBackground(Color.clear)
                } else {
                    Text("压缩更多文件后，这里会展示每周节省空间趋势")
                        .font(.caption)
                        .foregroundStyle(.secondary)
                        .listRowBackground(Color.clear)
                }
            }

            ForEach(groups, id: \.key) { g in
                Section(g.key) {
                    ForEach(g.items) { r in
                        RecordRow(record: r, showsBackground: false)
                            .swipeActions(edge: .trailing, allowsFullSwipe: true) {
                                Button(role: .destructive) {
                                    modelContext.delete(r)
                                } label: {
                                    Label("删除", systemImage: "trash")
                                }
                                if r.status == .failed {
                                    Button {
                                        retryRecord = r
                                    } label: {
                                        Label("重选文件", systemImage: "folder.badge.plus")
                                    }
                                    .tint(Duck.yellowDeep)
                                }
                                if r.status == .canceled {
                                    Button {
                                        r.statusRaw = JobStatus.pending.rawValue
                                        try? modelContext.save()
                                        QueueManager.sharedMain?.enqueue(records: [r])
                                    } label: {
                                        Label("重新压缩", systemImage: "arrow.clockwise")
                                    }
                                    .tint(Duck.yellowDeep)
                                }
                            }
                    }
                }
            }
        }
        .listStyle(.insetGrouped)
    }

    // MARK: 重选文件（中断恢复：failed 且 sourceGone 的记录）

    private func handleRetryImport(_ result: Result<[URL], Error>) {
        guard let record = retryRecord else { return }
        switch result {
        case .success(let urls):
            guard let url = urls.first else { return }
            let scoped = url.startAccessingSecurityScopedResource()
            defer {
                if scoped {
                    url.stopAccessingSecurityScopedResource()
                }
            }
            do {
                let item = try MediaLibrary.importFile(from: url)
                record.sourceFilePath = item.fileURL?.path
                record.inputBytes = item.size
                record.statusRaw = JobStatus.pending.rawValue
                record.errorText = nil
                try? modelContext.save()
                QueueManager.sharedMain?.enqueue(records: [record])
                retryRecord = nil
            } catch {
                retryError = error.localizedDescription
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
        let f = DateFormatter()
        f.dateFormat = "M/d"
        guard let thisWeek = cal.dateInterval(of: .weekOfYear, for: Date())?.start else { return ([], "MB") }
        let weeks = (0..<8).reversed().compactMap { w -> (date: Date, bytes: Int64)? in
            guard let start = cal.date(byAdding: .weekOfYear, value: -w, to: thisWeek) else { return nil }
            return (start, buckets[start] ?? 0)
        }
        let useGB = (weeks.map(\.bytes).max() ?? 0) >= 500 * 1024 * 1024
        let unit = useGB ? "GB" : "MB"
        let weeksScaled = weeks.map { week in
            (label: f.string(from: week.date),
             value: useGB ? Double(week.bytes) / 1_000_000_000.0 : Double(week.bytes) / 1_000_000.0)
        }
        return (weeksScaled, unit)
    }

    private var groups: [(key: String, items: [CompressionRecord])] {
        let cal = Calendar.current
        let byDay = Dictionary(grouping: records) { r in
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
        let f = DateFormatter()
        f.dateFormat = "M月d日"
        return f.string(from: d)
    }
}

/// 历史记录行（首页与历史页共用）
struct RecordRow: View {
    let record: CompressionRecord
    var showsBackground: Bool = true

    var body: some View {
        HStack(spacing: 12) {
            ZStack {
                RoundedRectangle(cornerRadius: 10)
                    .fill(Color.accentColor.opacity(0.18))
                Image(systemName: record.kind == .video ? "video.fill" : "photo.on.rectangle")
                    .foregroundStyle(Color.accentColor)
            }
            .frame(width: 44, height: 44)
            VStack(alignment: .leading, spacing: 3) {
                Text(record.filename)
                    .font(.subheadline.weight(.medium))
                    .lineLimit(1)
                statusText
            }
            Spacer()
            badge
        }
        .padding(showsBackground ? 10 : 0)
        .background(
            Group {
                if showsBackground {
                    RoundedRectangle(cornerRadius: 14).fill(Color(.tertiarySystemGroupedBackground))
                }
            }
        )
    }

    @ViewBuilder
    private var statusText: some View {
        switch record.status {
        case .done:
            Text("\(Fmt.bytes(record.inputBytes)) → \(Fmt.bytes(record.outputBytes))")
            if let q = record.qualityScore {
                Text(" · 画质 \(q) 分").font(.caption).foregroundStyle(.secondary)
            }
        case .skipped:
            Text("已是最优，未改动")
        case .failed:
            Text(record.errorText ?? "失败")
                .foregroundStyle(Duck.red)
        case .pending:
            Text("待处理")
        case .running:
            Text("处理中")
        case .canceled:
            Text("已取消")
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
            TagBadge("已最优", Duck.muted)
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
