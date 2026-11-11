import UIKit
import AudioToolbox

/// 压缩完成反馈：成功触感 + 鸭子"嘎"音效（自备音效文件则播，无声效文件时用系统提示音兜底）
enum DuckFeedback {
    static func success() {
        UINotificationFeedbackGenerator().notificationOccurred(.success)

        // 自备音效（可选）：加到 Assets 里名为 duck_quack.caf 的文件即可播放
        if let url = Bundle.main.url(forResource: "duck_quack", withExtension: "caf") {
            var soundID: SystemSoundID = 0
            AudioServicesCreateSystemSoundID(url as CFURL, &soundID)
            AudioServicesPlaySystemSound(soundID)
        } else {
            AudioServicesPlaySystemSound(1057) // 系统短提示音
        }
    }

    static func failure() {
        UINotificationFeedbackGenerator().notificationOccurred(.error)
    }
}

extension DuckFeedback {
    /// 轻触感：选中/切换/按钮按下
    static func light() {
        UIImpactFeedbackGenerator(style: .light).impactOccurred()
    }

    /// 中触感：重要的状态转换（进入压缩、完成一批）
    static func medium() {
        UIImpactFeedbackGenerator(style: .medium).impactOccurred()
    }

    /// 选择变化：True HUD 式的细反馈
    static func selection() {
        UISelectionFeedbackGenerator().selectionChanged()
    }
}
