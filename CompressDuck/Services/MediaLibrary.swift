import Foundation
import UIKit
import Photos
import AVFoundation
import ImageIO
import UniformTypeIdentifiers

/// 相册与文件：权限、素材获取、缩略图、源文件读取、保存删除、文件导入
enum MediaLibrary {
    static let imageManager = PHCachingImageManager()

    // MARK: 权限

    static var authStatus: PHAuthorizationStatus {
        PHPhotoLibrary.authorizationStatus(for: .readWrite)
    }

    static func requestAccess() async -> PHAuthorizationStatus {
        await withCheckedContinuation { cont in
            PHPhotoLibrary.requestAuthorization(for: .readWrite) { status in
                cont.resume(returning: status)
            }
        }
    }

    // MARK: 素材

    /// 持久化的素材快照：localIdentifier + creationDate + mediaType
    /// （打开图库"先空白再加载"的根因：打开页面才同步枚举 2.9 万 PHAsset 耗时数百 ms+，
    ///  而相册快照本身变化极少——冷启动后台预热 + 持久化后打开即用）
    struct AssetSnapshotEntry: Codable {
        var id: String
        var date: Date
        var isVideo: Bool
    }

    private static let snapshotURL: URL = {
        let dir = FileManager.default.urls(for: .applicationSupportDirectory, in: .userDomainMask)[0]
        try? FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        return dir.appendingPathComponent("duck_asset_snapshot.json")
    }()

    /// 同步读取持久化快照（毫秒级），供页面打开立即渲染
    static func loadAssetSnapshot(filter: MediaKind?) -> [PHAsset] {
        guard let data = try? Data(contentsOf: snapshotURL),
              let entries = try? JSONDecoder().decode([AssetSnapshotEntry].self, from: data),
              !entries.isEmpty else {
            return []
        }
        // 批量查询（一次 PHFetch），禁止逐 id 查 2.9 万次
        let ids = entries.map { $0.id }
        let fetched = PHAsset.fetchAssets(withLocalIdentifiers: ids, options: nil)
        var byID: [String: PHAsset] = [:]
        fetched.enumerateObjects { asset, _, _ in
            byID[asset.localIdentifier] = asset
        }
        var assets: [PHAsset] = []
        for e in entries {
            guard let a = byID[e.id] else { continue }  // 保持快照顺序
            if filter == .video && a.mediaType != .video { continue }
            if filter == .photo && a.mediaType != .image { continue }
            assets.append(a)
        }
        return assets
    }

    /// 后台全量刷新快照并持久化（冷启动预热时调用）
    static func refreshAssetSnapshot() {
        let all = fetchAssetsSync()
        let entries = all.map { a in
            AssetSnapshotEntry(id: a.localIdentifier, date: a.creationDate ?? .distantPast, isVideo: a.mediaType == .video)
        }
        if let data = try? JSONEncoder().encode(entries) {
            try? data.write(to: snapshotURL, options: .atomic)
        }
    }

    private static func fetchAssetsSync() -> [PHAsset] {
        let opts = PHFetchOptions()
        opts.sortDescriptors = [NSSortDescriptor(key: "creationDate", ascending: false)]
        opts.wantsIncrementalChangeDetails = false
        var assets: [PHAsset] = []
        let fetchResult = PHAsset.fetchAssets(with: opts)
        fetchResult.enumerateObjects { asset, _, _ in
            assets.append(asset)
        }
        return assets
    }

    static func fetchAssets(filter: MediaKind?) -> [PHAsset] {
        let opts = PHFetchOptions()
        opts.sortDescriptors = [NSSortDescriptor(key: "creationDate", ascending: false)]
        opts.wantsIncrementalChangeDetails = false
        let mediaTypes: [PHAssetMediaType] = {
            if filter == MediaKind.video {
                return [PHAssetMediaType.video]
            }
            if filter == MediaKind.photo {
                return [PHAssetMediaType.image]
            }
            return [PHAssetMediaType.video, PHAssetMediaType.image]
        }()
        var assets: [PHAsset] = []
        for mediaType in mediaTypes {
            let fetchResult = PHAsset.fetchAssets(with: mediaType, options: opts)
            fetchResult.enumerateObjects { asset, _, _ in
                assets.append(asset)
            }
        }
        return assets.sorted { a, b in
            (a.creationDate ?? .distantPast) > (b.creationDate ?? .distantPast)
        }
    }

    static func fileSize(of asset: PHAsset) -> Int64? {
        resourceInfo(of: asset)?.size
    }

