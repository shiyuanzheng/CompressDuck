import Foundation
import Photos

enum Fmt {
    static func bytes(_ n: Int64) -> String {
        if n <= 0 { return "0 KB" }
        return ByteCountFormatter.string(fromByteCount: n, countStyle: .file)
    }

    /// 短格式大小（缩略图角标用）：KB/MB/GB 一位小数以内
    static func bytesShort(_ n: Int64) -> String {
        if n <= 0 { return "0 KB" }
        if n >= 1_000_000_000 {
            let v = Double(n) / 1_000_000_000
            return v >= 10 ? String(format: "%.0f GB", v) : String(format: "%.1f GB", v)
        }
        if n >= 1_000_000 {
            let v = Double(n) / 1_000_000
            return v >= 10 ? String(format: "%.0f MB", v) : String(format: "%.1f MB", v)
        }
        if n >= 1_000 {
            let v = Double(n) / 1_000
            return v >= 10 ? String(format: "%.0f KB", v) : String(format: "%.1f KB", v)
        }
        return "\(n) B"
    }

    static func duration(_ t: TimeInterval) -> String {
        guard t.isFinite, t >= 0 else { return "0:00" }
        let s = Int(t.rounded())
        if s >= 3600 {
            return String(format: "%d:%02d:%02d", s / 3600, (s % 3600) / 60, s % 60)
        }
        return String(format: "%d:%02d", s / 60, s % 60)
    }

    /// 视频时长角标：0:47 / 1:02:33（负值返回空串）
    static func durationShort(_ t: TimeInterval) -> String {
        guard t.isFinite, t >= 0 else { return "" }
        return duration(t)
    }

    static func percent(_ v: Double) -> String {
        String(format: "%.0f%%", max(0, min(1, v)) * 100)
    }

    /// 「已是最优」的用户可读原因：说清产物与原片的实际比例，
    /// 免得只剩一句笼统的"未改动"（分不清是本来就很小，还是压缩策略把码率定高了）
    static func skipReason(inputBytes: Int64, outputBytes: Int64) -> String {
        guard inputBytes > 0, outputBytes > 0 else { return "已保持原样，未改动" }
        let ratio = Double(outputBytes) / Double(inputBytes)
        let pct = Int((abs(1 - ratio) * 100).rounded())
        if ratio >= 1 {
            return pct <= 0 ? "压缩后没比原片小，已保持原样" : "压缩后比原片还大 \(pct)%，已保持原样"
        }
        return pct <= 0 ? "压缩后几乎没变小，已保持原样" : "压缩后只比原片小 \(pct)%，已保持原样"
    }

    static func dateTime(_ d: Date) -> String {
        d.formatted(.dateTime.month().day().hour().minute())
    }

    static func defaultAssetName(_ asset: PHAsset) -> String {
        let kind = asset.mediaType == .video ? "视频" : "照片"
        guard let d = asset.creationDate else { return kind }
        return "\(kind) \(d.formatted(.dateTime.month(.twoDigits).day(.twoDigits).hour().minute().locale(Locale(identifier: "zh_CN"))))"
    }

    /// 失败原因的用户可读描述
    static func failureDetail(_ error: Error, kind: MediaKind) -> String {
        let base = error.localizedDescription
        let ns = error as NSError
        switch ns.domain {
        case NSCocoaErrorDomain where ns.code == 256:
            return "读取源文件失败，文件可能已损坏，建议重新选择"
        case "AVFoundationErrorDomain":
            if ns.code == -11828 {
                return "视频编码格式不受支持，无法压缩"
            }
            if ns.code == -11800 {
                return "压缩过程中发生内部错误，建议重试一次"
            }
        case "PHPhotosErrorDomain":
            return "相册访问出错（错误码 \(ns.code)），请检查照片是否在 iCloud 且可下载"
        default:
            break
        }
        if base.contains("iCloud") || base.contains("network") {
            return "原片在 iCloud 上，下载失败，请检查网络后重试"
        }
        if kind == .video && base.contains("preset") {
            return "当前分辨率上限不受支持，试试改用通用格式或降低分辨率"
        }
        return base
    }
}
