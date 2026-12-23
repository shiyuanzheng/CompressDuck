import Foundation
import AVFoundation
import Photos
import SwiftData
import Observation
import UIKit
import UserNotifications
import os

/// 压缩队列：串行处理、实时进度、随时取消、断点续压（任务落库，启动后自动继续）
@MainActor
@Observable
final class QueueManager {
    enum Phase: Equatable {
        case waiting
        case preparing
        case downloading
        case compressing
        case saving
        case done
        case skipped
        case failed
        case canceled
    }

    struct Job: Identifiable {
        let id: UUID
        let record: CompressionRecord
        var asset: PHAsset?
        var fileURL: URL?
        var phase: Phase
        var progress: Double
        var outputURL: URL?
        var savedLocalID: String?
        var cancelFlag: CancelFlag?
        var retryAttempt: Int?
        var outputBytes: Int64

        init(record: CompressionRecord) {
            self.id = record.id
            self.record = record
            self.phase = .waiting
            self.progress = 0
            self.outputURL = nil
            self.savedLocalID = nil
            self.outputBytes = 0
        }

        var isBusy: Bool {
            phase == .waiting || phase == .preparing || phase == .downloading || phase == .compressing || phase == .saving
        }

        var isTerminal: Bool {
            // canceled 计入终态：否则"全部取消"后 allFinished 永远为 false，
            // 队列页卡死在"压缩中"（进度停住、无完成出口）。record 仍是 pending，断点续压不受影响。
            phase == .done || phase == .skipped || phase == .failed || phase == .canceled
        }
    }

    private(set) var jobs: [Job] = []
    private(set) var isRunning = false
    var modelContext: ModelContext?
    private var activeCancelFlag: CancelFlag?

    private struct PendingPhotoSave {
        let jobID: UUID
        let data: Data
        let outputExtension: String
        let filename: String
        let creationDate: Date?
        let sourceAsset: PHAsset?
        let sourceFilePathToDelete: String?
    }

    private var pendingPhotoSaves: [PendingPhotoSave] = []
    private static let photoSaveBatchSize = 12

    /// 本轮会话中，用户已明确选择"保留原片"，不再重复弹删除提示
    var deletePromptDismissed = false

    /// 本轮会话已移入相册「最近删除」的原片数量与预计可释放体积
    private(set) var deletedOriginalsCount = 0
    private(set) var deletedOriginalsBytes: Int64 = 0

    var doneCount: Int {
        jobs.filter { job in job.phase == .done }.count
    }

    var allFinished: Bool {
        !jobs.isEmpty && jobs.allSatisfy { job in job.isTerminal }
    }

    /// 批次摘要（问题16：区分单/多文件与视频/图片/混合）
    struct BatchSummary {
        let count: Int
        let videos: Int
        let photos: Int
        let fromFiles: Int
        var kindLabel: String {
            if videos > 0 && photos > 0 { return "混合" }
            if videos > 0 { return "视频" }
            return "图片"
        }
        var countLabel: String {
            count == 1 ? "单个文件" : "\(count) 个文件"
        }
        var sourceLabel: String {
            fromFiles > 0 ? "，其中 \(fromFiles) 个来自文件" : ""
        }
    }

    var batchSummary: BatchSummary? {
        guard !jobs.isEmpty else { return nil }
        let done = jobs.filter { job in job.isTerminal }
        let target = done.isEmpty ? jobs : done
        return BatchSummary(
            count: target.count,
            videos: target.filter { job in job.record.kind == .video }.count,
            photos: target.filter { job in job.record.kind == .photo }.count,
            fromFiles: target.filter { job in job.record.sourceFilePath != nil }.count
        )
    }

    var freedThisSession: Int64 {
        jobs.reduce(Int64(0)) { acc, job in
            // 直接算字节差：record.savedBytes 按落库状态判定，与内存态 phase 可能不同步
            guard job.phase == .done else { return acc }
            return acc + max(0, job.record.inputBytes - job.record.outputBytes)
        }
    }

    /// 已压缩完成且压缩件已入库、原片还没删的相册素材（排除文件导入的空 ID 任务）
    var replaceableJobs: [Job] {
        jobs.filter { job in
            job.phase == .done
                && job.savedLocalID != nil
                && !job.record.assetLocalID.isEmpty
                && !job.record.replacedOriginal
        }
    }

    /// 保存失败的任务：压缩成功（outputURL 还在）但入库失败 → phase .failed
    /// 与压缩失败（outputURL == nil）区分开
    var saveFailedCount: Int {
        jobs.filter { job in
            job.phase == .failed && job.outputURL != nil
        }.count
    }

    var unsavedJobs: [Job] {
        jobs.filter { job in
            job.phase == .done && job.savedLocalID == nil && job.outputURL != nil
        }
    }

    var busyJobIndex: Int? {
        jobs.firstIndex { job in job.isBusy }
    }
    var busyJobsCount: Int {
        jobs.filter { j in j.isBusy }.count
    }