    /// 一次 assetResources 调用同时取回大小与文件名（扫描场景避免双倍 KVC 调用）
    static func resourceInfo(of asset: PHAsset) -> (size: Int64, name: String?)? {
        let resources = PHAssetResource.assetResources(for: asset)
        let preferred: [PHAssetResourceType] = asset.mediaType == .video
            ? [.video, .fullSizeVideo]
            : [.photo, .fullSizePhoto]
        var fallbackSize: Int64?
        var fallbackName: String?
        for r in resources {
            if preferred.contains(r.type) {
                let size = (r.value(forKey: "fileSize") as? NSNumber)?.int64Value
                let name = r.originalFilename
                if let size { return (size, name) }
                if fallbackSize == nil { fallbackSize = size; fallbackName = name }
            } else if fallbackSize == nil {
                fallbackSize = (r.value(forKey: "fileSize") as? NSNumber)?.int64Value
                fallbackName = r.originalFilename
            }
        }
        if let size = fallbackSize { return (size, fallbackName) }
        return nil
    }

    static func originalFilename(of asset: PHAsset) -> String? {
        PHAssetResource.assetResources(for: asset).first?.originalFilename
    }

    /// 判断主资源是否已在本机（区分“本机占用”与“iCloud 云端占位”）
    static func isLocallyAvailable(of asset: PHAsset) -> Bool {
        let resources = PHAssetResource.assetResources(for: asset)
        let preferred: [PHAssetResourceType] = asset.mediaType == .video
            ? [.video, .fullSizeVideo]
            : [.photo, .fullSizePhoto]
        let target = resources.first { preferred.contains($0.type) } ?? resources.first
        guard let target else { return true }
        return (target.value(forKey: "locallyAvailable") as? NSNumber)?.boolValue ?? true
    }

    /// 识别录屏视频（PhotoKit 无公开录屏 subtype，通过系统默认命名规则识别）
    static func isScreenRecording(asset: PHAsset, filename: String) -> Bool {
        guard asset.mediaType == .video else { return false }
        let lower = filename.lowercased()
        return lower.hasPrefix("rpreplay")
            || lower.contains("screenrecording")
            || lower.contains("screen_recording")
            || lower.contains("录屏")
    }

    /// 识别 4K 及以上分辨率视频
    static func is4KVideo(asset: PHAsset) -> Bool {
        guard asset.mediaType == .video else { return false }
        let maxSide = max(asset.pixelWidth, asset.pixelHeight)
        let minSide = min(asset.pixelWidth, asset.pixelHeight)
        return maxSide >= 3840 || minSide >= 2160
    }

    static func lookupAsset(id: String) -> PHAsset? {
        PHAsset.fetchAssets(withLocalIdentifiers: [id], options: nil).firstObject
    }

    // MARK: 共享 fetchResult（app 级缓存）
    /// sheet 每次打开都重建 fetchResult ≈ 数秒——这是"第二次进入还要加载几秒"的根因。
    /// PHFetchResult 本身由 PhotoKit 共享缓存支撑且自动跟随相册变化，持有成本极低。
    private static var cachedFetchResult: PHFetchResult<PHAsset>?
    private static var cachedFetchFilter: MediaKind?

    static func sharedFetchResult(filter: MediaKind?) -> PHFetchResult<PHAsset> {
        if let c = cachedFetchResult, cachedFetchFilter == filter { return c }
        let opts = PHFetchOptions()
        opts.sortDescriptors = [NSSortDescriptor(key: "creationDate", ascending: false)]
        opts.wantsIncrementalChangeDetails = false
        let result: PHFetchResult<PHAsset>
        switch filter {
        case .video: result = PHAsset.fetchAssets(with: .video, options: opts)
        case .photo: result = PHAsset.fetchAssets(with: .image, options: opts)
        case nil: result = PHAsset.fetchAssets(with: opts)
        }
        cachedFetchResult = result
        cachedFetchFilter = filter
        return result
    }

    // MARK: 缩略图

    
    static func thumbnail(asset: PHAsset, pixelSize: CGSize, completion: @escaping (UIImage?) -> Void) -> PHImageRequestID {
        let opts = PHImageRequestOptions()
        // opportunistic：先秒出快速降质版再补高清（highQualityFormat 每格都要等完整解码，
        // 120 个可见格子就是"第二次进入还要加载几秒"的感知来源）
        opts.deliveryMode = .opportunistic
        opts.resizeMode = .fast
        opts.isSynchronous = false
        opts.isNetworkAccessAllowed = false
        return imageManager.requestImage(
            for: asset,
            targetSize: pixelSize,
            contentMode: .aspectFill,
            options: opts
        ) { image, info in
            completion(image)
        }
    }

