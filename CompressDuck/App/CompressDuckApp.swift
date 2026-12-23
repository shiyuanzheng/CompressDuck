import SwiftUI
import SwiftData
import BackgroundTasks
import UIKit

@main
struct CompressDuckApp: App {
    @Environment(\.scenePhase) private var scenePhase
    @State private var queue = QueueManager()
    private let container: ModelContainer

    init() {
        do {
            container = try ModelContainer(for: CompressionRecord.self)
        } catch {
            fatalError("初始化本地存储失败: \(error)")
        }
        AlbumChangeWatcher.start()
        registerBackgroundCompress()
        // 冷启动后台预热共享 fetchResult 与内存缓存（替代此前无人读取的全量快照写盘）
        Task.detached(priority: .utility) {
            MediaLibrary.prewarmLibraryCache()
        }
    }

    var body: some Scene {
        WindowGroup {
            RootView()
                .frame(maxWidth: .infinity, maxHeight: .infinity)
                .background(Duck.paper.ignoresSafeArea())
                .onReceive(NotificationCenter.default.publisher(for: UIApplication.didReceiveMemoryWarningNotification)) { _ in
                    QueueManager.memoryPressure = true
                }
                .environment(queue)
                .task {
                    QueueManager.sharedMain = queue
                    queue.modelContext = container.mainContext
                    let records = (try? container.mainContext.fetch(FetchDescriptor<CompressionRecord>())) ?? []
                    let protectedPaths = Set(
                        records
                            .filter { $0.status == .pending || $0.status == .running || $0.status == .failed }
                            .compactMap(\.sourceFilePath)
                            .filter { !$0.isEmpty }
                    )
                    CleanupService.cleanLeftovers(excludingPaths: protectedPaths)
                    queue.resumePendingIfEnabled()
                    ReviewPrompt.maybeRequest(context: container.mainContext)
                }
                .onChange(of: scenePhase) { _, phase in
                    if phase == .background {
                        Self.scheduleBackgroundCompress()
                    }
                }
        }
        .modelContainer(container)
    }

    // MARK: 后台续压（BGProcessingTask）

    private func registerBackgroundCompress() {
        BGTaskScheduler.shared.register(
            forTaskWithIdentifier: "com.compressduck.app.compress",
            using: nil
        ) { task in
            Self.handleCompressTask(task as! BGProcessingTask, container: container)
        }
    }

    static func scheduleBackgroundCompress() {
        let request = BGProcessingTaskRequest(identifier: "com.compressduck.app.compress")
        request.earliestBeginDate = Date(timeIntervalSinceNow: 15 * 60)
        request.requiresNetworkConnectivity = false
        request.requiresExternalPower = false
        try? BGTaskScheduler.shared.submit(request)
    }

    /// 系统给到后台时间时：续压未完成任务，跑完或到期即回报
    static func handleCompressTask(_ task: BGProcessingTask, container: ModelContainer) {
        scheduleBackgroundCompress()

        let once = Once()
        let monitor = Task { @MainActor in
            let queue: QueueManager
            if let existing = QueueManager.sharedMain {
                queue = existing
            } else {
                let q = QueueManager()
                q.modelContext = container.mainContext
                QueueManager.sharedMain = q
                queue = q
            }
            queue.resumePendingIfEnabled()
            for _ in 0..<96 {
                if !queue.isRunning { break }
                try? await Task.sleep(nanoseconds: 5_000_000_000)
            }
            if once.tryMark() {
                task.setTaskCompleted(success: true)
            }
        }
        task.expirationHandler = {
            monitor.cancel()
            if once.tryMark() {
                task.setTaskCompleted(success: false)
            }
        }
    }
}

/// setTaskCompleted 只能调用一次的守卫
final class Once: @unchecked Sendable {
    private let lock = NSLock()
    private var marked = false

    func tryMark() -> Bool {
        lock.lock()
        defer { lock.unlock() }
        if marked { return false }
        marked = true
        return true
    }
}