    var busyJobText: String {
        if let i = busyJobIndex {
            return "\(i + 1)/\(jobs.count)"
        }
        return "-/\(jobs.count)"
    }

    var replaceableBytes: Int64 {
        replaceableJobs.reduce(Int64(0)) { acc, job in
            acc + max(0, job.record.inputBytes - job.record.outputBytes)
        }
    }
    var overallProgress: Double {
        guard !jobs.isEmpty else { return 0 }
        var sum = 0.0
        for job in jobs {
            if job.isTerminal {
                sum += 1
            } else if job.phase == .compressing {
                sum += min(1, max(0, job.progress))
            } else if job.phase == .saving {
                sum += 0.97
            }
        }
        return sum / Double(jobs.count)
    }

    // MARK: 入队与续压

    func enqueue(records: [CompressionRecord]) {
        // 防重复：同一素材（assetLocalID 或源文件路径）不允许重复入队（防连点）。
        // 已取消的任务原位复活（重新压缩入口），运行中/已完成的照旧跳过。
        for r in records where r.status == .pending || r.status == .running || r.status == .canceled {
            if let idx = jobs.firstIndex(where: { j in
                (!r.assetLocalID.isEmpty && j.record.assetLocalID == r.assetLocalID)
                    || ((r.sourceFilePath ?? "").isEmpty == false && j.record.sourceFilePath == r.sourceFilePath)
            }) {
                if jobs[idx].phase == .canceled {
                    jobs[idx].phase = .waiting
                    jobs[idx].progress = 0
                    jobs[idx].record.statusRaw = JobStatus.pending.rawValue
                }
                continue
            }
            var job = Job(record: r)
            if let sp = r.sourceFilePath, !sp.isEmpty {
                job.fileURL = URL(fileURLWithPath: sp)
            }
            jobs.append(job)
        }
        // 通知权限不再在入队时请求（无上下文的系统弹窗体验差），
        // 改为用户点"后台运行"离开时请求（QueueView），此刻通知才真正有用
        saveContext()
        startIfNeeded()
    }

    /// 启动时把上次没压完的任务重新排队
    func resumePendingIfEnabled() {
        let defaults = UserDefaults.standard
        let enabled = defaults.object(forKey: SettingsKeys.autoResume) == nil
            ? true
            : defaults.bool(forKey: SettingsKeys.autoResume)
        guard enabled, let ctx = modelContext else { return }
        let all = (try? ctx.fetch(FetchDescriptor<CompressionRecord>())) ?? []
        let pending = all.filter { r in r.status == .pending || r.status == .running }
        guard !pending.isEmpty else { return }
        enqueue(records: pending)
    }

    private func startIfNeeded() {
        if isRunning { return }
        guard jobs.contains(where: { j in j.phase == .waiting }) else { return }
        isRunning = true
        Task { await processQueue() }
    }

    private func processQueue() async {
        isRunning = true
        beginBackgroundKeepAlive()
        defer {
            endBackgroundKeepAlive()
            notifyCompletionIfUseful()
        }
        await withTaskGroup(of: MediaKind?.self) { group in
            var activeVideos = 0
            var activePhotos = 0
            while true {
                // 1. 优先调度一个视频（走硬件编解码引擎）
                if activeVideos == 0,
                   let vIdx = jobs.firstIndex(where: { $0.phase == .waiting && $0.record.kind == .video }) {
                    jobs[vIdx].phase = .preparing
                    activeVideos += 1
                    let captured = vIdx
                    group.addTask { [weak self] in
                        await self?.runJob(index: captured)
                        return .video
                    }
                    continue
                }
                // 2. 异构并行：去除队头阻塞，视频硬件编码期间允许适量照片并行（过热/内存压力时自动退让）
                let thermal = ProcessInfo.processInfo.thermalState
                let basePhotoLimit = QueueManager.currentPhotoConcurrency
                let maxPhotosWithVideo = (QueueManager.memoryPressure || thermal == .serious || thermal == .critical) ? 0 : min(2, basePhotoLimit)
                let photoLimit = activeVideos > 0 ? maxPhotosWithVideo : basePhotoLimit
                if activePhotos < photoLimit,
                   let pIdx = jobs.firstIndex(where: { $0.phase == .waiting && $0.record.kind == .photo }) {
                    jobs[pIdx].phase = .preparing
                    activePhotos += 1
                    let captured = pIdx
                    group.addTask { [weak self] in
                        await self?.runJob(index: captured)
                        return .photo
                    }
                    continue
                }
                if pendingPhotoSaves.count >= Self.photoSaveBatchSize {
                    await flushPendingPhotoSaves()
                }
                if activeVideos + activePhotos > 0 {
                    if let finishedKind = await group.next() {
                        if finishedKind == .video {
                            activeVideos = max(0, activeVideos - 1)
                        } else if finishedKind == .photo {
                            activePhotos = max(0, activePhotos - 1)
                        }
                    }
                } else {
                    break
                }
            }
        }
        await flushPendingPhotoSaves()
        isRunning = false
    }