    static func cancelThumbnail(_ id: PHImageRequestID) {
        imageManager.cancelImageRequest(id)
    }

    // MARK: 源文件读取

    static func copyVideoToFile(asset: PHAsset) async throws -> URL {
        let resources = PHAssetResource.assetResources(for: asset)
        let resource = resources.first { r in r.type == .video }
            ?? resources.first { r in r.type == .fullSizeVideo }
            ?? resources.first
        guard let resource else { throw CompressionError.noData }
        CleanupService.ensureDir()
        let name = "in_" + UUID().uuidString + ".mov"
        let url = FileManager.duckTemp.appending(path: name)
        let options = PHAssetResourceRequestOptions()
        options.isNetworkAccessAllowed = true
        return try await withCheckedThrowingContinuation { cont in
            PHAssetResourceManager.default().writeData(
                for: resource,
                toFile: url,
                options: options
            ) { error in
                if let error {
                    try? FileManager.default.removeItem(at: url)
                    cont.resume(throwing: error)
                } else {
                    cont.resume(returning: url)
                }
            }
        }
    }

    static func photoData(asset: PHAsset) async throws -> Data {
        let resources = PHAssetResource.assetResources(for: asset)
        let resource = resources.first { r in r.type == .fullSizePhoto }
            ?? resources.first { r in r.type == .photo }
            ?? resources.first
        guard let resource else { throw CompressionError.noData }
        let options = PHAssetResourceRequestOptions()
        options.isNetworkAccessAllowed = true
        return try await withCheckedThrowingContinuation { cont in
            var buffer = Data()
            PHAssetResourceManager.default().requestData(
                for: resource,
                options: options,
                dataReceivedHandler: { chunk in buffer.append(chunk) },
                completionHandler: { err in
                    if let err {
                        cont.resume(throwing: err)
                    } else if !buffer.isEmpty {
                        cont.resume(returning: buffer)
                    } else {
                        cont.resume(throwing: CompressionError.noData)
                    }
                }
            )
        }
    }

    // MARK: 保存与删除

    static func saveFile(
        kind: MediaKind,
        fileURL: URL,
        filename: String,
        creationDate: Date?,
        sourceAsset: PHAsset? = nil
    ) async throws -> String {
        CleanupService.ensureDir()
        // 预先查出原片所属的用户相簿（避免在 performChanges 事务块内发起 fetch）
        var userAlbums: [PHAssetCollection] = []
        if let sourceAsset {
            let collections = PHAssetCollection.fetchAssetCollectionsContaining(sourceAsset, with: .album, options: nil)
            collections.enumerateObjects { collection, _, _ in
                if collection.canPerform(.addContent) {
                    userAlbums.append(collection)
                }
            }
        }
        var newID: String?
        try await PHPhotoLibrary.shared().performChanges {
            let resOpts = PHAssetResourceCreationOptions()
            let saveFilename: String
            if kind == .video {
                let outExt = fileURL.pathExtension
                if !outExt.isEmpty && (filename as NSString).pathExtension.lowercased() != outExt.lowercased() {
                    let base = (filename as NSString).deletingPathExtension
                    saveFilename = (base.isEmpty ? "video" : base) + "." + outExt
                } else {
                    saveFilename = filename
                }
            } else {
                saveFilename = filename
            }
            resOpts.originalFilename = saveFilename
            let request = PHAssetCreationRequest.forAsset()
            if let date = creationDate ?? sourceAsset?.creationDate {
                request.creationDate = date
            }
            if let location = sourceAsset?.location {
                request.location = location
            }
            if let sourceAsset, sourceAsset.isFavorite {
                request.isFavorite = true
            }
            if kind == MediaKind.video {
                request.addResource(with: .video, fileURL: fileURL, options: resOpts)
            } else {
                request.addResource(with: .photo, fileURL: fileURL, options: resOpts)
            }
            if let placeholder = request.placeholderForCreatedAsset {
                newID = placeholder.localIdentifier
                for album in userAlbums {
                    PHAssetCollectionChangeRequest(for: album)?.addAssets([placeholder] as NSArray)
                }
            }
        }
        guard let id = newID else { throw CompressionError.saveFailed }
        return id
    }

