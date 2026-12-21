import AppIntents
import SwiftData
import Photos

/// 快捷指令：把最近的视频批量加入压缩队列
struct CompressRecentVideosIntent: AppIntent {
    static let title: LocalizedStringResource = "压缩最近的视频"
    static let description = IntentDescription("把最近的若干个视频加入压缩鸭的队列，使用当前默认设置")

    @Parameter(title: "数量", default: 10)
    var count: Int

    @MainActor
    func perform() async throws -> some IntentResult & ProvidesDialog {
        let status = await MediaLibrary.requestAccess()
        guard status == .authorized || status == .limited else {
            return .result(dialog: "需要相册权限才能压缩视频")
        }

        let limit = max(1, min(50, count))
        let assets = Array(MediaLibrary.fetchAssets(filter: .video).prefix(limit))
        guard !assets.isEmpty else {
            return .result(dialog: "相册里没有视频")
        }

        let d = UserDefaults.standard
        let tier = QualityTier(rawValue: d.string(forKey: SettingsKeys.defaultTier) ?? "") ?? .medium
        let cap = ResolutionCap(rawValue: d.string(forKey: SettingsKeys.defaultCap) ?? "") ?? .original
        let format = OutputFormat(rawValue: d.string(forKey: SettingsKeys.defaultFormat) ?? "") ?? .hevc
        let audio = AudioOption(rawValue: d.string(forKey: SettingsKeys.defaultAudio) ?? "") ?? .keep
        let fps = FpsCap(rawValue: d.string(forKey: SettingsKeys.defaultFps) ?? "") ?? .original
        let options = CompressionOptions(tier: tier, cap: cap, format: format, audio: audio, fps: fps)

        let container = try ModelContainer(for: CompressionRecord.self)
        let context = ModelContext(container)
        let existing = (try? context.fetch(FetchDescriptor<CompressionRecord>())) ?? []
        let activeIDs = Set(
            existing
                .filter { $0.status == .pending || $0.status == .running }
                .map { $0.assetLocalID }
        )

        var addedRecords: [CompressionRecord] = []
        for asset in assets where !activeIDs.contains(asset.localIdentifier) {
            let size = MediaLibrary.fileSize(of: asset) ?? 0
            let name = MediaLibrary.originalFilename(of: asset) ?? Fmt.defaultAssetName(asset)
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
            return .result(dialog: "最近的视频已在压缩队列中")
        }
        try? context.save()
        let addedIDs = Set(addedRecords.map(\.id))

        await MainActor.run {
            guard let queue = QueueManager.sharedMain, let mainContext = queue.modelContext else { return }
            let allMain = (try? mainContext.fetch(FetchDescriptor<CompressionRecord>())) ?? []
            let recordsToEnqueue = allMain.filter { addedIDs.contains($0.id) }
            if !recordsToEnqueue.isEmpty {
                queue.enqueue(records: recordsToEnqueue)
            }
        }
        return .result(dialog: "嘎！已把 \(addedRecords.count) 个视频加入压缩队列")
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
