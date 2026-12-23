import Foundation
import AVFoundation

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

    /// 清理上次会话遗留的临时文件
    ///
    /// 注意：不能直接删整个目录——压缩进行中的输出文件、以及"文件"导入任务的源文件
    /// （sourceFilePath 指向 duckTemp/imp_*）都在这里。整体删除会让后台压缩任务
    /// 保存出 0 字节 / 残缺的压缩件，或让恢复的任务找不到源文件。
    /// 改为：只删 1 小时前的旧文件（进行中的文件都是新写的）。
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
            // 拿不到修改时间的保守处理：留着不删
            guard let modified, modified < cutoff else { continue }
            try? fm.removeItem(at: item)
        }
        ensureDir()
    }
}