    // MARK: 单个任务执行（含瞬时错误自动重试一次）

    private func runJob(index: Int) async {
        do {
            try await runJobOnce(index: index)
        } catch is CancellationError {
            // 用户主动取消：落库为 canceled，断点续压与首页"未完成"提醒都不再纠缠
            jobs[index].record.statusRaw = JobStatus.canceled.rawValue
            jobs[index].record.errorText = nil
            jobs[index].phase = .canceled
            saveContext()
        } catch {
            // 瞬时错误自动重试一次（iCloud 抖动等）；第二次失败才标记失败
            jobs[index].retryAttempt = (jobs[index].retryAttempt ?? 0) + 1
            if jobs[index].retryAttempt == 1, retryable(error) {
                DuckLog.compress.info("瞬时错误，自动重试: \(error.localizedDescription)")
                jobs[index].phase = .waiting
                jobs[index].progress = 0
                saveContext()
                return
            }
            jobs[index].record.statusRaw = JobStatus.failed.rawValue
            jobs[index].record.errorText = Fmt.failureDetail(error, kind: jobs[index].record.kind)
            jobs[index].record.finishedAt = Date()
            jobs[index].phase = .failed
            saveContext()
        }
    }

    private func retryable(_ error: Error) -> Bool {
        let ns = error as NSError
        // iCloud/网络类错误可重试；编码不支持、文件不存在等结构性错误不重试
        if ns.domain == "PHPhotosErrorDomain" { return true }
        if ns.domain == NSURLErrorDomain { return true }
        return false
    }

    private func runJobOnce(index: Int) async throws {
        guard index < jobs.count else { return }
        let record = jobs[index].record
        if let sp = record.sourceFilePath, !sp.isEmpty {
            return await runFileJob(index: index)
        }
        jobs[index].phase = .preparing
        record.statusRaw = JobStatus.running.rawValue
        saveContext()

        let flag = CancelFlag()
        jobs[index].cancelFlag = flag
        let shouldCancel: @Sendable () -> Bool = { flag.isCanceled }
        let recordID = record.id
        let onProgress: @Sendable (Double) -> Void = { p in
            DispatchQueue.main.async {
                NotificationCenter.default.post(name: .duckJobProgress, object: nil, userInfo: ["id": recordID, "p": p])
            }
        }

        do {
            guard let asset = MediaLibrary.lookupAsset(id: record.assetLocalID) else {
                throw CompressionError.assetGone
            }
            jobs[index].asset = asset
            let options = record.options

            if record.kind == MediaKind.video {
                jobs[index].phase = .downloading
                let resolved = try await MediaLibrary.resolveVideo(asset: asset)
                defer {
                    if resolved.needsCleanup {
                        try? FileManager.default.removeItem(at: resolved.url)
                    }
                }
                let inputURL = resolved.url
                // 比较基准用实际输入文件大小（相册资源大小与本地文件可能不一致，
                // 用错基准会把"压小了"误判成"没压小"）
                let actualInput = FileManager.default.fileSize(at: inputURL)
                record.inputBytes = actualInput > 0 ? actualInput : (MediaLibrary.fileSize(of: asset) ?? 0)
                jobs[index].phase = .compressing
                let skipped = try await compressVideoAndHandleResult(
                    index: index,
                    inputURL: inputURL,
                    options: options,
                    shouldCancel: shouldCancel,
                    onProgress: onProgress
                )
                if skipped { return }
            } else {
                let defaults = UserDefaults.standard
                let skipLive = defaults.object(forKey: SettingsKeys.skipLivePhoto) == nil
                    ? true
                    : defaults.bool(forKey: SettingsKeys.skipLivePhoto)
                if skipLive && asset.playbackStyle == .livePhoto {
                    record.statusRaw = JobStatus.skipped.rawValue
                    record.errorText = "实况照片已跳过（避免变为静态图）"
                    record.finishedAt = Date()
                    jobs[index].phase = .skipped
                    saveContext()
                    return
                }
                jobs[index].phase = .downloading
                let data = try await MediaLibrary.photoData(asset: asset)
                record.inputBytes = Int64(data.count)
                jobs[index].phase = .compressing
                jobs[index].progress = 0.5
                let computeScore = !QueueManager.memoryPressure
                    && jobs.filter({ $0.record.kind == .photo }).count <= 10
                    && data.count <= 25_000_000
                let (outData, qScore) = try await Task.detached(priority: .userInitiated) {
                    let compressed = try PhotoCompressor.compress(data: data, options: options)
                    let score = computeScore ? QualityScore.score(original: data, compressed: compressed) : nil
                    return (compressed, score)
                }.value
                // 判定：省 1% 以上即保留。原阈值 90%（省 10%）过苛刻——
                // iPhone 原片在 quality 0.7 下常常只省 5%~8%，明明压出了更小的文件
                // 却被判"已是最优"直接丢弃，用户表现为"有空间却压不了"
                let floor = Int64(Double(data.count) * 0.99)
                if data.count > 0 && Int64(outData.count) >= floor {
                    record.statusRaw = JobStatus.skipped.rawValue
                    record.finishedAt = Date()
                    jobs[index].phase = .skipped
                    saveContext()
                    return
                }
                let ext = PhotoCompressor.outputExtension(
                    for: outData,
                    fallback: options.format == OutputFormat.hevc ? "heic" : "jpg"
                )
                record.outputBytes = Int64(outData.count)
                record.qualityScore = qScore
                jobs[index].outputBytes = record.outputBytes
                try await handlePhotoOutput(
                    index: index,
                    outData: outData,
                    outputExtension: ext,
                    creationDate: asset.creationDate,
                    sourceAsset: asset,
                    sourceFilePathToDelete: nil
                )
            }

            record.finishedAt = record.finishedAt ?? Date()
            DuckLog.compress.info("任务完成: \(record.filename) \(record.inputBytes)->\(record.outputBytes)")
            saveContext()
        } catch is CancellationError {
            throw CancellationError()
        } catch {
            throw error
        }
    }

