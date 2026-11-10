import SwiftUI
import SwiftData
import Photos

struct HomeView: View {
    var onShowAllHistory: () -> Void

    @Environment(QueueManager.self) private var queue
    @Environment(\.modelContext) private var modelContext
    @Query(sort: \CompressionRecord.createdAt, order: .reverse)
    private var records: [CompressionRecord]

    @State private var showPicker = false
    @State private var showQueue = false
    @State private var showInsight = false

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

    private var activeTaskPending: [CompressionRecord] {
        records.filter { r in r.status == .pending || r.status == .running }
    }

    var body: some View {
        NavigationStack {
            ScrollView {
                VStack(alignment: .leading, spacing: 0) {
                    heroSection
                    statsLine
                    actionSection
                    if queue.isRunning {
                        activeBanner.padding(.top, 18)
                    } else if !pendingRecords.isEmpty {
                        resumeCard.padding(.top, 18)
                    } else if !activeTaskPending.isEmpty {
                        activeTaskCard.padding(.top, 18)
                    }
                    recentSection.padding(.top, 28)
                }
                .padding(.horizontal, 20)
                .padding(.top, 4)
                .padding(.bottom, 32)
            }
            .background(Duck.paper.ignoresSafeArea())
            .navigationTitle("压缩鸭")
            .navigationBarTitleDisplayMode(.inline)
        }
        .sheet(isPresented: $showPicker) {
            LibraryPickerView { picked in
                startCompression(picked: picked)
            }
        }
        .fullScreenCover(isPresented: $showQueue) {
            QueueView(onFinish: { showQueue = false })
        }
        .sheet(isPresented: $showInsight) {
            SpaceInsightView { items in
                showInsight = false
                startCompression(picked: items)
            }
        }
    }

    // MARK: 首屏读数（本设计的记忆点：台秤式大数字压在墨色基线上）

    private var heroSection: some View {
        VStack(alignment: .leading, spacing: 0) {
            Text("已腾出")
                .font(.subheadline.weight(.medium))
                .foregroundStyle(Duck.muted)
            Text(Fmt.bytes(totalFreed))
                .font(.system(size: 52, weight: .heavy, design: .rounded).monospacedDigit())
                .foregroundStyle(Duck.ink)
                .contentTransition(.numericText())
                .animation(.snappy(duration: 0.4), value: totalFreed)
                .padding(.top, 2)
            Rectangle()
                .fill(Duck.ink)
                .frame(width: 44, height: 4)
                .clipShape(Capsule())
                .padding(.top, 12)
        }
        .padding(.top, 16)
        .frame(maxWidth: .infinity, alignment: .leading)
    }

    private var statsLine: some View {
        Group {
            if let avg = avgSaving {
                Text("共 \(doneRecords.count) 个文件，平均省 \(Fmt.percent(avg))")
            } else {
                Text("压完第一个文件，这里就是你的省空间账本")
            }
        }
        .font(.footnote)
        .foregroundStyle(Duck.muted)
        .padding(.top, 12)
    }

