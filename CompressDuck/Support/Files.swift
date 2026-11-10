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

    /// 启动时清空上次会话遗留的临时文件
    static func cleanLeftovers() {
        let fm = FileManager.default
        try? fm.removeItem(at: FileManager.duckTemp)
        ensureDir()
    }
}
