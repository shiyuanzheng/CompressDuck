import Foundation
import AVFoundation
import Photos
import SwiftData
import Observation
import UIKit
import UserNotifications
import os

/// 压缩队列：异构并发（视频硬件编码 + 照片多路并发）、可取消 iCloud 下载、智能保存重试、字节上限批量入库、断点续压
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
            phase == .done || phase == .skipped || phase == .failed || phase == .canceled
        }
    }

    private(set) var jobs: [Job] = []
    private(set) var isRunning = false
    var modelContext: ModelContext?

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
    private var pendingPhotoBytes: Int64 = 0
    private static let photoSaveBatchSize = 12
    private static let photoSaveMaxBufferedBytes: Int64 = 32 * 1024 * 1024

    /// 本轮会话中，用户已明确选择"保留原片"，不再重复弹删除提示
    var deletePromptDismissed = false

    /// 本轮会话已移入相册「最近删除」的原片数量与预计可释放体积
    private(set) var deletedOriginalsCount = 0
    private(set) var deletedOriginalsBytes: Int64 = 0

    static var sharedMain: QueueManager?

    var doneCount: Int {
        jobs.filter { $0.phase == .done }.count
    }

    var allFinished: Bool {
        !jobs.isEmpty && jobs.allSatisfy(\.isTerminal)
    }

    var hasPendingWork: Bool {
        isRunning || jobs.contains(where: \.isBusy)
    }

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
        let done = jobs.filter(\.isTerminal)
        let target = done.isEmpty ? jobs : done
        return BatchSummary(
            count: target.count,
            videos: target.filter { $0.record.kind == .video }.count,
            photos: target.filter { $0.record.kind == .photo }.count,
            fromFiles: target.filter { $0.record.sourceFilePath != nil }.count
        )
    }

    var freedThisSession: Int64 {
        jobs.reduce(Int64(0)) { acc, job in
            guard job.phase == .done else { return acc }
            return acc + max(0, job.record.inputBytes - job.record.outputBytes)
        }
    }

    var replaceableJobs: [Job] {
        jobs.filter { job in
            job.phase == .done
                && job.savedLocalID != nil
                && !job.record.assetLocalID.isEmpty
                && !job.record.replacedOriginal
        }
    }

    var saveFailedCount: Int {
        jobs.filter { $0.phase == .failed && $0.outputURL != nil }.count
    }

    var unsavedJobs: [Job] {
        jobs.filter { $0.phase == .done && $0.savedLocalID == nil && $0.outputURL != nil }
    }

    var busyJobIndex: Int? {
        jobs.firstIndex(where: \.isBusy)
    }

    var busyJobsCount: Int {
        jobs.filter(\.isBusy).count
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
        saveContext()
        startIfNeeded()
    }

    /// 启动时把上次没压完的任务重新排队（使用谓词仅查 pending/running，避免全表扫描）
    func resumePendingIfEnabled() {
        let defaults = UserDefaults.standard
        let enabled = defaults.object(forKey: SettingsKeys.autoResume) == nil
            ? true
            : defaults.bool(forKey: SettingsKeys.autoResume)
        guard enabled, let ctx = modelContext else { return }
        let pendingRaw = JobStatus.pending.rawValue
        let runningRaw = JobStatus.running.rawValue
        let descriptor = FetchDescriptor<CompressionRecord>(
            predicate: #Predicate<CompressionRecord> {
                $0.statusRaw == pendingRaw || $0.statusRaw == runningRaw
            }
        )
        let pending = (try? ctx.fetch(descriptor)) ?? []
        guard !pending.isEmpty else { return }
        enqueue(records: pending)
    }

    private func startIfNeeded() {
        if isRunning { return }
        guard jobs.contains(where: { $0.phase == .waiting }) else { return }
        isRunning = true
        Task { await processQueue() }
    }

    private func processQueue() async {
        isRunning = true
        beginBackgroundKeepAlive()
        LiveActivityManager.shared.startIfPossible(
            batchLabel: batchSummary?.countLabel ?? "\(jobs.count) 个文件",
            totalCount: jobs.count,
            currentFilename: jobs.first(where: { $0.phase == .waiting })?.record.filename ?? "准备中"
        )
        defer {
            endBackgroundKeepAlive()
            if jobs.contains(where: { $0.phase == .canceled }) {
                LiveActivityManager.shared.cancel()
            } else {
                LiveActivityManager.shared.finish(
                    completedCount: doneCount,
                    totalCount: jobs.count,
                    freedBytes: freedThisSession
                )
            }
            notifyCompletionIfUseful()
        }
        await withTaskGroup(of: MediaKind?.self) { group in
            var activeVideos = 0
            var activePhotos = 0
            while true {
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
                if shouldFlushPhotoSaves {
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

    private var shouldFlushPhotoSaves: Bool {
        !pendingPhotoSaves.isEmpty && (
            pendingPhotoSaves.count >= Self.photoSaveBatchSize
            || pendingPhotoBytes >= Self.photoSaveMaxBufferedBytes
            || QueueManager.memoryPressure
        )
    }

    // MARK: 单个任务执行（含瞬时错误自动重试一次）

    private func runJob(index: Int) async {
        do {
            try await runJobOnce(index: index)
        } catch is CancellationError {
            guard index < jobs.count else { return }
            jobs[index].record.statusRaw = JobStatus.canceled.rawValue
            jobs[index].record.errorText = nil
            jobs[index].phase = .canceled
            saveContext()
        } catch {
            guard index < jobs.count else { return }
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
        return ns.domain == "PHPhotosErrorDomain" || ns.domain == NSURLErrorDomain
    }

    private func makeProgressHandler(for recordID: UUID) -> @Sendable (Double) -> Void {
        { [weak self] p in
            Task { @MainActor [weak self] in
                self?.setProgress(recordID: recordID, p)
            }
        }
    }

    private func runJobOnce(index: Int) async throws {
        guard index < jobs.count else { return }
        let record = jobs[index].record
        jobs[index].phase = .preparing
        record.statusRaw = JobStatus.running.rawValue
        saveContext()

        let flag = CancelFlag()
        jobs[index].cancelFlag = flag
        let shouldCancel: @Sendable () -> Bool = { flag.isCanceled }
        let onProgress = makeProgressHandler(for: record.id)
        let options = record.options

        if let sourcePath = record.sourceFilePath, !sourcePath.isEmpty {
            try await runFileJobBody(
                index: index,
                sourcePath: sourcePath,
                options: options,
                shouldCancel: shouldCancel,
                onProgress: onProgress
            )
            return
        }

        guard let asset = MediaLibrary.lookupAsset(id: record.assetLocalID) else {
            throw CompressionError.assetGone
        }
        jobs[index].asset = asset

        if record.kind == .video {
            jobs[index].phase = .downloading
            let resolved = try await MediaLibrary.resolveVideo(asset: asset, cancelFlag: flag)
            defer {
                if resolved.needsCleanup {
                    try? FileManager.default.removeItem(at: resolved.url)
                }
            }
            let actualInput = FileManager.default.fileSize(at: resolved.url)
            record.inputBytes = actualInput > 0 ? actualInput : (MediaLibrary.fileSize(of: asset) ?? 0)
            jobs[index].phase = .compressing
            let skipped = try await compressVideoAndHandleResult(
                index: index,
                inputURL: resolved.url,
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
            let data = try await MediaLibrary.photoData(asset: asset, cancelFlag: flag)
            if flag.isCanceled { throw CancellationError() }
            let skipped = try await compressPhotoAndHandleResult(
                index: index,
                data: data,
                options: options,
                creationDate: asset.creationDate,
                sourceAsset: asset,
                sourceFilePathToDelete: nil
            )
            if skipped { return }
        }

        record.finishedAt = record.finishedAt ?? Date()
        DuckLog.compress.info("任务完成: \(record.filename) \(record.inputBytes)->\(record.outputBytes)")
        saveContext()
    }

    private func runFileJobBody(
        index: Int,
        sourcePath: String,
        options: CompressionOptions,
        shouldCancel: @escaping @Sendable () -> Bool,
        onProgress: @escaping @Sendable (Double) -> Void
    ) async throws {
        guard FileManager.default.fileExists(atPath: sourcePath) else {
            throw CompressionError.sourceGone
        }
        let record = jobs[index].record
        let inputURL = URL(fileURLWithPath: sourcePath)
        jobs[index].fileURL = inputURL

        if record.kind == .video {
            jobs[index].phase = .compressing
            let actualInput = FileManager.default.fileSize(at: inputURL)
            guard actualInput > 0 else { throw CompressionError.noData }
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
            jobs[index].progress = 0.25
            let rawData = try await Task.detached(priority: .userInitiated) {
                try Data(contentsOf: inputURL)
            }.value
            if shouldCancel() { throw CancellationError() }
            let attrs = try? FileManager.default.attributesOfItem(atPath: sourcePath)
            let modDate = attrs?[.modificationDate] as? Date
            let skipped = try await compressPhotoAndHandleResult(
                index: index,
                data: rawData,
                options: options,
                creationDate: modDate,
                sourceAsset: nil,
                sourceFilePathToDelete: sourcePath
            )
            if skipped {
                try? FileManager.default.removeItem(at: inputURL)
                return
            }
        }

        record.finishedAt = record.finishedAt ?? Date()
        DuckLog.compress.info("任务完成: \(record.filename) \(record.inputBytes)->\(record.outputBytes)")
        if index < jobs.count, jobs[index].phase == .done, jobs[index].savedLocalID != nil {
            try? FileManager.default.removeItem(at: inputURL)
        }
        saveContext()
    }

    private func setProgress(recordID: UUID, _ p: Double) {
        guard let idx = jobs.firstIndex(where: { $0.id == recordID }) else { return }
        jobs[idx].progress = p
        if jobs[idx].phase == .preparing || jobs[idx].phase == .downloading {
            jobs[idx].phase = .compressing
        }
        LiveActivityManager.shared.update(
            progress: overallProgress,
            completedCount: doneCount,
            totalCount: jobs.count,
            freedBytes: freedThisSession,
            currentFilename: jobs[idx].record.filename
        )
    }

    private func saveContext() {
        try? modelContext?.save()
    }

    // MARK: 共享照片/视频压缩结果处理

    private func compressPhotoAndHandleResult(
        index: Int,
        data: Data,
        options: CompressionOptions,
        creationDate: Date?,
        sourceAsset: PHAsset?,
        sourceFilePathToDelete: String?
    ) async throws -> Bool {
        let record = jobs[index].record
        record.inputBytes = Int64(data.count)
        jobs[index].phase = .compressing
        jobs[index].progress = 0.5
        let computeScore = !QueueManager.memoryPressure
            && sourceAsset != nil
            && jobs.filter({ $0.record.kind == .photo }).count <= 10
            && data.count <= 25_000_000
        let (outData, qScore) = try await Task.detached(priority: .userInitiated) {
            let compressed = try PhotoCompressor.compress(data: data, options: options)
            let score = computeScore ? QualityScore.score(original: data, compressed: compressed) : nil
            return (compressed, score)
        }.value

        let floor = CompressionOptions.skipFloor(inputBytes: Int64(data.count))
        if data.count > 0 && Int64(outData.count) >= floor {
            record.statusRaw = JobStatus.skipped.rawValue
            record.errorText = Fmt.skipReason(inputBytes: Int64(data.count), outputBytes: Int64(outData.count))
            record.finishedAt = Date()
            jobs[index].phase = .skipped
            saveContext()
            return true
        }

        let ext = PhotoCompressor.outputExtension(
            for: outData,
            fallback: options.format == .hevc ? "heic" : "jpg"
        )
        record.outputBytes = Int64(outData.count)
        record.qualityScore = qScore
        jobs[index].outputBytes = record.outputBytes
        try await handlePhotoOutput(
            index: index,
            outData: outData,
            outputExtension: ext,
            creationDate: creationDate,
            sourceAsset: sourceAsset,
            sourceFilePathToDelete: sourceFilePathToDelete
        )
        return false
    }

    private func compressVideoAndHandleResult(
        index: Int,
        inputURL: URL,
        options: CompressionOptions,
        shouldCancel: @escaping @Sendable () -> Bool,
        onProgress: @escaping @Sendable (Double) -> Void
    ) async throws -> Bool {
        let record = jobs[index].record
        var out = try await VideoCompressor.compress(
            inputURL: inputURL,
            options: options,
            shouldCancel: shouldCancel,
            onProgress: onProgress
        )

        // 目标体积模式：用户指定了目标大小时，按目标逼近（两遍编码）。
        // 只有目标本身比原片小才值得追，目标不比原片小就保持原样，不做无用的二次编码。
        if let target = options.targetVideoBytes, target > 0, out.bytes > 0, target < record.inputBytes {
            let deviation = abs(Double(out.bytes - target)) / Double(target)
            if deviation > 0.15 {
                let dur = out.durationSeconds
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
                    preserveHDR: options.preserveHDR,
                    shouldCancel: shouldCancel,
                    onProgress: onProgress
                )
                let secondDeviation = abs(Double(second.bytes - target)) / Double(target)
                if secondDeviation < deviation {
                    try? FileManager.default.removeItem(at: out.url)
                    out = second
                } else {
                    try? FileManager.default.removeItem(at: second.url)
                }
            }
        }

        // 未指定目标体积时，产物必须比原文件小。首遍压不小（目标码率模型偏差、
        // 源本身高效等）就按实际视频码率下调到 85% 再压一次——
        // 这条兜底只在"原本会白跑一趟"的场景触发，正常路径不增加耗时。
        let floor = CompressionOptions.skipFloor(inputBytes: record.inputBytes)
        if options.targetVideoBytes == nil, record.inputBytes > 0, out.bytes >= floor {
            do {
                let retry = try await retryVideoSmaller(
                    index: index,
                    inputURL: inputURL,
                    options: options,
                    previous: out,
                    shouldCancel: shouldCancel,
                    onProgress: onProgress
                )
                if let retry {
                    if retry.bytes < floor {
                        try? FileManager.default.removeItem(at: out.url)
                        out = retry
                    } else {
                        try? FileManager.default.removeItem(at: retry.url)
                    }
                }
            } catch {
                // 取消或致命错误：首遍产物不能留在临时目录
                try? FileManager.default.removeItem(at: out.url)
                throw error
            }
        }

        if record.inputBytes > 0 && out.bytes >= floor {
            record.statusRaw = JobStatus.skipped.rawValue
            if let target = options.targetVideoBytes, target >= record.inputBytes {
                record.errorText = "目标体积比原片还大，已保持原样"
            } else {
                record.errorText = Fmt.skipReason(inputBytes: record.inputBytes, outputBytes: out.bytes)
            }
            record.finishedAt = Date()
            jobs[index].phase = .skipped
            try? FileManager.default.removeItem(at: out.url)
            saveContext()
            return true
        }

        record.outputBytes = out.bytes
        jobs[index].outputURL = out.url
        jobs[index].outputBytes = out.bytes
        await autoSaveIfEnabled(index: index)
        return false
    }

    /// 兜底重压：首遍产物不比原文件小时，按"原片总码率减去音频"再打 85% 编码一次。
    ///
    /// 音频预算取"可测估算"与"首遍实测反推"的较大值：音频按原样透传，
    /// 少算了音频就会把它挤进视频预算，产物依旧压不小（ALAC 无损音轨常有
    /// 700~1100 kbps，估不到时按 0 算就正好踩这个坑）。首遍产物字节是实测值，
    /// 减去首遍实际用的视频码率即得音频真实占用，不依赖任何猜测。
    /// 取消与致命错误照常抛出，其余失败按"压不下去"处理。
    private func retryVideoSmaller(
        index: Int,
        inputURL: URL,
        options: CompressionOptions,
        previous: VideoCompressor.Output,
        shouldCancel: @escaping @Sendable () -> Bool,
        onProgress: @escaping @Sendable (Double) -> Void
    ) async throws -> VideoCompressor.Output? {
        let record = jobs[index].record
        guard record.inputBytes > 200_000, previous.bytes > 0 else { return nil }
        let duration = previous.durationSeconds ?? 0
        guard duration.isFinite, duration > 0 else { return nil }
        let source = await VideoCompressor.inspectSource(ofFileAt: inputURL)
        let totalBps = Double(record.inputBytes) * 8.0 / duration
        let measuredAudio = previous.usedBitrate.map { max(0, Double(previous.bytes) * 8.0 / duration - Double($0)) } ?? 0
        let audioBudget = min(max(source.audioBitrate, measuredAudio), totalBps * 0.9)
        let videoRate = max(0, totalBps - audioBudget)
        // 下限同样不得高过源视频码率：低码率源若被钳到 120kbps，
        // 兜底这一遍依旧压不小，两遍都白跑（与首遍共用同一套钳位逻辑）
        let clamped = VideoCompressor.clampedVideoBitrate(
            videoRate * 0.85,
            sourceVideoBitrate: videoRate > 0 ? videoRate : nil,
            floor: 120_000
        )
        // 与首遍保持同一套帧率提示，第二次编码才和第一次可比
        let expectedFps = VideoCompressor.expectedFrameRate(fpsCap: options.fps.value, sourceFps: source.frameRate)
        DuckLog.compress.info("兜底重压: 首遍 \(previous.bytes) 原片 \(record.inputBytes) 音频预算 \(Int(audioBudget)) 修正码率 \(clamped)")
        let effH = VideoCompressor.effectiveMaxHeight(tier: options.tier, cap: options.cap)
        let maxDim = effH == Int.max ? nil : effH
        do {
            return try await VideoCompressor.exportCustom(
                inputURL: inputURL,
                codec: options.format == .hevc ? .hevc : .h264,
                maxDim: maxDim,
                targetVideoBitrate: clamped,
                includeAudio: options.audio == .keep,
                fpsCap: options.fps.value,
                expectedFps: expectedFps,
                preserveHDR: options.preserveHDR,
                shouldCancel: shouldCancel,
                onProgress: onProgress
            )
        } catch is CancellationError {
            throw CancellationError()
        } catch {
            DuckLog.compress.info("兜底重压失败: \(error.localizedDescription)")
            return nil
        }
    }

    // MARK: 保存 / 替换 / 删除

    private func autoSaveIfEnabled(index: Int) async {
        guard index < jobs.count, jobs[index].outputURL != nil else { return }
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
        guard index < jobs.count, let url = jobs[index].outputURL else { return }
        let record = jobs[index].record
        let creationDate = jobs[index].asset?.creationDate
            ?? record.sourceFilePath.flatMap { path -> Date? in
                let attrs = try? FileManager.default.attributesOfItem(atPath: path)
                return attrs?[.modificationDate] as? Date
            }
        jobs[index].phase = .saving
        do {
            let fileSize = FileManager.default.fileSize(at: url)
            guard fileSize > 0 else { throw CompressionError.encodeFailed }
            let newID = try await MediaLibrary.saveFile(
                kind: record.kind,
                fileURL: url,
                filename: record.filename,
                creationDate: creationDate,
                sourceAsset: jobs[index].asset
            )
            jobs[index].record.outputAssetLocalID = newID
            jobs[index].savedLocalID = newID
            try? FileManager.default.removeItem(at: url)
            jobs[index].outputURL = nil
            jobs[index].phase = .done
            jobs[index].record.statusRaw = JobStatus.done.rawValue
            jobs[index].record.errorText = nil
            if let sp = record.sourceFilePath, !sp.isEmpty {
                try? FileManager.default.removeItem(atPath: sp)
            }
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
        guard let idx = jobs.firstIndex(where: { $0.id == id }) else { return }
        await saveJob(index: idx)
    }

    func saveAllUnsaved() async {
        let ids = unsavedJobs.map(\.id)
        for id in ids {
            await saveJob(id: id)
        }
    }

    func replaceOriginal(id: UUID) async {
        guard let idx = jobs.firstIndex(where: { $0.id == id }) else { return }
        if jobs[idx].savedLocalID == nil {
            await saveJob(index: idx)
        }
        guard let i2 = jobs.firstIndex(where: { $0.id == id }),
              jobs[i2].savedLocalID != nil else { return }
        let assetID = jobs[i2].record.assetLocalID
        do {
            try await MediaLibrary.deleteAssets(localIDs: [assetID])
            if let i3 = jobs.firstIndex(where: { $0.id == id }) {
                let freed = max(0, jobs[i3].record.inputBytes - jobs[i3].record.outputBytes)
                jobs[i3].record.replacedOriginal = true
                deletedOriginalsCount += 1
                deletedOriginalsBytes += freed
            }
        } catch {
            // 用户取消系统确认框：保留原片
        }
        saveContext()
    }

    func deleteOriginalsForDoneJobs() async {
        let targets = replaceableJobs
        let ids = targets.map(\.record.assetLocalID)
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
        pendingPhotoBytes += Int64(outData.count)
        if shouldFlushPhotoSaves {
            await flushPendingPhotoSaves()
        }
    }

    private func flushPendingPhotoSaves() async {
        guard !pendingPhotoSaves.isEmpty else { return }
        let batch = pendingPhotoSaves
        pendingPhotoSaves.removeAll(keepingCapacity: true)
        pendingPhotoBytes = 0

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
        CleanupService.ensureDir()
        let outURL = FileManager.duckTemp.appending(path: "out_" + UUID().uuidString + "." + item.outputExtension)
        if (try? item.data.write(to: outURL, options: .atomic)) != nil {
            jobs[idx].outputURL = outURL
        }
        jobs[idx].record.errorText = "保存失败: " + error.localizedDescription
        jobs[idx].record.statusRaw = JobStatus.failed.rawValue
        jobs[idx].phase = .failed
    }

    // MARK: 取消、智能重试与收尾

    func cancel(id: UUID) {
        guard let idx = jobs.firstIndex(where: { $0.id == id }) else { return }
        if jobs[idx].phase == .waiting {
            jobs[idx].record.statusRaw = JobStatus.canceled.rawValue
            jobs[idx].phase = .canceled
            saveContext()
        } else {
            jobs[idx].cancelFlag?.cancel()
        }
    }

    func cancelAll() {
        DuckFeedback.medium()
        var mutated = false
        for i in jobs.indices where jobs[i].phase == .waiting {
            jobs[i].record.statusRaw = JobStatus.canceled.rawValue
            jobs[i].phase = .canceled
            mutated = true
        }
        for i in jobs.indices {
            jobs[i].cancelFlag?.cancel()
        }
        if mutated {
            saveContext()
        }
    }

    /// 智能重试：若压缩产物仍在（仅保存失败），直接重试保存免重新编码；否则重新入队压缩
    func retry(id: UUID) {
        guard let idx = jobs.firstIndex(where: { $0.id == id }) else { return }
        guard jobs[idx].phase == .failed else { return }
        if let existingURL = jobs[idx].outputURL, FileManager.default.fileSize(at: existingURL) > 0 {
            jobs[idx].record.errorText = nil
            Task { await saveJob(index: idx) }
            return
        }
        let r = jobs[idx].record
        r.statusRaw = JobStatus.pending.rawValue
        r.errorText = nil
        r.finishedAt = nil
        jobs[idx].phase = .waiting
        jobs[idx].progress = 0
        jobs[idx].retryAttempt = 0
        saveContext()
        startIfNeeded()
    }

    // MARK: 后台保活与完成通知

    static let photoConcurrency = 4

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
        guard !jobs.contains(where: { $0.phase == .canceled }) else { return }
        guard allFinished else { return }
        if UIApplication.shared.applicationState == .active {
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
        jobs.removeAll { !$0.isBusy }
        deletePromptDismissed = false
        deletedOriginalsCount = 0
        deletedOriginalsBytes = 0
    }
}