    private var actionSection: some View {
        VStack(spacing: 0) {
            Button {
                showPicker = true
            } label: {
                Label("选择视频和照片", systemImage: "arrow.down.circle.fill")
                    .font(.system(.body, design: .rounded).weight(.bold))
                    .foregroundStyle(Duck.ink)
                    .frame(maxWidth: .infinity)
                    .padding(.vertical, 16)
                    .background(Capsule().fill(Duck.yellow))
            }
            .buttonStyle(SquishButtonStyle())
            Button {
                showInsight = true
            } label: {
                Text("空间洞察，找出最大的文件")
                    .font(.subheadline.weight(.semibold))
                    .foregroundStyle(Duck.yellowDeep)
            }
            .buttonStyle(.plain)
            .frame(maxWidth: .infinity)
            .padding(.top, 14)
            Label("全程在本机处理，不联网，无广告", systemImage: "lock.shield")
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
            }
            .padding(14)
            .duckCard()
        }
        .buttonStyle(SquishButtonStyle())
    }

    private var resumeCard: some View {
        HStack(spacing: 12) {
            Image(systemName: "clock.arrow.circlepath")
                .font(.title3)
                .foregroundStyle(Duck.yellowDeep)
            VStack(alignment: .leading, spacing: 2) {
                Text("有 \(pendingRecords.count) 个任务未完成")
                    .font(.subheadline.weight(.semibold))
                    .foregroundStyle(Duck.ink)
                Text("接着压，还是先清掉？")
                    .font(.caption)
                    .foregroundStyle(Duck.muted)
            }
            Spacer()
            Button("清除") {
                for r in pendingRecords {
                    modelContext.delete(r)
                }
                try? modelContext.save()
            }
            .buttonStyle(.bordered)
            .controlSize(.small)
            Button("继续") {
                queue.enqueue(records: pendingRecords)
                showQueue = true
            }
            .buttonStyle(.borderedProminent)
            .controlSize(.small)
        }
        .padding(14)
        .duckCard()
    }

    // MARK: 最近记录（扁平列表 + 发丝线，不再套卡片）

    private var recentSection: some View {
        VStack(alignment: .leading, spacing: 0) {
            HStack(alignment: .firstTextBaseline) {
                Text("最近记录")
                    .font(.system(.headline, design: .rounded))
                    .foregroundStyle(Duck.ink)
                Spacer()
                Button("查看全部") { onShowAllHistory() }
                    .font(.subheadline.weight(.semibold))
                    .foregroundStyle(Duck.yellowDeep)
            }
            let recent = Array(records.prefix(3))
            if recent.isEmpty {
                Text("还没有记录。选几个视频或照片，看看能腾出多少。")
                    .font(.subheadline)
                    .foregroundStyle(Duck.muted)
                    .padding(.vertical, 22)
            } else {
                ForEach(recent) { r in
                    RecordRow(record: r, showsBackground: false)
                        .padding(.vertical, 12)
                    duckHairline()
                }
            }
        }
    }


    // MARK: 首页任务入口（问题11：任务未完成时首页可重新进入队列页）

    private var pendingRecords: [CompressionRecord] {
        records.filter { r in r.status == .pending || r.status == .running }
    }

    private var activeTaskCard: some View {
        Group {
            if !pendingRecords.isEmpty {
                Button {
                    showQueue = true
                } label: {
                    HStack(spacing: 12) {
                        Image(systemName: "arrow.down.circle.fill")
                            .font(.system(size: 20))
                            .foregroundStyle(Duck.yellowDeep)
                        VStack(alignment: .leading, spacing: 2) {
                            Text("压缩任务进行中")
                                .font(.subheadline.weight(.semibold))
                                .foregroundStyle(Duck.ink)
                            Text("\(pendingRecords.count) 项待完成，点按查看进度")
                                .font(.caption.monospacedDigit())
                                .foregroundStyle(Duck.muted)
                        }
                        Spacer()
                        Image(systemName: "chevron.right")
                            .font(.caption.weight(.semibold))
                            .foregroundStyle(Duck.muted)
                    }
                    .padding(14)
                    .duckCard()
                }
                .buttonStyle(SquishButtonStyle())
            }
        }
    }
    private func startCompression(picked: [PickedItem]) {
        guard !picked.isEmpty else { return }
        let defaults = UserDefaults.standard
        let tier = QualityTier(rawValue: defaults.string(forKey: SettingsKeys.defaultTier) ?? "") ?? .medium
        let cap = ResolutionCap(rawValue: defaults.string(forKey: SettingsKeys.defaultCap) ?? "") ?? .original
        let format = OutputFormat(rawValue: defaults.string(forKey: SettingsKeys.defaultFormat) ?? "") ?? .hevc
        let audio = AudioOption(rawValue: defaults.string(forKey: SettingsKeys.defaultAudio) ?? "") ?? .keep
        let fps = FpsCap(rawValue: defaults.string(forKey: SettingsKeys.defaultFps) ?? "") ?? .original
        let options = CompressionOptions(tier: tier, cap: cap, format: format, audio: audio, fps: fps)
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
        showQueue = true
    }
}
