import Foundation

/// 线程安全的一次性守卫（替代重复的 Once / ResumeOnce）
final class AtomicOnce: @unchecked Sendable {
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

/// 线程安全取消标记，支持注册即时取消回调（用于中断 iCloud 下载等异步请求）
final class CancelFlag: @unchecked Sendable {
    private let lock = NSLock()
    private var canceled = false
    private var handlers: [@Sendable () -> Void] = []

    var isCanceled: Bool {
        lock.lock()
        defer { lock.unlock() }
        return canceled
    }

    func cancel() {
        let toRun: [@Sendable () -> Void]
        lock.lock()
        if canceled {
            lock.unlock()
            return
        }
        canceled = true
        toRun = handlers
        handlers.removeAll()
        lock.unlock()
        for handler in toRun {
            handler()
        }
    }

    /// 注册取消回调；若已取消则立即同步执行
    func onCancel(_ handler: @escaping @Sendable () -> Void) {
        lock.lock()
        if canceled {
            lock.unlock()
            handler()
            return
        }
        handlers.append(handler)
        lock.unlock()
    }
}

/// 进度节流器：避免视频逐帧（30–60fps）高频轰炸主线程与 SwiftUI 重绘
final class ProgressThrottle: @unchecked Sendable {
    private let lock = NSLock()
    private let minInterval: TimeInterval
    private let minDelta: Double
    private var lastValue: Double = -1
    private var lastTime: CFAbsoluteTime = 0

    init(minInterval: TimeInterval = 0.05, minDelta: Double = 0.005) {
        self.minInterval = minInterval
        self.minDelta = minDelta
    }

    func shouldEmit(_ value: Double) -> Bool {
        let clamped = min(1, max(0, value))
        let now = CFAbsoluteTimeGetCurrent()
        lock.lock()
        defer { lock.unlock() }
        if lastValue < 0 || clamped >= 1.0 || (now - lastTime) >= minInterval || abs(clamped - lastValue) >= minDelta {
            lastValue = clamped
            lastTime = now
            return true
        }
        return false
    }
}
