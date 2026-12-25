import SwiftUI
import SwiftData
import Photos

struct HomeView: View {
    var onShowAllHistory: () -> Void

    @Environment(QueueManager.self) private var queue
    @Environment(\.modelContext) private var modelContext
    @Environment(\.accessibilityReduceMotion) private var reduceMotion
    @Query(sort: \CompressionRecord.createdAt, order: .reverse)
    private var records: [CompressionRecord]

    @State private var showPicker = false
    @State private var showQueue = false
    @State private var showInsight = false
    @State private var showQueueInInsight = false
    @State private var confirmClearPending = false
    @AppStorage("hero.milestone1GB") private var milestone1GBDone = false
    @State private var heroHighlight = false
    @State private var deviceStorage: (available: Int64, total: Int64)? = HomeView.readDeviceStorage()

    var body: some View {
        let stats = RecordStats(records: records)
        NavigationStack {
            ScrollView {
                VStack(alignment: .leading, spacing: 0) {
                    heroSection(stats: stats)
                    statsLine(stats: stats)
                    actionSection
                    if queue.isRunning {
                        activeBanner.padding(.top, 16)
                    } else if !stats.pendingRecords.isEmpty {
                        resumeCard(pendingRecords: stats.pendingRecords).padding(.top, 16)
                    }
                    recentSection.padding(.top, 32)
                }
                .padding(.horizontal, 20)
                .padding(.top, 8)
                .padding(.bottom, 32)
            }
            .background(Duck.paper.ignoresSafeArea())
            .navigationTitle("压缩鸭")
            .navigationBarTitleDisplayMode(.inline)
            .onAppear {
                deviceStorage = HomeView.readDeviceStorage()
                checkMilestone(totalFreed: stats.totalFreed)
            }
        }
        .sheet(isPresented: $showPicker) {
            LibraryPickerView { picked, options in
                startCompression(picked: picked, options: options)
            }
        }
        .fullScreenCover(isPresented: $showQueue) {
            QueueView(onFinish: { showQueue = false })
        }
        .sheet(isPresented: $showInsight, onDismiss: { showQueueInInsight = false }) {
            if showQueueInInsight {
                QueueView(onFinish: { showInsight = false })
            } else {
                SpaceInsightView { items, options in
                    showQueueInInsight = true
                    startCompression(picked: items, options: options)
                }
            }
        }
        .confirmationDialog(
            "清除 \(stats.pendingRecords.count) 个未完成任务？",
            isPresented: $confirmClearPending,
            titleVisibility: .visible
        ) {
            Button("清除任务", role: .destructive) {
                for r in stats.pendingRecords {
                    modelContext.delete(r)
                }
                try? modelContext.save()
            }
            Button("取消", role: .cancel) {}
        } message: {
            Text("清除后这些任务不会自动继续，相册原片不受影响。")
        }
    }

    private func checkMilestone(totalFreed: Int64) {
        guard !milestone1GBDone, totalFreed >= 1_000_000_000 else { return }
        milestone1GBDone = true
        guard !reduceMotion else { return }
        heroHighlight = true
        Task {
            try? await Task.sleep(nanoseconds: 500_000_000)
            heroHighlight = false
        }
    }

    // MARK: 首屏读数（台秤式大数字压在鸭黄基线上）

    private func heroSection(stats: RecordStats) -> some View {
        VStack(alignment: .leading, spacing: 0) {
            Text("已腾出")
                .font(.subheadline.weight(.medium))
                .foregroundStyle(Duck.muted)
            Text(Fmt.bytes(stats.totalFreed))
                .font(.system(size: 52, weight: .bold, design: .rounded).monospacedDigit())
                .foregroundStyle(Duck.ink)
                .contentTransition(.numericText())
                .animation(reduceMotion ? nil : DuckMotion.snap, value: stats.totalFreed)
                .opacity(heroHighlight ? 0.8 : 1)
                .animation(reduceMotion ? nil : DuckMotion.snap, value: heroHighlight)
                .padding(.top, 4)
            DuckBaseline()
                .padding(.top, 12)
        }
        .padding(.top, 16)
        .frame(maxWidth: .infinity, alignment: .leading)
    }

