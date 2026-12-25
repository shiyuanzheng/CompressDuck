import Foundation
import SwiftData
import UIKit

extension FileManager {
    /// 本 App 专用的临时目录（源文件拷贝与压缩输出都放在这里）
    static var duckTemp: URL {
        URL(fileURLWithPath: NSTemporaryDirectory(), isDirectory: true)
            .appending(path: "CompressDuck")
    }

    func fileSize(at url: URL) -> Int64 {
        guard let attrs = try? attributesOfItem(atPath: url.path) else { return 0 }
        return (attrs[.size] as? NSNumber)?.int64Value ?? 0
    }
}

enum CleanupService {
    static func ensureDir() {
        try? FileManager.default.createDirectory(at: FileManager.duckTemp, withIntermediateDirectories: true)
    }

    /// 从 SwiftData 中收集受保护源文件路径并清理过期临时文件
    @MainActor
    static func cleanLeftovers(in context: ModelContext, olderThan age: TimeInterval = 3600) {
        let pendingRaw = JobStatus.pending.rawValue
        let runningRaw = JobStatus.running.rawValue
        let failedRaw = JobStatus.failed.rawValue
        let descriptor = FetchDescriptor<CompressionRecord>(
            predicate: #Predicate<CompressionRecord> {
                $0.statusRaw == pendingRaw || $0.statusRaw == runningRaw || $0.statusRaw == failedRaw
            }
        )
        let activeRecords = (try? context.fetch(descriptor)) ?? []
        let protected = Set(
            activeRecords
                .compactMap(\.sourceFilePath)
                .filter { !$0.isEmpty }
        )
        cleanLeftovers(olderThan: age, excludingPaths: protected)
    }

    /// 清理上次会话遗留的临时文件：仅删超过指定时长且不在保护列表中的旧文件
    static func cleanLeftovers(olderThan age: TimeInterval = 3600, excludingPaths: Set<String> = []) {
        let fm = FileManager.default
        let dir = FileManager.duckTemp
        guard let items = try? fm.contentsOfDirectory(at: dir, includingPropertiesForKeys: [.contentModificationDateKey]) else {
            ensureDir()
            return
        }
        let excluded = Set(excludingPaths.map { URL(fileURLWithPath: $0).standardizedFileURL.path })
        let cutoff = Date().addingTimeInterval(-age)
        for item in items {
            if excluded.contains(item.standardizedFileURL.path) || excludingPaths.contains(item.path) {
                continue
            }
            let modified = (try? item.resourceValues(forKeys: [.contentModificationDateKey]))?.contentModificationDate
            guard let modified, modified < cutoff else { continue }
            try? fm.removeItem(at: item)
        }
        ensureDir()
    }
}

enum AppActions {
    @MainActor
    static func openSystemSettings() {
        guard let url = URL(string: UIApplication.openSettingsURLString) else { return }
        UIApplication.shared.open(url)
    }
}
