import Foundation
import Photos

/// 选择器里勾选的一项素材（相册内 或 从"文件"App 导入）
struct PickedItem: Identifiable {
    let id: String          // 相册: localIdentifier；文件: 临时拷贝的路径
    let kind: MediaKind
    let size: Int64         // 占用字节（未知时为 0）
    let filename: String
    let asset: PHAsset?     // 相册素材；文件导入为 nil
    let fileURL: URL?       // 文件导入的临时拷贝；相册素材为 nil
    var duration: Double? = nil      // 视频时长（秒），用于体积预估
    var isLivePhoto: Bool = false    // 实况照片（压缩后变静态）

    var isFromFiles: Bool { fileURL != nil }
}