    // MARK: 进度回传与工具

    private var progressObserver: (any NSObjectProtocol)?
    private let progressQueueLabel = "duck.progress"

    init() {
        progressObserver = NotificationCenter.default.addObserver(
            forName: .duckJobProgress,
            object: nil,
            queue: .main
        ) { note in
            guard let id = note.userInfo?["id"] as? UUID else { return }
            let p = (note.userInfo?["p"] as? NSNumber)?.doubleValue ?? 0
            Task { @MainActor in
                QueueManager.sharedMain?.setProgress(recordID: id, p)
            }
        }
    }

    static var sharedMain: QueueManager?

    private func setProgress(recordID: UUID, _ p: Double) {
        guard let idx = jobs.firstIndex(where: { j in j.id == recordID }) else { return }
        jobs[idx].progress = p
        if jobs[idx].phase == .preparing || jobs[idx].phase == .downloading {
            jobs[idx].phase = .compressing
        }
    }

    private func saveContext() {
        try? modelContext?.save()
    }

    // MARK: 保存 / 替换 / 删除

    private func autoSaveIfEnabled(index: Int) async {
        guard index < jobs.count else { return }
        guard let url = jobs[index].outputURL else { return }
        let defaults = UserDefaults.standard
        let auto = defaults.object(forKey: SettingsKeys.autoSave) == nil
            ? true
            : defaults.bool(forKey: SettingsKeys.autoSave)
        if !auto {
            jobs[index].phase = .done
            jobs[index].record.statusRaw = JobStatus.done.rawValue
            return
        }
        await saveJob(index: index)
    }

    private func saveJob(index: Int) async {
        guard index < jobs.count else { return }
        guard let url = jobs[index].outputURL else { return }
        let record = jobs[index].record
        let creationDate = jobs[index].asset?.creationDate
            ?? record.sourceFilePath.flatMap { path -> Date? in
                let attrs = try? FileManager.default.attributesOfItem(atPath: path)
                return attrs?[.modificationDate] as? Date
            }
        jobs[index].phase = .saving
        do {
            // 保存前校验：文件必须存在且非空。缺失/0 字节说明临时文件被清理或
            // 管线异常，直接入库会存进相册一个坏文件（打不开的 0 字节视频）
            let fileSize = FileManager.default.fileSize(at: url)
            guard fileSize > 0 else {
                throw CompressionError.encodeFailed
            }
            let newID = try await MediaLibrary.saveFile(
                kind: record.kind,
                fileURL: url,
                filename: record.filename,
                creationDate: creationDate,
                sourceAsset: jobs[index].asset
            )
            jobs[index].record.outputAssetLocalID = newID
            // Job.savedLocalID 必须同步赋值：replaceableJobs/replaceOriginal 都以它为前提，
            // 之前从未赋值 → 删除原片提示永远不弹、单项替换永远静默跳过删除
            jobs[index].savedLocalID = newID
            try? FileManager.default.removeItem(at: url)
            jobs[index].outputURL = nil
            jobs[index].phase = .done
            jobs[index].record.statusRaw = JobStatus.done.rawValue
            // 记录压缩标记（选择器角标：-X%）
            if !record.assetLocalID.isEmpty, record.inputBytes > 0 {
                let saved = Double(record.inputBytes - record.outputBytes) / Double(record.inputBytes)
                if saved > 0 {
                    SizeScanCache.markCompressed(assetLocalID: record.assetLocalID, savedPercent: saved)
                }
            }
        } catch {
            if index < jobs.count {
                jobs[index].record.errorText = "保存失败: " + error.localizedDescription
                jobs[index].phase = .failed
                jobs[index].record.statusRaw = JobStatus.failed.rawValue
            }
        }
        saveContext()
    }

