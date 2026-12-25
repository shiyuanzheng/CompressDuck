import UIKit
import AudioToolbox

/// 触感与音效反馈：缓存 SystemSoundID 避免重复创建导致 CoreAudio 资源泄漏
enum DuckFeedback {
    private static let quackSoundID: SystemSoundID = {
        guard let url = Bundle.main.url(forResource: "duck_quack", withExtension: "caf") else {
            return 1057 // 系统短提示音兜底
        }
        var soundID: SystemSoundID = 0
        let status = AudioServicesCreateSystemSoundID(url as CFURL, &soundID)
        return status == kAudioServicesNoError ? soundID : 1057
    }()

    static func success() {
        UINotificationFeedbackGenerator().notificationOccurred(.success)
        AudioServicesPlaySystemSound(quackSoundID)
    }

    static func failure() {
        UINotificationFeedbackGenerator().notificationOccurred(.error)
    }

    /// 轻触感：选中/切换/按钮按下
    static func light() {
        UIImpactFeedbackGenerator(style: .light).impactOccurred()
    }

    /// 中触感：重要的状态转换（进入压缩、完成一批）
    static func medium() {
        UIImpactFeedbackGenerator(style: .medium).impactOccurred()
    }

    /// 选择变化：细粒度触感
    static func selection() {
        UISelectionFeedbackGenerator().selectionChanged()
    }
}
