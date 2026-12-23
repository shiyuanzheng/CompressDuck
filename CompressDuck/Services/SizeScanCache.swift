import Foundation
import Photos

/// 文件大小扫描缓存（跨会话持久化）：
/// 29000 素材的 PHAssetResource.fileSize KVC 全量扫描需要数分钟，
/// VideoDuck 类产品"打开即用"的核心是把这个成本从"每次打开"变成"首次一次 + 增量维护"。
/// 缓存键 = localIdentifier，值 = (size, filename, modToken)。
/// modToken = 相册变更唯一标记（PHPhotoLibraryChangeObserver 递增），
/// token 不变时整个会话零扫描；变更时只重扫新增/变更的素材。
enum SizeScanCache {
    private static let storeURL: URL = {
        let dir = FileManager.default.urls(for: .applicationSupportDirectory, in: .userDomainMask)[0]
        try? FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        return dir.appendingPathComponent("duck_size_cache.json")
    }()

    struct Entry: Codable {
        var size: Int64
        var name: String
        var modifiedAt: TimeInterval? = nil
    }

    struct Store: Codable {
        var modToken: Int64
        var entries: [String: Entry]
    }

    // MARK: 读写（带内存缓存，避免每次打开相册重复读取解码数 MB JSON）

    private static let cacheLock = NSLock()
    private static var cachedStore: Store?
    private static var pendingSaveWorkItem: DispatchWorkItem?
    private static let saveQueue = DispatchQueue(label: "duck.sizecache.io", qos: .utility)

    static func load() -> Store {
        cacheLock.lock()
        if let cachedStore {
            cacheLock.unlock()
            return cachedStore
        }
        cacheLock.unlock()

        let loaded: Store
        if let data = try? Data(contentsOf: storeURL),
           let store = try? JSONDecoder().decode(Store.self, from: data) {
            loaded = store
        } else {
            loaded = Store(modToken: 0, entries: [:])
        }

        cacheLock.lock()
        if let existing = cachedStore {
            cacheLock.unlock()
            return existing
        }
        cachedStore = loaded
        cacheLock.unlock()
        return loaded
    }

    static func save(_ store: Store) {
        cacheLock.lock()
        cachedStore = store
        cacheLock.unlock()
        writeStoreToDisk(store)
    }

    /// 增量合并扫描结果并落盘，避免每次覆盖丢数据或重复解码整份 JSON
    static func mergeAndSave(entries: [String: Entry]) {
        guard !entries.isEmpty else { return }
        _ = load()
        cacheLock.lock()
        var store = cachedStore ?? Store(modToken: 0, entries: [:])
        store.entries.merge(entries) { _, new in new }
        store.modToken = currentToken()
        cachedStore = store
        let snapshot = store
        cacheLock.unlock()
        writeStoreToDisk(snapshot)
    }

    /// 精准失效：仅移除已删除/已修改的素材条目，不再因单张变更清空整库缓存
    static func invalidate(removedIDs: [String], changedIDs: [String]) {
        guard !removedIDs.isEmpty || !changedIDs.isEmpty else { return }
        cacheLock.lock()
        guard var store = cachedStore else {
            cacheLock.unlock()
            return
        }
        var dirty = false
        for id in removedIDs {
            if store.entries.removeValue(forKey: id) != nil {
                dirty = true
            }
        }
        for id in changedIDs {
            if store.entries.removeValue(forKey: id) != nil {
                dirty = true
            }
        }
        if dirty {
            cachedStore = store
            let snapshot = store
            cacheLock.unlock()
            scheduleDebouncedWrite(snapshot)
        } else {
            cacheLock.unlock()
        }
    }

    /// 判断缓存条目是否仍有效：旧版无 modifiedAt 字段时，只要 size > 0 就继续复用，避免升级后强制全库重扫
    static func isFresh(entry: Entry, assetModifiedAt: TimeInterval?) -> Bool {
        guard let cachedMod = entry.modifiedAt else {
            return entry.size > 0
        }
        guard let assetMod = assetModifiedAt else {
            return true
        }
        return abs(cachedMod - assetMod) < 0.5
    }

    private static func writeStoreToDisk(_ store: Store) {
        if let data = try? JSONEncoder().encode(store) {
            try? data.write(to: storeURL, options: .atomic)
        }
    }

    private static func scheduleDebouncedWrite(_ store: Store) {
        cacheLock.lock()
        pendingSaveWorkItem?.cancel()
        let item = DispatchWorkItem {
            cacheLock.lock()
            let latest = cachedStore ?? store
            cacheLock.unlock()
            writeStoreToDisk(latest)
        }
        pendingSaveWorkItem = item
        cacheLock.unlock()
        saveQueue.asyncAfter(deadline: .now() + 1.5, execute: item)
    }

    // MARK: 当前相册标记

