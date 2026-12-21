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
    }

    struct Store: Codable {
        var modToken: Int64
        var entries: [String: Entry]
    }

    // MARK: 读写

    static func load() -> Store {
        guard let data = try? Data(contentsOf: storeURL),
              let store = try? JSONDecoder().decode(Store.self, from: data) else {
            return Store(modToken: 0, entries: [:])
        }
        return store
    }

    static func save(_ store: Store) {
        guard let data = try? JSONEncoder().encode(store) else { return }
        try? data.write(to: storeURL, options: .atomic)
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

/// 全局相册变更监听：任何增删改都让缓存失效（bump token）
enum AlbumChangeWatcher {
    private static var registered = false
    /// PHPhotoLibrary.register 不保证强持有观察者，必须保留强引用否则会被立即释放
    private static var observer: PHPhotoLibraryChangeObserverProxy?

    static func start() {
        guard !registered else { return }
        registered = true
        let proxy = PHPhotoLibraryChangeObserverProxy(onChange: {
            SizeScanCache.bumpToken()
        })
        observer = proxy
        PHPhotoLibrary.shared().register(proxy)
    }
}

final class PHPhotoLibraryChangeObserverProxy: NSObject, PHPhotoLibraryChangeObserver {
    private let onChange: () -> Void

    init(onChange: @escaping () -> Void) {
        self.onChange = onChange
    }

    func photoLibraryDidChange(_ changeInstance: PHChange) {
        DispatchQueue.main.async {
            self.onChange()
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

    static func loadMarks() -> [String: CompressMark] {
        let dir = FileManager.default.urls(for: .applicationSupportDirectory, in: .userDomainMask)[0]
        let url = dir.appendingPathComponent("duck_compress_marks.json")
        guard let data = try? Data(contentsOf: url),
              let marks = try? JSONDecoder().decode([String: CompressMark].self, from: data) else {
            return [:]
        }
        return marks
    }

    static func saveMarks(_ marks: [String: CompressMark]) {
        let dir = FileManager.default.urls(for: .applicationSupportDirectory, in: .userDomainMask)[0]
        let url = dir.appendingPathComponent("duck_compress_marks.json")
        if let data = try? JSONEncoder().encode(marks) {
            try? data.write(to: url, options: .atomic)
        }
    }

    static func markCompressed(assetLocalID: String, savedPercent: Double) {
        marksLock.lock()
        defer { marksLock.unlock() }
        var marks = loadMarks()
        marks[assetLocalID] = CompressMark(savedPercent: savedPercent, date: Date())
        saveMarks(marks)
    }
}
