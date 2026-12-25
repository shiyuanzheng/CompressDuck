import Foundation
import SwiftData

/// 一条压缩任务/历史记录（SwiftData 持久化，支持断点续压）
@Model
final class CompressionRecord {
    var id: UUID
    var createdAt: Date
    var finishedAt: Date?
    var assetLocalID: String
    var filename: String
    var kindRaw: String
    var tierRaw: String
    var capRaw: String
    var formatRaw: String
    var statusRaw: String
    var inputBytes: Int64
    var outputBytes: Int64
    var errorText: String?
    var outputAssetLocalID: String?
    var replacedOriginal: Bool
    var sourceFilePath: String?
    var audioRaw: String?
    var fpsRaw: String?
    var targetBytesRaw: Int64?
    var photoQualityRaw: Double?
    var qualityScore: Int?
    var preserveHDRRaw: Bool?

    init(assetLocalID: String, filename: String, kind: MediaKind, inputBytes: Int64, options: CompressionOptions, sourceFilePath: String? = nil) {
        self.id = UUID()
        self.createdAt = Date()
        self.assetLocalID = assetLocalID
        self.filename = filename
        self.kindRaw = kind.rawValue
        self.inputBytes = inputBytes
        self.tierRaw = options.tier.rawValue
        self.capRaw = options.cap.rawValue
        self.formatRaw = options.format.rawValue
        self.statusRaw = JobStatus.pending.rawValue
        self.outputBytes = 0
        self.replacedOriginal = false
        self.sourceFilePath = sourceFilePath
        self.audioRaw = options.audio.rawValue
        self.fpsRaw = options.fps.rawValue
        self.targetBytesRaw = options.targetVideoBytes
        self.photoQualityRaw = options.photoQualityOverride
        self.preserveHDRRaw = options.preserveHDR
    }

    var kind: MediaKind { MediaKind(rawValue: kindRaw) ?? .photo }
    var tier: QualityTier { QualityTier(rawValue: tierRaw) ?? .medium }
    var cap: ResolutionCap { ResolutionCap(rawValue: capRaw) ?? .original }
    var format: OutputFormat { OutputFormat(rawValue: formatRaw) ?? .hevc }
    var status: JobStatus { JobStatus(rawValue: statusRaw) ?? .pending }
    var options: CompressionOptions {
        CompressionOptions(
            tier: tier,
            cap: cap,
            format: format,
            audio: AudioOption(rawValue: audioRaw ?? "") ?? .keep,
            fps: FpsCap(rawValue: fpsRaw ?? "") ?? .original,
            targetVideoBytes: targetBytesRaw,
            photoQualityOverride: photoQualityRaw,
            preserveHDR: preserveHDRRaw ?? true
        )
    }

    /// 省下的字节数。
    /// skipped/failed/canceled 的 outputBytes 为 0，直接算 inputBytes - 0 会把
    /// "没压成的文件"记成"省下了整个文件"——按状态判定，只有真正压成的才算数。
    var savedBytes: Int64 {
        guard status == .done else { return 0 }
        return max(0, inputBytes - outputBytes)
    }
    var savingsPercent: Double? {
        guard status == .done, inputBytes > 0, outputBytes > 0 else { return nil }
        return Double(savedBytes) / Double(inputBytes)
    }
}

/// 单遍扫描聚合统计：避免首页/历史页在每次 SwiftUI 重绘时反复多次遍历全部记录
struct RecordStats {
    let doneCount: Int
    let totalFreed: Int64
    let totalInput: Int64
    let pendingRecords: [CompressionRecord]
    let pendingDeleteRecords: [CompressionRecord]
    let pendingDeleteBytes: Int64

    var avgSaving: Double? {
        guard totalInput > 0 else { return nil }
        return Double(totalFreed) / Double(totalInput)
    }

    init(records: [CompressionRecord]) {
        var doneCount = 0
        var totalFreed: Int64 = 0
        var totalInput: Int64 = 0
        var pending: [CompressionRecord] = []
        var pendingDelete: [CompressionRecord] = []
        var pendingDeleteBytes: Int64 = 0

        for r in records {
            switch r.status {
            case .done:
                doneCount += 1
                let saved = max(0, r.inputBytes - r.outputBytes)
                totalFreed += saved
                totalInput += r.inputBytes
                if !r.replacedOriginal && r.outputAssetLocalID != nil && !r.assetLocalID.isEmpty {
                    pendingDelete.append(r)
                    pendingDeleteBytes += saved
                }
            case .pending:
                pending.append(r)
            default:
                break
            }
        }

        self.doneCount = doneCount
        self.totalFreed = totalFreed
        self.totalInput = totalInput
        self.pendingRecords = pending
        self.pendingDeleteRecords = pendingDelete
        self.pendingDeleteBytes = pendingDeleteBytes
    }
}