    func saveJob(id: UUID) async {
        guard let idx = jobs.firstIndex(where: { j in j.id == id }) else { return }
        await saveJob(index: idx)
    }

    func saveAllUnsaved() async {
        let ids = unsavedJobs.map { job in job.id }
        for id in ids {
            await saveJob(id: id)
        }
    }

    /// 单项"替换原片"：先把压缩件存回相册，再删除原片
    func replaceOriginal(id: UUID) async {
        guard let idx = jobs.firstIndex(where: { j in j.id == id }) else { return }
        if jobs[idx].savedLocalID == nil {
            await saveJob(index: idx)
        }
        guard let i2 = jobs.firstIndex(where: { j in j.id == id }),
              jobs[i2].savedLocalID != nil else { return }
        let assetID = jobs[i2].record.assetLocalID
        do {
            try await MediaLibrary.deleteAssets(localIDs: [assetID])
            if let i3 = jobs.firstIndex(where: { j in j.id == id }) {
                let freed = max(0, jobs[i3].record.inputBytes - jobs[i3].record.outputBytes)
                jobs[i3].record.replacedOriginal = true
                deletedOriginalsCount += 1
                deletedOriginalsBytes += freed
            }
        } catch {
            // 用户在系统确认框点了取消等场景，静默保留原片
        }
        saveContext()
    }

    /// 批量删除已完成任务的原片（系统会再弹一次确认）
    func deleteOriginalsForDoneJobs() async {
        let targets = replaceableJobs
        let ids = targets.map { job in job.record.assetLocalID }
        guard !ids.isEmpty else { return }
        do {
            try await MediaLibrary.deleteAssets(localIDs: ids)
            for job in targets {
                if let idx = jobs.firstIndex(where: { $0.id == job.id }) {
                    let freed = max(0, jobs[idx].record.inputBytes - jobs[idx].record.outputBytes)
                    jobs[idx].record.replacedOriginal = true
                    deletedOriginalsCount += 1
                    deletedOriginalsBytes += freed
                }
            }
        } catch {
            // 用户取消或失败：保留原片
        }
        saveContext()
    }


    // MARK: 取消与收尾

    func cancel(id: UUID) {
        guard let idx = jobs.firstIndex(where: { j in j.id == id }) else { return }
        if jobs[idx].phase == .waiting {
            jobs[idx].record.statusRaw = JobStatus.canceled.rawValue
            jobs[idx].phase = .canceled
        } else {
            jobs[idx].cancelFlag?.cancel()
        }
    }
    func cancelAll() {
        DuckFeedback.medium()
        for i in jobs.indices where jobs[i].phase == .waiting {
            jobs[i].record.statusRaw = JobStatus.canceled.rawValue
            jobs[i].phase = .canceled
        }
        for i in jobs.indices {
            jobs[i].cancelFlag?.cancel()
        }
        activeCancelFlag?.cancel()
    }

    /// 失败任务单项重试（重置为等待并重新入队）
    func retry(id: UUID) {
        guard let idx = jobs.firstIndex(where: { j in j.id == id }) else { return }
        guard jobs[idx].phase == .failed else { return }
        let r = jobs[idx].record
        r.statusRaw = JobStatus.pending.rawValue
        r.errorText = nil
        r.finishedAt = nil
        jobs[idx].phase = .waiting
        jobs[idx].progress = 0
        saveContext()
        startIfNeeded()
    }

    // MARK: 后台保活与完成通知

    static let photoConcurrency = 4

    /// 内存压力 + 设备热状态自适应并发
    static var currentPhotoConcurrency: Int {
        let thermal = ProcessInfo.processInfo.thermalState
        if memoryPressure || thermal == .critical { return 1 }
        if thermal == .serious { return 2 }
        return photoConcurrency
    }

    static var memoryPressure = false {
        didSet {
            guard memoryPressure != oldValue else { return }
            DuckLog.compress.info("内存压力: \(memoryPressure)")
            if memoryPressure {
                // 30 秒无新警告则自动恢复
                DispatchQueue.main.asyncAfter(deadline: .now() + 30) {
                    if QueueManager.memoryPressure {
                        QueueManager.memoryPressure = false
                    }
                }
            }
        }
    }

    private var bgTaskID: UIBackgroundTaskIdentifier = .invalid

    private func beginBackgroundKeepAlive() {
        guard bgTaskID == .invalid else { return }
        bgTaskID = UIApplication.shared.beginBackgroundTask(withName: "duck.compress") { [weak self] in
            self?.endBackgroundKeepAlive()
        }
    }

    private func endBackgroundKeepAlive() {
        guard bgTaskID != .invalid else { return }
        UIApplication.shared.endBackgroundTask(bgTaskID)
        bgTaskID = .invalid
    }

