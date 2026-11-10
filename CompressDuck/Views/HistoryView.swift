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
                if weekly.count > 1 {
                    Chart(weekly, id: \.label) { item in
                        BarMark(
                            x: .value("周", item.label),
                            y: .value("GB", item.gb)
                        )
                        .foregroundStyle(Color.accentColor)
                        .cornerRadius(4)
                    }
                    .chartYAxisLabel("GB")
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
}
