import ActivityKit
import Foundation

/// 灵动岛与锁屏实时活动管理：内置节流防止触发系统频率限制，完成态自动驻留 4 分钟后收起
@MainActor
final class LiveActivityManager {
    static let shared = LiveActivityManager()

    private var activity: Activity<CompressionActivityAttributes>?
    private var lastUpdateAt: CFAbsoluteTime = 0
    private let minUpdateInterval: TimeInterval = 0.8

    private init() {}

    func startIfPossible(batchLabel: String, totalCount: Int, currentFilename: String) {
        guard ActivityAuthorizationInfo().areActivitiesEnabled else { return }
        let state = CompressionActivityAttributes.ContentState(
            progress: 0,
            completedCount: 0,
            totalCount: max(1, totalCount),
            freedBytes: 0,
            currentFilename: currentFilename,
            isFinished: false
        )
        if let existing = activity {
            Task {
                await existing.update(ActivityContent(state: state, staleDate: nil))
            }
            return
        }
        let attributes = CompressionActivityAttributes(batchLabel: batchLabel)
        let content = ActivityContent(state: state, staleDate: nil)
        activity = try? Activity.request(attributes: attributes, content: content, pushType: nil)
        lastUpdateAt = CFAbsoluteTimeGetCurrent()
    }

    func update(
        progress: Double,
        completedCount: Int,
        totalCount: Int,
        freedBytes: Int64,
        currentFilename: String,
        force: Bool = false
    ) {
        guard let activity else { return }
        let now = CFAbsoluteTimeGetCurrent()
        if !force && (now - lastUpdateAt) < minUpdateInterval {
            return
        }
        lastUpdateAt = now
        let state = CompressionActivityAttributes.ContentState(
            progress: min(1, max(0, progress)),
            completedCount: completedCount,
            totalCount: max(1, totalCount),
            freedBytes: max(0, freedBytes),
            currentFilename: currentFilename,
            isFinished: false
        )
        Task {
            await activity.update(ActivityContent(state: state, staleDate: nil))
        }
    }

    func finish(completedCount: Int, totalCount: Int, freedBytes: Int64) {
        guard let current = activity else { return }
        let finalState = CompressionActivityAttributes.ContentState(
            progress: 1.0,
            completedCount: completedCount,
            totalCount: max(1, totalCount),
            freedBytes: max(0, freedBytes),
            currentFilename: "全部完成",
            isFinished: true
        )
        let dismissalDate = Date().addingTimeInterval(240)
        activity = nil
        Task {
            await current.end(
                ActivityContent(state: finalState, staleDate: nil),
                dismissalPolicy: .after(dismissalDate)
            )
        }
    }

    func cancel() {
        guard let current = activity else { return }
        activity = nil
        Task {
            await current.end(nil, dismissalPolicy: .immediate)
        }
    }
}