    private func notifyCompletionIfUseful() {
        // 用户主动取消过任务时不发"压缩完成"通知（取消是用户已知的状态，再报"完成"会误导）
        guard !jobs.contains(where: { $0.phase == .canceled }) else { return }
        guard allFinished else { return }
        if UIApplication.shared.applicationState == .active {
            // 前台：触感 + 音效反馈
            DuckFeedback.success()
            return
        }
        let content = UNMutableNotificationContent()
        content.title = "压缩完成 🦆"
        content.body = "本次腾出 \(Fmt.bytes(freedThisSession))，回来看看结果"
        let request = UNNotificationRequest(identifier: UUID().uuidString, content: content, trigger: nil)
        UNUserNotificationCenter.current().add(request)
    }

    func requestNotificationPermissionIfNeeded() {
        UNUserNotificationCenter.current().requestAuthorization(options: [.alert, .sound]) { _, _ in }
    }
    /// 开始新一批压缩：清掉上一轮已完成/失败/跳过任务的展示（运行中的保留继续跑）
    /// 运行中绝对不动 jobs 数组：runJob 捕获的是下标，移除任何元素都会让后面
    /// busy 任务的下标错位（进度/取消/完成状态写到错误任务上）。运行中只重置弹窗标记。
    func beginNewSession() {
        guard !isRunning else {
            deletePromptDismissed = false
            return
        }
        jobs.removeAll { !$0.isBusy }
        deletePromptDismissed = false
        deletedOriginalsCount = 0
        deletedOriginalsBytes = 0
        saveContext()
    }

    func clearFinished() {
        for job in jobs {
            if job.phase == .done && job.savedLocalID == nil, let url = job.outputURL {
                try? FileManager.default.removeItem(at: url)
            }
        }
        // 运行中任务保留（index 保护），其余清掉；到达这里时必然 allFinished，实为清空
        jobs.removeAll { !$0.isBusy }
        activeCancelFlag = nil
        deletePromptDismissed = false
        deletedOriginalsCount = 0
        deletedOriginalsBytes = 0
    }

    deinit {
        // QueueManager 生命周期与 App 一致，观察者随进程销毁；不跨隔离域取属性
    }

    /// 共享视频压缩与两遍目标体积逼近逻辑（相册与文件来源统一走这里）
    private func compressVideoAndHandleResult(
        index: Int,
        inputURL: URL,
        options: CompressionOptions,
        shouldCancel: @escaping @Sendable () -> Bool,
        onProgress: @escaping @Sendable (Double) -> Void
    ) async throws -> Bool {
        let record = jobs[index].record
        let out = try await VideoCompressor.compress(
            inputURL: inputURL,
            options: options,
            shouldCancel: shouldCancel,
            onProgress: onProgress
        )
        // 同照片：省 1% 以上即保留
        let floor = Int64(Double(record.inputBytes) * 0.99)
        if record.inputBytes > 0 && out.bytes >= floor {
            record.statusRaw = JobStatus.skipped.rawValue
            record.finishedAt = Date()
            jobs[index].phase = .skipped
            try? FileManager.default.removeItem(at: out.url)
            saveContext()
            return true
        }
        // 两遍目标体积：目标模式下首遍偏差 >15% 时按实际首遍码率修正二次编码逼近
        var finalOut = out
        if let target = options.targetVideoBytes, target > 0, out.bytes > 0 {
            let deviation = abs(Double(out.bytes - target)) / Double(target)
            if deviation > 0.15 {
                let dur = (try? await AVAsset(url: inputURL).load(.duration))?.seconds
                let effH = VideoCompressor.effectiveMaxHeight(tier: options.tier, cap: options.cap)
                let maxDim = effH == Int.max ? nil : effH
                let baseBitrate = out.usedBitrate ?? options.videoBitrate(durationSeconds: dur)
                let adjustedBitrate = Int64(Double(baseBitrate) * Double(target) / Double(out.bytes))
                let clamped = max(200_000, min(adjustedBitrate, 120_000_000))
                DuckLog.compress.info("两遍编码: 首遍 \(out.bytes) 目标 \(target) 修正码率 \(clamped)")
                let second = try await VideoCompressor.exportCustom(
                    inputURL: inputURL,
                    codec: options.format == .hevc ? .hevc : .h264,
                    maxDim: maxDim,
                    targetVideoBitrate: clamped,
                    includeAudio: options.audio == .keep,
                    fpsCap: options.fps.value,
                    shouldCancel: shouldCancel,
                    onProgress: onProgress
                )
                let secondDeviation = abs(Double(second.bytes - target)) / Double(target)
                if secondDeviation < deviation {
                    try? FileManager.default.removeItem(at: finalOut.url)
                    finalOut = second
                } else {
                    try? FileManager.default.removeItem(at: second.url)
                }
            }
        }
        record.outputBytes = finalOut.bytes
        jobs[index].outputURL = finalOut.url
        jobs[index].outputBytes = finalOut.bytes
        await autoSaveIfEnabled(index: index)
        return false
    }

