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
    /// 累计腾出首次破 1GB 的里程碑：hero 数字轻柔提示一次（仅一次，之后静默）
    @AppStorage("hero.milestone1GB") private var milestone1GBDone = false
    @State private var heroHighlight = false
    @State private var deviceStorage: (available: Int64, total: Int64)? = HomeView.readDeviceStorage()

    private var doneRecords: [CompressionRecord] {
        records.filter { r in r.status == .done }
    }

    private var totalFreed: Int64 {
        doneRecords.reduce(Int64(0)) { acc, r in acc + r.savedBytes }
    }

    private var avgSaving: Double? {
        let input = doneRecords.reduce(Int64(0)) { acc, r in acc + r.inputBytes }
        guard input > 0 else { return nil }
        return Double(totalFreed) / Double(input)
    }

    private var pendingRecords: [CompressionRecord] {
        records.filter { r in r.status == .pending }
    }

    var body: some View {
        NavigationStack {
            ScrollView {
                VStack(alignment: .leading, spacing: 0) {
                    heroSection
                    statsLine
                    actionSection
                    if queue.isRunning {
                        activeBanner.padding(.top, 16)
                    } else if !pendingRecords.isEmpty {
                        resumeCard.padding(.top, 16)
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
            }
        }
        .sheet(isPresented: $showPicker) {
            // 队列页在 picker sheet 内原位切换：不再"关 sheet → 延迟弹 cover"（两层 sheet 退场约 0.6s，
            // 延迟弹出会与退场动画相撞被系统吞掉，才会先跳回首页再跳完成页。内容替换无 present/dismiss 竞态。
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
            "清除 \(pendingRecords.count) 个未完成任务？",
            isPresented: $confirmClearPending,
            titleVisibility: .visible
        ) {
            Button("清除任务", role: .destructive) {
                for r in pendingRecords {
                    modelContext.delete(r)
                }
                try? modelContext.save()
            }
            Button("取消", role: .cancel) {}
        } message: {
            Text("清除后这些任务不会自动继续，相册原片不受影响。")
        }
    }

    private func checkMilestone() {
        guard !milestone1GBDone, totalFreed >= 1_000_000_000 else { return }
        milestone1GBDone = true
        guard !reduceMotion else { return }
        heroHighlight = true
        Task {
            try? await Task.sleep(nanoseconds: 500_000_000)
            heroHighlight = false
        }
    }

    // MARK: 首屏读数（本设计的记忆点：台秤式大数字压在鸭黄基线上）

    private var heroSection: some View {
        VStack(alignment: .leading, spacing: 0) {
            Text("已腾出")
                .font(.subheadline.weight(.medium))
                .foregroundStyle(Duck.muted)
            Text(Fmt.bytes(totalFreed))
                .font(.system(size: 52, weight: .bold, design: .rounded).monospacedDigit())
                .foregroundStyle(Duck.ink)
                .contentTransition(.numericText())
                .animation(reduceMotion ? nil : DuckMotion.snap, value: totalFreed)
                .opacity(heroHighlight ? 0.8 : 1)
                .animation(reduceMotion ? nil : DuckMotion.snap, value: heroHighlight)
                .onAppear { checkMilestone() }
                .padding(.top, 4)
            DuckBaseline()
                .padding(.top, 12)
        }
        .padding(.top, 16)
        .frame(maxWidth: .infinity, alignment: .leading)
    }

    private var statsLine: some View {
        VStack(alignment: .leading, spacing: 8) {
            Group {
                if let avg = avgSaving {
                    Text("共 \(doneRecords.count) 个文件，平均省 \(Fmt.percent(avg))")
                } else {
                    Text("压完第一个文件，这里就是你的省空间账本")
                }
            }
            .font(.footnote.monospacedDigit())
            .foregroundStyle(Duck.muted)
            if let storage = deviceStorage, storage.total > 0 {
                let used = max(0, storage.total - storage.available)
                let ratio = min(1, max(0, Double(used) / Double(storage.total)))
                VStack(alignment: .leading, spacing: 4) {
                    ProgressView(value: ratio)
                        .tint(ratio > 0.9 ? Duck.red : (ratio > 0.78 ? Duck.orange : Duck.accent))
                    Text("本机剩余 \(Fmt.bytes(storage.available)) / 共 \(Fmt.bytes(storage.total))")
                        .font(.caption2.monospacedDigit())
                        .foregroundStyle(Duck.muted)
                }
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
                        Text("找出相册里最占空间的文件")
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
            Label("全程本机处理，不上传、不联网", systemImage: "lock.shield")
                .font(.caption)
                .foregroundStyle(Duck.muted)
                .frame(maxWidth: .infinity)
                .padding(.top, 16)
        }
        .padding(.top, 24)
    }

    // MARK: 进行中的事（唯一配得上"卡片"的内容）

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
                    .accessibilityHidden(true)   // 装饰性箭头，VoiceOver 不读
            }
            .padding(16)
            .duckCard()
        }
        .buttonStyle(SquishButtonStyle())
        .accessibilityElement(children: .combine)   // 整卡一条 VoiceOver 摘要
    }

    private var resumeCard: some View {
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

    // MARK: 最近记录（扁平列表 + 发丝线，不再套卡片）

    private var recentSection: some View {
        VStack(alignment: .leading, spacing: 0) {
            HStack(alignment: .firstTextBaseline) {
                Text("最近记录")
                    .font(.headline.weight(.semibold))
                    .foregroundStyle(Duck.ink)
                Spacer()
                Button("查看全部") { onShowAllHistory() }
                    .font(.subheadline.weight(.medium))
                    .foregroundStyle(Duck.accent)
            }
            let recent = Array(records.prefix(3))
            if recent.isEmpty {
                Text("还没有记录。选几个视频或照片，看看能腾出多少。")
                    .font(.subheadline)
                    .foregroundStyle(Duck.muted)
                    .padding(.vertical, 24)
            } else {
                ForEach(recent) { r in
                    RecordRow(record: r, showsBackground: false)
                        .padding(.vertical, 12)
                    duckHairline()
                }
            }
        }
    }


    private func startCompression(picked: [PickedItem], options: CompressionOptions) {
        guard !picked.isEmpty else { return }
        queue.beginNewSession()   // 新会话：清掉上一轮已完成任务的展示（运行中的不动）
        var newRecords: [CompressionRecord] = []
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
        // 队列页呈现由调用链负责：picker 路径在 sheet 内原位切换，insight 路径同理（HomeView 顶层定义）。
    }
}