    static func deleteAssets(localIDs: [String]) async throws {
        let assets = localIDs.compactMap { lookupAsset(id: $0) }
        guard !assets.isEmpty else { return }
        try await PHPhotoLibrary.shared().performChanges {
            PHAssetChangeRequest.deleteAssets(assets as NSArray)
        }
    }
    // MARK: 文件导入（"文件"App）

    static func mediaKind(of url: URL) -> MediaKind? {
        let ext = url.pathExtension.lowercased()
        let videoExts: Set<String> = ["mov", "mp4", "m4v", "avi", "mkv", "webm", "3gp", "mts", "mpg", "mpeg"]
        let imageExts: Set<String> = ["jpg", "jpeg", "png", "heic", "heif", "webp", "gif", "tiff", "tif", "bmp", "dng"]
        if videoExts.contains(ext) { return .video }
        if imageExts.contains(ext) { return .photo }
        if let type = UTType(filenameExtension: ext) {
            if type.conforms(to: .movie) || type.conforms(to: .video) { return .video }
            if type.conforms(to: .image) { return .photo }
        }
        return nil
    }

    /// 把"文件"App 里选中的文件拷进临时目录（通过 NSFileCoordinator 兼容 iCloud Drive / 第三方文件提供者）
    static func importFile(from url: URL) throws -> PickedItem {
        guard let kind = mediaKind(of: url) else { throw CompressionError.unsupportedFile }
        CleanupService.ensureDir()
        let rawName = url.lastPathComponent
        let ext = url.pathExtension.lowercased()
        let safeName = "imp_" + UUID().uuidString + (ext.isEmpty ? "" : ".\(ext)")
        let dest = FileManager.duckTemp.appendingPathComponent(safeName)
        var coordError: NSError?
        var copyError: Error?
        let coordinator = NSFileCoordinator()
        coordinator.coordinate(readingItemAt: url, options: [], error: &coordError) { readableURL in
            do {
                try? FileManager.default.removeItem(at: dest)
                try FileManager.default.copyItem(at: readableURL, to: dest)
            } catch {
                try? FileManager.default.removeItem(at: dest)
                copyError = error
            }
        }
        if let coordError { throw coordError }
        if let copyError { throw copyError }
        let size = FileManager.default.fileSize(at: dest)
        guard size > 0 else {
            try? FileManager.default.removeItem(at: dest)
            throw CompressionError.noData
        }
        return PickedItem(id: dest.path, kind: kind, size: size, filename: rawName, asset: nil, fileURL: dest)
    }

    /// 文件缩略图：视频取首帧，图片走 ImageIO
    static func fileThumbnail(url: URL, pixelSize: CGSize, completion: @escaping (UIImage?) -> Void) {
        DispatchQueue.global(qos: .userInitiated).async {
            var image: UIImage?
            if mediaKind(of: url) == MediaKind.video {
                let generator = AVAssetImageGenerator(asset: AVAsset(url: url))
                generator.appliesPreferredTrackTransform = true
                generator.maximumSize = pixelSize
                let time = CMTime(seconds: 0.3, preferredTimescale: 600)
                if let cg = try? generator.copyCGImage(at: time, actualTime: nil) {
                    image = UIImage(cgImage: cg)
                }
            } else if let src = CGImageSourceCreateWithURL(url as CFURL, nil) {
                let maxDim = max(pixelSize.width, pixelSize.height)
                let opts: [CFString: Any] = [
                    kCGImageSourceCreateThumbnailFromImageAlways: true,
                    kCGImageSourceCreateThumbnailWithTransform: true,
                    kCGImageSourceThumbnailMaxPixelSize: maxDim
                ]
                if let cg = CGImageSourceCreateThumbnailAtIndex(src, 0, opts as CFDictionary) {
                    image = UIImage(cgImage: cg)
                }
            }
            DispatchQueue.main.async {
                completion(image)
            }
        }
    }

    /// 未扫描完成时的粗估：视频按时长估（HEVC iPhone ~1MB/s），照片按像素估 12MP≈3MB
    static func estimateAssetSize(_ asset: PHAsset) -> Int64 {
        if asset.mediaType == .video {
            let d = max(asset.duration, 1)
            return Int64(d * 1_000_000)
        }
        let pixels = Double(asset.pixelWidth) * Double(asset.pixelHeight)
        guard pixels > 0 else { return 0 }
        // 按浮点比例估算，避免小于 400 万像素的照片被截断为 0 字节
        return max(100_000, Int64((pixels / 12_000_000.0) * 3_000_000.0))
    }
}