    /// 照片输出处理：开启自动保存时进入内存批量缓冲，免临时文件落盘并合并 XPC 事务
    private func handlePhotoOutput(
        index: Int,
        outData: Data,
        outputExtension: String,
        creationDate: Date?,
        sourceAsset: PHAsset?,
        sourceFilePathToDelete: String?
    ) async throws {
        guard index < jobs.count else { return }
        let defaults = UserDefaults.standard
        let auto = defaults.object(forKey: SettingsKeys.autoSave) == nil
            ? true
            : defaults.bool(forKey: SettingsKeys.autoSave)
        if !auto {
            CleanupService.ensureDir()
            let outURL = FileManager.duckTemp.appending(path: "out_" + UUID().uuidString + "." + outputExtension)
            try outData.write(to: outURL, options: .atomic)
            jobs[index].outputURL = outURL
            jobs[index].phase = .done
            jobs[index].record.statusRaw = JobStatus.done.rawValue
            return
        }
        jobs[index].phase = .saving
        pendingPhotoSaves.append(
            PendingPhotoSave(
                jobID: jobs[index].id,
                data: outData,
                outputExtension: outputExtension,
                filename: jobs[index].record.filename,
                creationDate: creationDate,
                sourceAsset: sourceAsset,
                sourceFilePathToDelete: sourceFilePathToDelete
            )
        )
        if pendingPhotoSaves.count >= Self.photoSaveBatchSize {
            await flushPendingPhotoSaves()
        }
    }

    /// 刷新缓冲中的照片批量入库（整批失败时自动逐张回退，保证坏图不拖垮好图）
    private func flushPendingPhotoSaves() async {
        guard !pendingPhotoSaves.isEmpty else { return }
        let batch = pendingPhotoSaves
        pendingPhotoSaves.removeAll(keepingCapacity: true)

        let saveItems = batch.map { item in
            MediaLibrary.PhotoSaveItem(
                data: item.data,
                outputExtension: item.outputExtension,
                filename: item.filename,
                creationDate: item.creationDate,
                sourceAsset: item.sourceAsset
            )
        }

        var markBatch: [(id: String, savedPercent: Double)] = []
        do {
            let newIDs = try await MediaLibrary.savePhotoBatch(saveItems)
            for (item, newID) in zip(batch, newIDs) {
                if let mark = finishSavedPhoto(item: item, newID: newID) {
                    markBatch.append(mark)
                }
            }
        } catch {
            // 整批事务失败时逐张回退
            for (item, saveItem) in zip(batch, saveItems) {
                do {
                    let newID = try await MediaLibrary.savePhotoData(saveItem)
                    if let mark = finishSavedPhoto(item: item, newID: newID) {
                        markBatch.append(mark)
                    }
                } catch {
                    markPhotoSaveFailed(item: item, error: error)
                }
            }
        }
        if !markBatch.isEmpty {
            SizeScanCache.markCompressedBatch(markBatch)
        }
        saveContext()
    }

    private func finishSavedPhoto(item: PendingPhotoSave, newID: String) -> (id: String, savedPercent: Double)? {
        guard let idx = jobs.firstIndex(where: { $0.id == item.jobID }) else { return nil }
        let record = jobs[idx].record
        record.outputAssetLocalID = newID
        record.statusRaw = JobStatus.done.rawValue
        record.finishedAt = record.finishedAt ?? Date()
        jobs[idx].savedLocalID = newID
        jobs[idx].outputURL = nil
        jobs[idx].phase = .done
        if let sp = item.sourceFilePathToDelete {
            try? FileManager.default.removeItem(atPath: sp)
        }
        if !record.assetLocalID.isEmpty, record.inputBytes > 0 {
            let saved = Double(record.inputBytes - record.outputBytes) / Double(record.inputBytes)
            if saved > 0 {
                return (id: record.assetLocalID, savedPercent: saved)
            }
        }
        return nil
    }

    private func markPhotoSaveFailed(item: PendingPhotoSave, error: Error) {
        guard let idx = jobs.firstIndex(where: { $0.id == item.jobID }) else { return }
        // 保存失败时落盘临时文件，方便用户在任务页重试保存或分享
        CleanupService.ensureDir()
        let outURL = FileManager.duckTemp.appending(path: "out_" + UUID().uuidString + "." + item.outputExtension)
        if (try? item.data.write(to: outURL, options: .atomic)) != nil {
            jobs[idx].outputURL = outURL
        }
        jobs[idx].record.errorText = "保存失败: " + error.localizedDescription
        jobs[idx].record.statusRaw = JobStatus.failed.rawValue
        jobs[idx].phase = .failed
    }