    /// 轻量代币：用"最近一次相册变化计数"。PHPhotoLibrary 没有公开计数器，
    /// 用 changeObserver 收到的每次 insert/update/delete 都 +1 的本地计数即可；
    /// 冷启动时对比缓存里的 token，一致=相册没变，直接复用。
    private static let tokenLock = NSLock()
    private static let marksLock = NSLock()

    static func currentToken() -> Int64 {
        tokenLock.lock()
        defer { tokenLock.unlock() }
        let n = UserDefaults.standard.object(forKey: "duck.album.mod.token") as? Int64
        return n ?? 0
    }

    static func bumpToken() {
        tokenLock.lock()
        defer { tokenLock.unlock() }
        let n = (UserDefaults.standard.object(forKey: "duck.album.mod.token") as? Int64) ?? 0
        UserDefaults.standard.set(n + 1, forKey: "duck.album.mod.token")
    }
}

/// 全局相册变更监听：仅增量同步 PHFetchResult 并精准失效变更/删除条目，不再整库清空缓存
enum AlbumChangeWatcher {
    private static var registered = false
    /// PHPhotoLibrary.register 不保证强持有观察者，必须保留强引用否则会被立即释放
    private static var observer: PHPhotoLibraryChangeObserverProxy?
    static let didChangeNotification = Notification.Name("duck.album.didChange")

    static func start() {
        guard !registered else { return }
        registered = true
        let proxy = PHPhotoLibraryChangeObserverProxy { changeInstance in
            let diff = MediaLibrary.applyPhotoLibraryChange(changeInstance)
            SizeScanCache.bumpToken()
            if !diff.removedIDs.isEmpty || !diff.changedIDs.isEmpty {
                SizeScanCache.invalidate(removedIDs: diff.removedIDs, changedIDs: diff.changedIDs)
            }
            if diff.didUpdateFetchResults {
                DispatchQueue.main.async {
                    NotificationCenter.default.post(name: didChangeNotification, object: nil)
                }
            }
        }
        observer = proxy
        PHPhotoLibrary.shared().register(proxy)
    }
}

final class PHPhotoLibraryChangeObserverProxy: NSObject, PHPhotoLibraryChangeObserver {
    private let onChange: (PHChange) -> Void
    private let queue = DispatchQueue(label: "duck.album.change", qos: .utility)

    init(onChange: @escaping (PHChange) -> Void) {
        self.onChange = onChange
    }

    func photoLibraryDidChange(_ changeInstance: PHChange) {
        queue.async {
            self.onChange(changeInstance)
        }
    }
}

extension SizeScanCache {
    /// 压缩历史标记（VideoDuck 的 -76% 角标）：
    /// 压缩件入库后记录 savedPercent，缩略图角标据此显示"已压过、省多少"
    struct CompressMark: Codable {
        var savedPercent: Double
        var date: Date
    }

    private static var cachedMarks: [String: CompressMark]?

    private static var marksURL: URL {
        let dir = FileManager.default.urls(for: .applicationSupportDirectory, in: .userDomainMask)[0]
        try? FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        return dir.appendingPathComponent("duck_compress_marks.json")
    }

    static func loadMarks() -> [String: CompressMark] {
        marksLock.lock()
        defer { marksLock.unlock() }
        if let cachedMarks { return cachedMarks }
        guard let data = try? Data(contentsOf: marksURL),
              let marks = try? JSONDecoder().decode([String: CompressMark].self, from: data) else {
            cachedMarks = [:]
            return [:]
        }
        cachedMarks = marks
        return marks
    }

    static func saveMarks(_ marks: [String: CompressMark]) {
        marksLock.lock()
        defer { marksLock.unlock() }
        cachedMarks = marks
        if let data = try? JSONEncoder().encode(marks) {
            try? data.write(to: marksURL, options: .atomic)
        }
    }

    static func markCompressed(assetLocalID: String, savedPercent: Double) {
        markCompressedBatch([(id: assetLocalID, savedPercent: savedPercent)])
    }

    /// 批量记录压缩标记：复用内存缓存，仅落盘一次（避免大批量每张整份读写 JSON）
    static func markCompressedBatch(_ items: [(id: String, savedPercent: Double)]) {
        let valid = items.filter { !$0.id.isEmpty && $0.savedPercent > 0 }
        guard !valid.isEmpty else { return }
        marksLock.lock()
        defer { marksLock.unlock() }
        var marks: [String: CompressMark]
        if let existing = cachedMarks {
            marks = existing
        } else if let data = try? Data(contentsOf: marksURL),
                  let decoded = try? JSONDecoder().decode([String: CompressMark].self, from: data) {
            marks = decoded
        } else {
            marks = [:]
        }
        let now = Date()
        for item in valid {
            marks[item.id] = CompressMark(savedPercent: item.savedPercent, date: now)
        }
        cachedMarks = marks
        if let data = try? JSONEncoder().encode(marks) {
            try? data.write(to: marksURL, options: .atomic)
        }
    }
}
