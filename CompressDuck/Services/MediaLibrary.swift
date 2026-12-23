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

    // MARK: 共享 fetchResult（app 级按类型缓存 + 增量变更同步）
    /// PHFetchResult 本身是时间点快照，不会自动跟随相册变更；
    /// 改为按筛选类型分别缓存，并由 AlbumChangeWatcher 收到 PHChange 时调用 applyPhotoLibraryChange 增量更新，
    /// 切换“全部 / 视频 / 照片”与重复打开页面均可瞬时复用。
    private enum FetchCacheKey: Hashable {
        case all
        case video
        case photo
        init(_ filter: MediaKind?) {
            switch filter {
            case .video: self = .video
            case .photo: self = .photo
            case nil: self = .all
            }
        }
    }

    private static let fetchCacheLock = NSLock()
    private static var cachedFetchResults: [FetchCacheKey: PHFetchResult<PHAsset>] = [:]

    static func cachedFetchResultIfReady(filter: MediaKind?) -> PHFetchResult<PHAsset>? {
        fetchCacheLock.lock()
        defer { fetchCacheLock.unlock() }
        return cachedFetchResults[FetchCacheKey(filter)]
    }

    static func sharedFetchResult(filter: MediaKind?) -> PHFetchResult<PHAsset> {
        let key = FetchCacheKey(filter)
        fetchCacheLock.lock()
        if let existing = cachedFetchResults[key] {
            fetchCacheLock.unlock()
            return existing
        }
        fetchCacheLock.unlock()

        let opts = PHFetchOptions()
        opts.sortDescriptors = [NSSortDescriptor(key: "creationDate", ascending: false)]
        // 保持默认 incremental tracking，确保 AlbumChangeWatcher 能拿到精准增删改 ID
        opts.wantsIncrementalChangeDetails = true
        let result: PHFetchResult<PHAsset>
        switch filter {
        case .video:
            result = PHAsset.fetchAssets(with: .video, options: opts)
        case .photo:
            result = PHAsset.fetchAssets(with: .image, options: opts)
        case nil:
            opts.predicate = NSPredicate(
                format: "mediaType == %d || mediaType == %d",
                PHAssetMediaType.image.rawValue,
                PHAssetMediaType.video.rawValue
            )
            result = PHAsset.fetchAssets(with: opts)
        }

        fetchCacheLock.lock()
        if let existing = cachedFetchResults[key] {
            fetchCacheLock.unlock()
            return existing
        }
        cachedFetchResults[key] = result
        fetchCacheLock.unlock()
        return result
    }

    /// 收到 PHChange 后增量更新所有已缓存的 PHFetchResult，并返回精准的删除/修改 ID
    static func applyPhotoLibraryChange(_ change: PHChange) -> (removedIDs: [String], changedIDs: [String], didUpdateFetchResults: Bool) {
        fetchCacheLock.lock()
        let snapshot = cachedFetchResults
        fetchCacheLock.unlock()
        guard !snapshot.isEmpty else { return ([], [], false) }

        var updated: [FetchCacheKey: PHFetchResult<PHAsset>] = [:]
        var removed = Set<String>()
        var changed = Set<String>()

        for (key, fetchResult) in snapshot {
            guard let details = change.changeDetails(for: fetchResult) else { continue }
            updated[key] = details.fetchResultAfterChanges
            if details.hasIncrementalChanges {
                for asset in details.removedObjects {
                    removed.insert(asset.localIdentifier)
                }
                for asset in details.changedObjects {
                    changed.insert(asset.localIdentifier)
                }
            }
        }

        guard !updated.isEmpty else { return ([], [], false) }
        fetchCacheLock.lock()
        for (key, newResult) in updated {
            cachedFetchResults[key] = newResult
        }
        fetchCacheLock.unlock()
        return (Array(removed), Array(changed), true)
    }

    /// 冷启动后台预热：仅在已授权时提前构建共享 fetchResult 并将大小/压缩标记缓存加载到内存
    static func prewarmLibraryCache() {
        let status = authStatus
        guard status == .authorized || status == .limited else { return }
        _ = sharedFetchResult(filter: nil)
        _ = SizeScanCache.load()
        _ = SizeScanCache.loadMarks()
    }

    // MARK: 缩略图

    static func thumbnailOptions() -> PHImageRequestOptions {
        let opts = PHImageRequestOptions()
        // opportunistic：先秒出快速降质版再补高清
        opts.deliveryMode = .opportunistic
        opts.resizeMode = .fast
        opts.isSynchronous = false
        opts.isNetworkAccessAllowed = false
        return opts
    }

    @discardableResult
    static func thumbnail(asset: PHAsset, pixelSize: CGSize, completion: @escaping (UIImage?) -> Void) -> PHImageRequestID {
        return imageManager.requestImage(
            for: asset,
            targetSize: pixelSize,
            contentMode: .aspectFill,
            options: thumbnailOptions()
        ) { image, _ in
            completion(image)
        }
    }

    static func preheatThumbnails(for assets: [PHAsset], pixelSize: CGSize) {
        guard !assets.isEmpty else { return }
        imageManager.startCachingImages(
            for: assets,
            targetSize: pixelSize,
            contentMode: .aspectFill,
            options: thumbnailOptions()
        )
    }

    static func cancelThumbnail(_ id: PHImageRequestID) {
        guard id != PHInvalidImageRequestID else { return }
        imageManager.cancelImageRequest(id)
    }

    /// 预览/画质对比专用高清图请求（支持 iCloud 按需拉取，先出快速图再出高清图）
    @discardableResult
    static func previewImage(asset: PHAsset, maxPixelSize: CGFloat = 1600, completion: @escaping (UIImage?) -> Void) -> PHImageRequestID {
        let opts = PHImageRequestOptions()
        opts.deliveryMode = .opportunistic
        opts.resizeMode = .exact
        opts.isSynchronous = false
        opts.isNetworkAccessAllowed = true
        return imageManager.requestImage(
            for: asset,
            targetSize: CGSize(width: maxPixelSize, height: maxPixelSize),
            contentMode: .aspectFit,
            options: opts
        ) { image, _ in
            completion(image)
        }
    }

    // MARK: 源文件读取

    struct ResolvedVideo {
        let url: URL
        let needsCleanup: Bool
    }

    /// 优先零拷贝获取本机只读 AVURLAsset；慢动作合成/iCloud/不可读路径再回退拷盘
    static func resolveVideo(asset: PHAsset) async throws -> ResolvedVideo {
        if let localURL = await requestLocalVideoURL(asset: asset) {
            return ResolvedVideo(url: localURL, needsCleanup: false)
        }
        let copied = try await copyVideoToFile(asset: asset)
        return ResolvedVideo(url: copied, needsCleanup: true)
    }

    private static func requestLocalVideoURL(asset: PHAsset) async -> URL? {
        let options = PHVideoRequestOptions()
        options.version = .current
        options.deliveryMode = .highQualityFormat
        options.isNetworkAccessAllowed = false
        return await withCheckedContinuation { cont in
            let guardOnce = ResumeOnce()
            imageManager.requestAVAsset(forVideo: asset, options: options) { avAsset, _, _ in
                guard guardOnce.tryMark() else { return }
                if let urlAsset = avAsset as? AVURLAsset {
                    let path = urlAsset.url.path
                    if FileManager.default.fileExists(atPath: path),
                       FileManager.default.isReadableFile(atPath: path) {
                        cont.resume(returning: urlAsset.url)
                        return
                    }
                }
                cont.resume(returning: nil)
            }
        }
    }

    private final class ResumeOnce: @unchecked Sendable {
        private let lock = NSLock()
        private var done = false
        func tryMark() -> Bool {
            lock.lock()
            defer { lock.unlock() }
            if done { return false }
            done = true
            return true
        }
    }

    static func copyVideoToFile(asset: PHAsset) async throws -> URL {
        let resources = PHAssetResource.assetResources(for: asset)
        let resource = resources.first { r in r.type == .fullSizeVideo }
            ?? resources.first { r in r.type == .video }
            ?? resources.first
        guard let resource else { throw CompressionError.noData }
        CleanupService.ensureDir()
        let rawExt = (resource.originalFilename as NSString).pathExtension.lowercased()
        let ext = supportedVideoExtensions.contains(rawExt) ? rawExt : "mov"
        let name = "in_" + UUID().uuidString + "." + ext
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

    struct PhotoSaveItem {
        let data: Data
        let outputExtension: String
        let filename: String
        let creationDate: Date?
        let sourceAsset: PHAsset?
    }

    private static func normalizedFilename(_ filename: String, outputExtension: String, kind: MediaKind) -> String {
        let outExt = outputExtension.trimmingCharacters(in: CharacterSet(charactersIn: ".")).lowercased()
        guard !outExt.isEmpty else { return filename }
        if (filename as NSString).pathExtension.lowercased() == outExt {
            return filename
        }
        let base = (filename as NSString).deletingPathExtension
        let fallback = kind == .video ? "video" : "photo"
        return (base.isEmpty ? fallback : base) + "." + outExt
    }

    private static func userAlbums(containing sourceAsset: PHAsset?) -> [PHAssetCollection] {
        guard let sourceAsset else { return [] }
        var albums: [PHAssetCollection] = []
        let collections = PHAssetCollection.fetchAssetCollectionsContaining(sourceAsset, with: .album, options: nil)
        collections.enumerateObjects { collection, _, _ in
            if collection.canPerform(.addContent) {
                albums.append(collection)
            }
        }
        return albums
    }

    static func saveFile(
        kind: MediaKind,
        fileURL: URL,
        filename: String,
        creationDate: Date?,
        sourceAsset: PHAsset? = nil
    ) async throws -> String {
        CleanupService.ensureDir()
        // 预先查出原片所属的用户相簿（避免在 performChanges 事务块内发起 fetch）
        let albums = userAlbums(containing: sourceAsset)
        let saveFilename = normalizedFilename(filename, outputExtension: fileURL.pathExtension, kind: kind)
        var newID: String?
        try await PHPhotoLibrary.shared().performChanges {
            let resOpts = PHAssetResourceCreationOptions()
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
                for album in albums {
                    PHAssetCollectionChangeRequest(for: album)?.addAssets([placeholder] as NSArray)
                }
            }
        }
        guard let id = newID else { throw CompressionError.saveFailed }
        return id
    }

    /// 照片内存直存（免临时文件落盘）
    static func savePhotoData(_ item: PhotoSaveItem) async throws -> String {
        let albums = userAlbums(containing: item.sourceAsset)
        let saveFilename = normalizedFilename(item.filename, outputExtension: item.outputExtension, kind: .photo)
        var newID: String?
        try await PHPhotoLibrary.shared().performChanges {
            let resOpts = PHAssetResourceCreationOptions()
            resOpts.originalFilename = saveFilename
            let request = PHAssetCreationRequest.forAsset()
            if let date = item.creationDate ?? item.sourceAsset?.creationDate {
                request.creationDate = date
            }
            if let location = item.sourceAsset?.location {
                request.location = location
            }
            if let sourceAsset = item.sourceAsset, sourceAsset.isFavorite {
                request.isFavorite = true
            }
            request.addResource(with: .photo, data: item.data, options: resOpts)
            if let placeholder = request.placeholderForCreatedAsset {
                newID = placeholder.localIdentifier
                for album in albums {
                    PHAssetCollectionChangeRequest(for: album)?.addAssets([placeholder] as NSArray)
                }
            }
        }
        guard let id = newID else { throw CompressionError.saveFailed }
        return id
    }

    /// 批量照片入库：合并为一次 performChanges 事务，显著降低批量 XPC 开销
    static func savePhotoBatch(_ items: [PhotoSaveItem]) async throws -> [String] {
        guard !items.isEmpty else { return [] }
        let prepared = items.map { item in
            (
                item: item,
                albums: userAlbums(containing: item.sourceAsset),
                saveFilename: normalizedFilename(item.filename, outputExtension: item.outputExtension, kind: .photo)
            )
        }
        var createdIDs: [String?] = Array(repeating: nil, count: prepared.count)
        try await PHPhotoLibrary.shared().performChanges {
            for (idx, entry) in prepared.enumerated() {
                let item = entry.item
                let resOpts = PHAssetResourceCreationOptions()
                resOpts.originalFilename = entry.saveFilename
                let request = PHAssetCreationRequest.forAsset()
                if let date = item.creationDate ?? item.sourceAsset?.creationDate {
                    request.creationDate = date
                }
                if let location = item.sourceAsset?.location {
                    request.location = location
                }
                if let sourceAsset = item.sourceAsset, sourceAsset.isFavorite {
                    request.isFavorite = true
                }
                request.addResource(with: .photo, data: item.data, options: resOpts)
                if let placeholder = request.placeholderForCreatedAsset {
                    createdIDs[idx] = placeholder.localIdentifier
                    for album in entry.albums {
                        PHAssetCollectionChangeRequest(for: album)?.addAssets([placeholder] as NSArray)
                    }
                }
            }
        }
        var result: [String] = []
        result.reserveCapacity(createdIDs.count)
        for id in createdIDs {
            guard let id else { throw CompressionError.saveFailed }
            result.append(id)
        }
        return result
    }

    static func deleteAssets(localIDs: [String]) async throws {
        let assets = localIDs.compactMap { lookupAsset(id: $0) }
        guard !assets.isEmpty else { return }
        try await PHPhotoLibrary.shared().performChanges {
            PHAssetChangeRequest.deleteAssets(assets as NSArray)
        }
    }
    // MARK: 文件导入（"文件"App / 文件夹）

    /// iOS AVFoundation 原生可解码/导出的视频容器扩展名
    static let supportedVideoExtensions: Set<String> = ["mov", "mp4", "m4v", "3gp", "3g2"]
    /// 常见但 iOS AVFoundation 不原生支持的视频容器扩展名
    static let unsupportedVideoExtensions: Set<String> = ["avi", "mkv", "webm", "mts", "m2ts", "mpg", "mpeg", "flv", "wmv", "rmvb"]
    static let supportedImageExtensions: Set<String> = ["jpg", "jpeg", "png", "heic", "heif", "webp", "gif", "tiff", "tif", "bmp", "dng"]

    static func mediaKind(of url: URL) -> MediaKind? {
        let ext = url.pathExtension.lowercased()
        if unsupportedVideoExtensions.contains(ext) { return nil }
        if supportedVideoExtensions.contains(ext) { return .video }
        if supportedImageExtensions.contains(ext) { return .photo }
        if let type = ext.isEmpty
            ? (try? url.resourceValues(forKeys: [.contentTypeKey]))?.contentType
            : UTType(filenameExtension: ext) {
            if type.conforms(to: .mpeg4Movie) || type.conforms(to: .quickTimeMovie) { return .video }
            if type.conforms(to: .image) { return .photo }
        }
        return nil
    }

    /// 在安全作用域内展开文件或文件夹 URL 并直接完成导入拷贝，避免跨作用域读取权限失效及嵌套协调器死锁
    static func importFromPickerURLs(_ urls: [URL]) -> (items: [PickedItem], skippedUnsupported: Int, firstError: String?) {
        let fm = FileManager.default
        var imported: [PickedItem] = []
        var skipped = 0
        var firstError: String?

        for url in urls {
            let scoped = url.startAccessingSecurityScopedResource()
            defer {
                if scoped { url.stopAccessingSecurityScopedResource() }
            }
            let isDir = (try? url.resourceValues(forKeys: [.isDirectoryKey]))?.isDirectory ?? false
            if isDir {
                var coordError: NSError?
                let coordinator = NSFileCoordinator()
                coordinator.coordinate(readingItemAt: url, options: [], error: &coordError) { readableDir in
                    guard let enumerator = fm.enumerator(
                        at: readableDir,
                        includingPropertiesForKeys: [.isRegularFileKey],
                        options: [.skipsHiddenFiles]
                    ) else { return }
                    for case let childURL as URL in enumerator {
                        let isRegular = (try? childURL.resourceValues(forKeys: [.isRegularFileKey]))?.isRegularFile ?? false
                        guard isRegular else { continue }
                        guard mediaKind(of: childURL) != nil else {
                            skipped += 1
                            continue
                        }
                        do {
                            // 已在外层目录协调器内，直接拷贝避免嵌套 NSFileCoordinator 死锁
                            imported.append(try copyReadableFile(from: childURL))
                        } catch {
                            if firstError == nil {
                                firstError = error.localizedDescription
                            }
                        }
                    }
                }
                if let coordError, firstError == nil {
                    firstError = coordError.localizedDescription
                }
            } else {
                do {
                    imported.append(try importFile(from: url))
                } catch {
                    if firstError == nil {
                        firstError = error.localizedDescription
                    }
                }
            }
        }
        return (imported, skipped, firstError)
    }

    /// 把"文件"App 里选中的文件拷进临时目录（通过 NSFileCoordinator 兼容 iCloud Drive / 第三方文件提供者）
    static func importFile(from url: URL) throws -> PickedItem {
        let ext = url.pathExtension.lowercased()
        if unsupportedVideoExtensions.contains(ext) {
            throw CompressionError.unsupportedContainer(ext)
        }
        guard mediaKind(of: url) != nil else { throw CompressionError.unsupportedFile }
        var coordError: NSError?
        var result: Result<PickedItem, Error>?
        let coordinator = NSFileCoordinator()
        coordinator.coordinate(readingItemAt: url, options: [], error: &coordError) { readableURL in
            do {
                result = .success(try copyReadableFile(from: readableURL))
            } catch {
                result = .failure(error)
            }
        }
        if let coordError { throw coordError }
        switch result {
        case .success(let item): return item
        case .failure(let error): throw error
        case nil: throw CompressionError.noData
        }
    }

    /// 执行实际的文件拷贝（调用方负责安全作用域与 NSFileCoordinator）
    private static func copyReadableFile(from readableURL: URL) throws -> PickedItem {
        let ext = readableURL.pathExtension.lowercased()
        if unsupportedVideoExtensions.contains(ext) {
            throw CompressionError.unsupportedContainer(ext)
        }
        guard let kind = mediaKind(of: readableURL) else { throw CompressionError.unsupportedFile }
        CleanupService.ensureDir()
        let rawName = readableURL.lastPathComponent
        let safeName = "imp_" + UUID().uuidString + (ext.isEmpty ? "" : ".\(ext)")
        let dest = FileManager.duckTemp.appendingPathComponent(safeName)
        do {
            try? FileManager.default.removeItem(at: dest)
            try FileManager.default.copyItem(at: readableURL, to: dest)
        } catch {
            try? FileManager.default.removeItem(at: dest)
            throw error
        }
        // copyItem 会保留源文件修改时间，必须刷成当前时间，否则会被 cleanLeftovers 误删
        try? FileManager.default.setAttributes([.modificationDate: Date()], ofItemAtPath: dest.path)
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