    // MARK: 文件来源任务（"文件"App 导入）

    private func runFileJob(index: Int) async {
        guard index < jobs.count else { return }
        let record = jobs[index].record
        jobs[index].phase = .preparing
        record.statusRaw = JobStatus.running.rawValue
        saveContext()

        let flag = CancelFlag()
        jobs[index].cancelFlag = flag
        let shouldCancel: @Sendable () -> Bool = { flag.isCanceled }
        let recordID = record.id
        let onProgress: @Sendable (Double) -> Void = { p in
            DispatchQueue.main.async {
                NotificationCenter.default.post(name: .duckJobProgress, object: nil, userInfo: ["id": recordID, "p": p])
            }
        }

        do {
            guard let sourcePath = record.sourceFilePath, !sourcePath.isEmpty,
                  FileManager.default.fileExists(atPath: sourcePath) else {
                throw CompressionError.sourceGone
            }
            let inputURL = URL(fileURLWithPath: sourcePath)
            jobs[index].fileURL = inputURL
            let options = record.options
            // 源文件（duckTemp/imp_*）只在成功后才删：失败时它仍是"重试"唯一的输入，
            // 提前删掉会让重试报"源文件已不存在"

            if record.kind == MediaKind.video {
                jobs[index].phase = .compressing
                let actualInput = FileManager.default.fileSize(at: inputURL)
                guard actualInput > 0 else {
                    throw CompressionError.noData
                }
                record.inputBytes = actualInput
                let skipped = try await compressVideoAndHandleResult(
                    index: index,
                    inputURL: inputURL,
                    options: options,
                    shouldCancel: shouldCancel,
                    onProgress: onProgress
                )
                if skipped {
                    try? FileManager.default.removeItem(at: inputURL)
                    return
                }
            } else {
                jobs[index].phase = .compressing
                jobs[index].progress = 0.5
                let (data, outData) = try await Task.detached(priority: .userInitiated) {
                    let raw = try Data(contentsOf: inputURL)
                    let compressed = try PhotoCompressor.compress(data: raw, options: options)
                    return (raw, compressed)
                }.value
                record.inputBytes = Int64(data.count)
                // 判定：省 1% 以上即保留。原阈值 90%（省 10%）过苛刻——
                // iPhone 原片在 quality 0.7 下常常只省 5%~8%，明明压出了更小的文件
                // 却被判"已是最优"直接丢弃，用户表现为"有空间却压不了"
                let floor = Int64(Double(data.count) * 0.99)
                if data.count > 0 && Int64(outData.count) >= floor {
                    record.statusRaw = JobStatus.skipped.rawValue
                    record.finishedAt = Date()
                    jobs[index].phase = .skipped
                    try? FileManager.default.removeItem(at: inputURL)
                    saveContext()
                    return
                }
                let ext = PhotoCompressor.outputExtension(
                    for: outData,
                    fallback: options.format == OutputFormat.hevc ? "heic" : "jpg"
                )
                let attrs = try? FileManager.default.attributesOfItem(atPath: sourcePath)
                let modDate = attrs?[.modificationDate] as? Date
                record.outputBytes = Int64(outData.count)
                jobs[index].outputBytes = record.outputBytes
                try await handlePhotoOutput(
                    index: index,
                    outData: outData,
                    outputExtension: ext,
                    creationDate: modDate,
                    sourceAsset: nil,
                    sourceFilePathToDelete: sourcePath
                )
            }

            record.finishedAt = record.finishedAt ?? Date()
            DuckLog.compress.info("任务完成: \(record.filename) \(record.inputBytes)->\(record.outputBytes)")
            // 仅在压缩件已成功保存到相册后才删除导入的源文件（失败或未保存时保留，供重试使用）
            if index < jobs.count, jobs[index].phase == .done, jobs[index].savedLocalID != nil {
                try? FileManager.default.removeItem(at: inputURL)
            }
            saveContext()
        } catch is CancellationError {
            // 用户主动取消：落库为 canceled（同 runJob 的取消语义）
            record.statusRaw = JobStatus.canceled.rawValue
            record.errorText = nil
            jobs[index].phase = .canceled
            saveContext()
        } catch {
            record.statusRaw = JobStatus.failed.rawValue
            record.errorText = Fmt.failureDetail(error, kind: record.kind)
            DuckLog.compress.error("任务失败: \(error.localizedDescription)")
            record.finishedAt = Date()
            jobs[index].phase = .failed
            saveContext()
        }
    }

}
// MARK: - 辅助类型

final class CancelFlag: @unchecked Sendable {
    private let lock = NSLock()
    private var value = false

    func cancel() {
        lock.lock()
        value = true
        lock.unlock()
    }

    var isCanceled: Bool {
        lock.lock()
        defer { lock.unlock() }
        return value
    }
}

extension Notification.Name {
    static let duckJobProgress = Notification.Name("duck.duckJobProgress")
}
