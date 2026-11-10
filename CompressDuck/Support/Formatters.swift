import Foundation
import Photos

enum Fmt {
    static func bytes(_ n: Int64) -> String {
        ByteCountFormatter.string(fromByteCount: max(0, n), countStyle: .file)
    }

    static func duration(_ t: TimeInterval) -> String {
        let s = Int(t.rounded())
        if s >= 3600 {
            return String(format: "%d:%02d:%02d", s / 3600, (s % 3600) / 60, s % 60)
        }
        return String(format: "%d:%02d", s / 60, s % 60)
    }

    static func percent(_ v: Double) -> String {
        String(format: "%.0f%%", max(0, min(1, v)) * 100)
    }

    static func dateTime(_ d: Date) -> String {
        let f = DateFormatter()
        f.dateFormat = "MM-dd HH:mm"
        return f.string(from: d)
    }

    static func defaultAssetName(_ asset: PHAsset) -> String {
        let kind = asset.mediaType == .video ? "视频" : "照片"
        guard let d = asset.creationDate else { return kind }
        let f = DateFormatter()
        f.dateFormat = "MMdd-HHmmss"
        return "\(kind) \(f.string(from: d))"
    }
}
