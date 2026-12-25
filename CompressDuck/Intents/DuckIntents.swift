import AppIntents
import SwiftData
import Photos

/// 快捷指令：把最近的视频批量加入压缩队列
struct CompressRecentVideosIntent: AppIntent {
    static let title: LocalizedStringResource = "压缩最近的视频"
    static let description = IntentDescription("把最近的若干个视频加入压缩鸭的队列，使用当前默认设置")

    @Parameter(title: "数量", default: 10)
    var count: Int

    @Parameter(title: "最小体积 (MB)", default: 50)
    var minSizeMB: Int

    @Parameter(title: "仅限本机视频", default: true)
    var localOnly: Bool

    @Parameter(title: "跳过已压缩", default: true)
    var skipCompressed: Bool

    @MainActor
    func perform() async throws -> some IntentResult & ProvidesDialog {
        let status = await MediaLibrary.requestAccess()
        guard status == .authorized || status == .limited else {
            return .result(dialog: "需要相册权限才能压缩视频")
        }

        let limit = max(1, min(50, count))
        let minBytes = Int64(max(0, minSizeMB)) * 1_000_000
        let fetchResult = MediaLibrary.sharedFetchResult(filter: .video)
        guard fetchResult.count > 0 else {
            return .result(dialog: "相册里没有视频")
        }
        let marks = skipCompressed ? SizeScanCache.loadMarks() : [:]

        let d = UserDefaults.standard
        let tier = QualityTier(rawValue: d.string(forKey: SettingsKeys.defaultTier) ?? "") ?? .medium
        let cap = ResolutionCap(rawValue: d.string(forKey: SettingsKeys.defaultCap) ?? "") ?? .original
        let format = OutputFormat(rawValue: d.string(forKey: SettingsKeys.defaultFormat) ?? "") ?? .hevc
        let audio = AudioOption(rawValue: d.string(forKey: SettingsKeys.defaultAudio) ?? "") ?? .keep
        let fps = FpsCap(rawValue: d.string(forKey: SettingsKeys.defaultFps) ?? "") ?? .original
        let preserveHDR = d.object(forKey: SettingsKeys.preserveHDR) == nil ? true : d.bool(forKey: SettingsKeys.preserveHDR)
        let options = CompressionOptions(tier: tier, cap: cap, format: format, audio: audio, fps: fps, preserveHDR: preserveHDR)

        // 优先复用主应用已打开的 ModelContext，避免双 ModelContainer 并发写锁竞争
        let fallbackContainer: ModelContainer?
        let context: ModelContext
        if let mainContext = QueueManager.sharedMain?.modelContext {
            fallbackContainer = nil
            context = mainContext
        } else {
            let c = try ModelContainer(for: CompressionRecord.self)
            fallbackContainer = c
            context = ModelContext(c)
        }
        _ = fallbackContainer

        let pendingRaw = JobStatus.pending.rawValue
        let runningRaw = JobStatus.running.rawValue
        let activeDesc = FetchDescriptor<CompressionRecord>(
            predicate: #Predicate<CompressionRecord> {
                $0.statusRaw == pendingRaw || $0.statusRaw == runningRaw
            }
        )
        let activeIDs = Set(((try? context.fetch(activeDesc)) ?? []).map(\.assetLocalID))

        var addedRecords: [CompressionRecord] = []
        var skippedCloud = 0
        var skippedAlready = 0
        var skippedSmall = 0

        for idx in 0..<fetchResult.count {
            if addedRecords.count >= limit { break }
            let asset = fetchResult.object(at: idx)
            if activeIDs.contains(asset.localIdentifier) { continue }
            if skipCompressed && marks[asset.localIdentifier] != nil {
                skippedAlready += 1
                continue
            }
            let info = MediaLibrary.resourceInfo(of: asset)
            if localOnly && !(info?.isLocal ?? true) {
                skippedCloud += 1
                continue
            }
            let size = info?.size ?? 0
            if minBytes > 0 && size > 0 && size < minBytes {
                skippedSmall += 1
                continue
            }
            let name = info?.name ?? Fmt.defaultAssetName(asset)
            let record = CompressionRecord(
                assetLocalID: asset.localIdentifier,
                filename: name,
                kind: .video,
                inputBytes: size,
                options: options
            )
            context.insert(record)
            addedRecords.append(record)
        }

        guard !addedRecords.isEmpty else {
            let notes = [
                skippedAlready > 0 ? "已压缩 \(skippedAlready) 个" : nil,
                skippedCloud > 0 ? "仅 iCloud \(skippedCloud) 个" : nil,
                skippedSmall > 0 ? "小于阈值 \(skippedSmall) 个" : nil
            ].compactMap { $0 }.joined(separator: "，")
            return .result(dialog: notes.isEmpty ? "最近的视频已在压缩队列中" : "没有符合条件的视频（已跳过：\(notes)）")
        }

        try? context.save()
        if let queue = QueueManager.sharedMain {
            queue.enqueue(records: addedRecords)
        }

        let skipNotes = [
            skippedAlready > 0 ? "已压 \(skippedAlready)" : nil,
            skippedCloud > 0 ? "云端 \(skippedCloud)" : nil,
            skippedSmall > 0 ? "过小 \(skippedSmall)" : nil
        ].compactMap { $0 }.joined(separator: " / ")
        if skipNotes.isEmpty {
            return .result(dialog: "嘎！已把 \(addedRecords.count) 个视频加入压缩队列")
        }
        return .result(dialog: "嘎！已加入 \(addedRecords.count) 个视频（已跳过：\(skipNotes)）")
    }
}

/// Siri 短语入口（AppShortcutsProvider 要求 appShortcuts 为 nonisolated 且不可变）
struct CompressDuckShortcuts: AppShortcutsProvider {
    static var appShortcuts: [AppShortcut] {
        AppShortcut(
            intent: CompressRecentVideosIntent(),
            phrases: [
                "用\(.applicationName)压缩最近的视频",
                "在\(.applicationName)里压缩视频"
            ],
            shortTitle: "压缩最近视频",
            systemImageName: "arrow.down.circle"
        )
    }
}