    private func statsLine(stats: RecordStats) -> some View {
        VStack(alignment: .leading, spacing: 10) {
            Group {
                if let avg = stats.avgSaving {
                    Text("共 \(stats.doneCount) 个文件，平均省 \(Fmt.percent(avg))")
                } else {
                    Text("压完第一个文件，这里就是你的省空间账本")
                }
            }
            .font(.footnote.monospacedDigit())
            .foregroundStyle(Duck.muted)

            if let storage = deviceStorage, storage.total > 0 {
                let used = max(0, storage.total - storage.available)
                let ratio = min(1, max(0, Double(used) / Double(storage.total)))
                let barColor = ratio > 0.9 ? Duck.red : (ratio > 0.78 ? Duck.orange : Duck.accent)
                VStack(alignment: .leading, spacing: 6) {
                    HStack(alignment: .firstTextBaseline) {
                        Text("本机剩余 \(Fmt.bytes(storage.available))")
                            .font(.caption.weight(.medium).monospacedDigit())
                            .foregroundStyle(Duck.ink)
                        Text("/ 共 \(Fmt.bytes(storage.total))")
                            .font(.caption.monospacedDigit())
                            .foregroundStyle(Duck.muted)
                        Spacer()
                        if ratio > 0.88 {
                            Text("空间紧张")
                                .font(.caption2.weight(.semibold))
                                .foregroundStyle(Duck.red)
                        } else {
                            Text("已用 \(Fmt.percent(ratio))")
                                .font(.caption2.monospacedDigit())
                                .foregroundStyle(Duck.muted)
                        }
                    }
                    GeometryReader { geo in
                        ZStack(alignment: .leading) {
                            Capsule()
                                .fill(Duck.surfaceRaised)
                            Capsule()
                                .fill(barColor)
                                .frame(width: max(6, geo.size.width * ratio))
                        }
                    }
                    .frame(height: 6)
                }
                .padding(.top, 2)
            }
        }
        .padding(.top, 12)
    }

    private static func readDeviceStorage() -> (available: Int64, total: Int64)? {
        let url = URL(fileURLWithPath: NSHomeDirectory())
        let keys: Set<URLResourceKey> = [.volumeAvailableCapacityForImportantUsageKey, .volumeTotalCapacityKey]
        guard let values = try? url.resourceValues(forKeys: keys),
              let total = values.volumeTotalCapacity else { return nil }
        let avail = values.volumeAvailableCapacityForImportantUsage ?? 0
        return (available: avail, total: Int64(total))
    }

    private var actionSection: some View {
        VStack(spacing: 0) {
            Button {
                DuckFeedback.medium()
                showPicker = true
            } label: {
                Label("选择视频和照片", systemImage: "arrow.down.circle.fill")
            }
            .buttonStyle(DuckPrimaryButtonStyle())

            Button {
                DuckFeedback.light()
                showInsight = true
            } label: {
                HStack(spacing: 12) {
                    Image(systemName: "chart.bar.doc.horizontal")
                        .font(.title3)
                        .foregroundStyle(Duck.accent)
                        .frame(width: 24)
                    VStack(alignment: .leading, spacing: 2) {
                        Text("空间洞察")
                            .font(.subheadline.weight(.semibold))
                            .foregroundStyle(Duck.ink)
                        Text("按 4K / 录屏 / 大文件找出最占空间的素材")
                            .font(.caption)
                            .foregroundStyle(Duck.muted)
                    }
                    Spacer()
                    Image(systemName: "chevron.right")
                        .font(.caption.weight(.semibold))
                        .foregroundStyle(Duck.muted)
                        .accessibilityHidden(true)
                }
                .padding(16)
                .duckCard()
            }
            .buttonStyle(SquishButtonStyle())
            .accessibilityElement(children: .combine)
            .padding(.top, 12)

            Label("全程本机离线处理，不上传、不联网", systemImage: "lock.shield")
                .font(.caption)
                .foregroundStyle(Duck.muted)
                .frame(maxWidth: .infinity)
                .padding(.top, 14)
        }
        .padding(.top, 24)
    }

