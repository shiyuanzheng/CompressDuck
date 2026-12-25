import Foundation
import Photos

/// 文件大小扫描缓存（跨会话持久化）：
/// 使用 Binary PropertyList（比 JSON 编解码快 5–10 倍、体积减半），兼容旧版 JSON 平滑迁移；
/// 写入全量异步防抖落盘，绝不阻塞扫描线程或主线程。
enum SizeScanCache {
    private static let appSupportDir: URL = {
        let dir = FileManager.default.urls(for: .applicationSupportDirectory, in: .userDomainMask)[0]
        try? FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        return dir
    }()

    private static let storeURL: URL = appSupportDir.appendingPathComponent("duck_size_cache.plist")
    private static let legacyStoreURL: URL = appSupportDir.appendingPathComponent("duck_size_cache.json")

    private static let marksURL: URL = appSupportDir.appendingPathComponent("duck_compress_marks.plist")
    private static let legacyMarksURL: URL = appSupportDir.appendingPathComponent("duck_compress_marks.json")

    struct Entry: Codable {
        var size: Int64
        var name: String
        var modifiedAt: TimeInterval? = nil
        var isLocal: Bool? = nil
    }

    struct Store: Codable {
        var modToken: Int64
        var entries: [String: Entry]
    }

    // MARK: 读写（带内存缓存 + 异步防抖二进制落盘）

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
           let store = try? PropertyListDecoder().decode(Store.self, from: data) {
            loaded = store
        } else if let data = try? Data(contentsOf: legacyStoreURL),
                  let store = try? JSONDecoder().decode(Store.self, from: data) {
            loaded = store
            scheduleDebouncedWrite(store)
            try? FileManager.default.removeItem(at: legacyStoreURL)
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

    /// O(1) 单条内存读取（供选片等场景免重复维护全量字典副本）
    static func cachedEntry(for id: String) -> Entry? {
        cacheLock.lock()
        let entry = cachedStore?.entries[id]
        cacheLock.unlock()
        return entry
    }

    static func save(_ store: Store) {
        cacheLock.lock()
        cachedStore = store
        cacheLock.unlock()
        scheduleDebouncedWrite(store, delay: 0.2)
    }

    /// 增量合并扫描结果并异步防抖落盘（避免扫描期间反复同步序列化数万条记录）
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
        scheduleDebouncedWrite(snapshot, delay: 0.8)
    }

    /// 精准失效：仅移除已删除/已修改的素材条目
    static func invalidate(removedIDs: [String], changedIDs: [String]) {
        guard !removedIDs.isEmpty || !changedIDs.isEmpty else { return }
        cacheLock.lock()
        guard var store = cachedStore else {
            cacheLock.unlock()
            return
        }
        var dirty = false
        for id in removedIDs where store.entries.removeValue(forKey: id) != nil {
            dirty = true
        }
        for id in changedIDs where store.entries.removeValue(forKey: id) != nil {
            dirty = true
        }
        if dirty {
            cachedStore = store
            let snapshot = store
            cacheLock.unlock()
            scheduleDebouncedWrite(snapshot, delay: 1.5)
        } else {
            cacheLock.unlock()
        }
    }

    /// 判断缓存条目是否仍有效：旧版无 modifiedAt 字段时，只要 size > 0 就继续复用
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
        let encoder = PropertyListEncoder()
        encoder.outputFormat = .binary
        if let data = try? encoder.encode(store) {
            try? data.write(to: storeURL, options: .atomic)
        }
    }

    private static func scheduleDebouncedWrite(_ store: Store, delay: TimeInterval = 1.5) {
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
        saveQueue.asyncAfter(deadline: .now() + delay, execute: item)
    }

    // MARK: 当前相册标记

    private static let tokenLock = NSLock()
    private static let marksLock = NSLock()

    static func currentToken() -> Int64 {
        tokenLock.lock()
        defer { tokenLock.unlock() }
        return (UserDefaults.standard.object(forKey: "duck.album.mod.token") as? Int64) ?? 0
    }

    static func bumpToken() {
        tokenLock.lock()
        defer { tokenLock.unlock() }
        let n = (UserDefaults.standard.object(forKey: "duck.album.mod.token") as? Int64) ?? 0
        UserDefaults.standard.set(n + 1, forKey: "duck.album.mod.token")
    }

    // MARK: 压缩历史标记（-X% 角标）

    struct CompressMark: Codable {
        var savedPercent: Double
        var date: Date
    }

    private static var cachedMarks: [String: CompressMark]?

    static func loadMarks() -> [String: CompressMark] {
        marksLock.lock()
        if let cachedMarks {
            marksLock.unlock()
            return cachedMarks
        }
        marksLock.unlock()

        let loaded: [String: CompressMark]
        if let data = try? Data(contentsOf: marksURL),
           let marks = try? PropertyListDecoder().decode([String: CompressMark].self, from: data) {
            loaded = marks
        } else if let data = try? Data(contentsOf: legacyMarksURL),
                  let marks = try? JSONDecoder().decode([String: CompressMark].self, from: data) {
            loaded = marks
            saveQueue.async {
                writeMarksToDisk(marks)
                try? FileManager.default.removeItem(at: legacyMarksURL)
            }
        } else {
            loaded = [:]
        }

        marksLock.lock()
        if let existing = cachedMarks {
            marksLock.unlock()
            return existing
        }
        cachedMarks = loaded
        marksLock.unlock()
        return loaded
    }

    static func saveMarks(_ marks: [String: CompressMark]) {
        marksLock.lock()
        cachedMarks = marks
        marksLock.unlock()
        saveQueue.async {
            writeMarksToDisk(marks)
        }
    }

    static func markCompressed(assetLocalID: String, savedPercent: Double) {
        markCompressedBatch([(id: assetLocalID, savedPercent: savedPercent)])
    }

    /// 批量记录压缩标记：复用内存缓存，异步单次落盘
    static func markCompressedBatch(_ items: [(id: String, savedPercent: Double)]) {
        let valid = items.filter { !$0.id.isEmpty && $0.savedPercent > 0 }
        guard !valid.isEmpty else { return }
        _ = loadMarks()
        marksLock.lock()
        var marks = cachedMarks ?? [:]
        let now = Date()
        for item in valid {
            marks[item.id] = CompressMark(savedPercent: item.savedPercent, date: now)
        }
        cachedMarks = marks
        let snapshot = marks
        marksLock.unlock()
        saveQueue.async {
            writeMarksToDisk(snapshot)
        }
    }

    private static func writeMarksToDisk(_ marks: [String: CompressMark]) {
        let encoder = PropertyListEncoder()
        encoder.outputFormat = .binary
        if let data = try? encoder.encode(marks) {
            try? data.write(to: marksURL, options: .atomic)
        }
    }
}

/// 全局相册变更监听：仅增量同步 PHFetchResult 并精准失效变更/删除条目
enum AlbumChangeWatcher {
    private static var registered = false
    /// PHPhotoLibrary.register 不保证强持有观察者，必须保留强引用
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
