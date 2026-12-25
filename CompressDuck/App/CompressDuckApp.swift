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
                    CleanupService.cleanLeftovers(in: container.mainContext)
                    queue.resumePendingIfEnabled()
                    ReviewPrompt.maybeRequest(context: container.mainContext)
                }
                .onChange(of: scenePhase) { _, phase in
                    if phase == .background, queue.hasPendingWork {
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
            guard let bgTask = task as? BGProcessingTask else {
                task.setTaskCompleted(success: false)
                return
            }
            Self.handleCompressTask(bgTask, container: container)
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
        let once = AtomicOnce()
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
            if queue.hasPendingWork {
                scheduleBackgroundCompress()
            }
            if once.tryMark() {
                task.setTaskCompleted(success: true)
            }
        }
        task.expirationHandler = {
            monitor.cancel()
            scheduleBackgroundCompress()
            if once.tryMark() {
                task.setTaskCompleted(success: false)
            }
        }
    }
}