    private var activeBanner: some View {
        Button {
            showQueue = true
        } label: {
            HStack(spacing: 12) {
                ProgressRing(progress: queue.overallProgress)
                    .frame(width: 32, height: 32)
                VStack(alignment: .leading, spacing: 2) {
                    Text("正在压缩")
                        .font(.subheadline.weight(.semibold))
                        .foregroundStyle(Duck.ink)
                    Text("\(queue.doneCount + queue.busyJobsCount)/\(queue.jobs.count)，已腾出 \(Fmt.bytes(queue.freedThisSession))")
                        .font(.caption.monospacedDigit())
                        .foregroundStyle(Duck.muted)
                }
                Spacer()
                Image(systemName: "chevron.right")
                    .font(.caption.weight(.semibold))
                    .foregroundStyle(Duck.muted)
                    .accessibilityHidden(true)
            }
            .padding(16)
            .duckCard()
        }
        .buttonStyle(SquishButtonStyle())
        .accessibilityElement(children: .combine)
    }

    private func resumeCard(pendingRecords: [CompressionRecord]) -> some View {
        HStack(spacing: 12) {
            Image(systemName: "clock.arrow.circlepath")
                .font(.title3)
                .foregroundStyle(Duck.accent)
            VStack(alignment: .leading, spacing: 2) {
                Text("有 \(pendingRecords.count) 个任务未完成")
                    .font(.subheadline.weight(.semibold))
                    .foregroundStyle(Duck.ink)
                Text("接着压，还是先清掉？")
                    .font(.caption)
                    .foregroundStyle(Duck.muted)
            }
            Spacer()
            Button {
                confirmClearPending = true
            } label: {
                Text("清除")
                    .font(.caption.weight(.semibold))
                    .foregroundStyle(Duck.ink)
                    .padding(.horizontal, 12)
                    .padding(.vertical, 8)
                    .background(Capsule().fill(Duck.surfaceRaised))
            }
            .buttonStyle(SquishButtonStyle())
            Button {
                queue.enqueue(records: pendingRecords)
                showQueue = true
            } label: {
                Text("继续")
                    .font(.caption.weight(.semibold))
                    .foregroundStyle(.white)
                    .padding(.horizontal, 12)
                    .padding(.vertical, 8)
                    .background(Capsule().fill(Duck.primary))
            }
            .buttonStyle(SquishButtonStyle())
        }
        .padding(16)
        .duckCard()
    }

    private var recentSection: some View {
        VStack(alignment: .leading, spacing: 0) {
            HStack(alignment: .firstTextBaseline) {
                Text("最近记录")
                    .font(.headline.weight(.semibold))
                    .foregroundStyle(Duck.ink)
                Spacer()
                if !records.isEmpty {
                    Button("查看全部") { onShowAllHistory() }
                        .font(.subheadline.weight(.medium))
                        .foregroundStyle(Duck.accent)
                }
            }
            let recent = Array(records.prefix(3))
            if recent.isEmpty {
                Text("还没有记录。选几个视频或照片，看看能腾出多少。")
                    .font(.subheadline)
                    .foregroundStyle(Duck.muted)
                    .padding(.vertical, 24)
            } else {
                ForEach(Array(recent.enumerated()), id: \.element.id) { idx, r in
                    RecordRow(record: r, showsBackground: false)
                        .padding(.vertical, 12)
                    if idx < recent.count - 1 {
                        duckHairline()
                    }
                }
            }
        }
    }

    private func startCompression(picked: [PickedItem], options: CompressionOptions) {
        guard !picked.isEmpty else { return }
        queue.beginNewSession()
        var newRecords: [CompressionRecord] = []
        newRecords.reserveCapacity(picked.count)
        for p in picked {
            let r = CompressionRecord(
                assetLocalID: p.asset?.localIdentifier ?? "",
                filename: p.filename,
                kind: p.kind,
                inputBytes: p.size,
                options: options,
                sourceFilePath: p.fileURL?.path
            )
            modelContext.insert(r)
            newRecords.append(r)
        }
        try? modelContext.save()
        queue.enqueue(records: newRecords)
    }
}
