import SwiftUI
import UIKit

/// 设计令牌：纸面/墨色/鸭黄 —— 所有屏幕共用
enum Duck {
    static let paper = Color(UIColor { trait in
        trait.userInterfaceStyle == .dark
            ? UIColor(red: 0.090, green: 0.082, blue: 0.059, alpha: 1)
            : UIColor(red: 0.969, green: 0.957, blue: 0.925, alpha: 1)
    })
    static let surface = Color(UIColor { trait in
        trait.userInterfaceStyle == .dark
            ? UIColor(red: 0.137, green: 0.125, blue: 0.098, alpha: 1)
            : UIColor.white
    })
    static let ink = Color(UIColor { trait in
        trait.userInterfaceStyle == .dark
            ? UIColor(red: 0.949, green: 0.933, blue: 0.890, alpha: 1)
            : UIColor(red: 0.125, green: 0.106, blue: 0.063, alpha: 1)
    })
    static let muted = Color(UIColor { trait in
        trait.userInterfaceStyle == .dark
            ? UIColor(red: 0.659, green: 0.624, blue: 0.545, alpha: 1)
            : UIColor(red: 0.478, green: 0.447, blue: 0.380, alpha: 1)
    })
    static let hairline = Color(UIColor { trait in
        trait.userInterfaceStyle == .dark
            ? UIColor(red: 0.208, green: 0.188, blue: 0.149, alpha: 1)
            : UIColor(red: 0.906, green: 0.886, blue: 0.831, alpha: 1)
    })
    /// 主操作色：藏青（浅色模式深藏青配白字，深色模式稍亮保证对比）
    static let primary = Color(UIColor { trait in
        trait.userInterfaceStyle == .dark
            ? UIColor(red: 0.33, green: 0.46, blue: 0.66, alpha: 1)   // #5476A8
            : UIColor(red: 0.17, green: 0.30, blue: 0.50, alpha: 1)   // #2B4C80 藏青
    })
    /// 强调色（链接 / tint / 图标强调）：浅色下深藏青、深色下浅蓝，保证两种模式可读
    static let accent = Color(UIColor { trait in
        trait.userInterfaceStyle == .dark
            ? UIColor(red: 0.58, green: 0.71, blue: 0.88, alpha: 1)   // #94B4E0
            : UIColor(red: 0.16, green: 0.32, blue: 0.56, alpha: 1)   // #29528F
    })
    static let green = Color(red: 0.243, green: 0.608, blue: 0.310)
    static let red = Color(red: 0.839, green: 0.271, blue: 0.271)
    static let orange = Color(red: 0.910, green: 0.588, blue: 0.047)
}

/// 按压回弹（鸭子的物理感）：所有可点的主元素使用
/// reduce-motion 时降级为纯透明度变化（无位移动画）
struct SquishButtonStyle: ButtonStyle {
    @Environment(\.accessibilityReduceMotion) private var reduceMotion
    func makeBody(configuration: Configuration) -> some View {
        configuration.label
            .scaleEffect(configuration.isPressed ? 0.97 : 1)
            .opacity(configuration.isPressed ? 0.88 : 1)
            .animation(
                reduceMotion ? nil : .spring(response: 0.28, dampingFraction: 0.6),
                value: configuration.isPressed
            )
    }
}

/// 面卡：只用于"值得独立成块"的内容（进行中任务/提示卡）
struct DuckCardBackground: ViewModifier {
    var cornerRadius: CGFloat = 16
    func body(content: Content) -> some View {
        content.background(
            RoundedRectangle(cornerRadius: cornerRadius, style: .continuous)
                .fill(Duck.surface)
        )
    }
}

extension View {
    func duckCard(cornerRadius: CGFloat = 16) -> some View {
        modifier(DuckCardBackground(cornerRadius: cornerRadius))
    }

    func duckHairline() -> some View {
        Rectangle()
            .fill(Duck.hairline)
            .frame(height: 0.5)
    }
}
