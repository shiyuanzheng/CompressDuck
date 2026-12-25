import ActivityKit
import Foundation

/// 压缩队列实时活动（锁屏卡片 + 灵动岛）共享数据模型
struct CompressionActivityAttributes: ActivityAttributes {
    public struct ContentState: Codable, Hashable {
        var progress: Double
        var completedCount: Int
        var totalCount: Int
        var freedBytes: Int64
        var currentFilename: String
        var isFinished: Bool
    }

    var batchLabel: String
}
