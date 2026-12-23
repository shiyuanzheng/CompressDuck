import SwiftUI
import UIKit

/// 设计令牌：暖纸/墨色/藏青为主，鸭黄仅作小面积点缀
enum Duck {
    static let paper = Color(UIColor { trait in
        trait.userInterfaceStyle == .dark
            ? UIColor(red: 0.090, green: 0.082, blue: 0.059, alpha: 1)   // #17150F
            : UIColor(red: 0.969, green: 0.957, blue: 0.925, alpha: 1)   // #F7F4EC
    })
    static let surface = Color(UIColor { trait in
        trait.userInterfaceStyle == .dark
            ? UIColor(red: 0.137, green: 0.125, blue: 0.098, alpha: 1)   // #232019
            : UIColor.white                                               // #FFFFFF
    })
    /// 抬升表面：次级按钮、标签底、占位背景
    static let surfaceRaised = Color(UIColor { trait in
        trait.userInterfaceStyle == .dark
            ? UIColor(red: 0.196, green: 0.180, blue: 0.145, alpha: 1)   // #322E25
            : UIColor(red: 0.941, green: 0.925, blue: 0.882, alpha: 1)   // #F0ECE1
    })
    static let ink = Color(UIColor { trait in
        trait.userInterfaceStyle == .dark
            ? UIColor(red: 0.949, green: 0.933, blue: 0.890, alpha: 1)   // #F2EEE3
            : UIColor(red: 0.125, green: 0.106, blue: 0.063, alpha: 1)   // #201B10
    })
    /// 次要文字：浅色模式下相对 paper/surface 均 ≥ 4.5:1
    static let muted = Color(UIColor { trait in
        trait.userInterfaceStyle == .dark
            ? UIColor(red: 0.671, green: 0.635, blue: 0.569, alpha: 1)   // #ABA291
            : UIColor(red: 0.392, green: 0.361, blue: 0.306, alpha: 1)   // #645C4E
    })
    static let hairline = Color(UIColor { trait in
        trait.userInterfaceStyle == .dark
            ? UIColor(red: 0.235, green: 0.216, blue: 0.173, alpha: 1)   // #3C372C
            : UIColor(red: 0.890, green: 0.867, blue: 0.808, alpha: 1)   // #E3DDCE
    })
    /// 主操作色：藏青（浅色模式深藏青配白字，深色模式稍亮保证对比）
    static let primary = Color(UIColor { trait in
        trait.userInterfaceStyle == .dark
            ? UIColor(red: 0.33, green: 0.46, blue: 0.66, alpha: 1)      // #5476A8
            : UIColor(red: 0.17, green: 0.30, blue: 0.50, alpha: 1)      // #2B4C80 藏青
    })
    /// 强调色（链接 / tint / 图标强调）：浅色下深藏青、深色下浅蓝，保证两种模式可读
    static let accent = Color(UIColor { trait in
        trait.userInterfaceStyle == .dark
            ? UIColor(red: 0.58, green: 0.71, blue: 0.88, alpha: 1)      // #94B4E0
            : UIColor(red: 0.16, green: 0.32, blue: 0.56, alpha: 1)      // #29528F
    })
    /// 品牌点缀色：鸭黄（仅限图标、图表高亮、选中描边/圆点，勿直接作浅底文字或细图标）
    static let duckYellow = Color(UIColor { trait in
        trait.userInterfaceStyle == .dark
            ? UIColor(red: 0.961, green: 0.737, blue: 0.278, alpha: 1)   // #F5BC47
            : UIColor(red: 1.000, green: 0.773, blue: 0.239, alpha: 1)   // #FFC53D
    })
    /// 鸭黄填充上的深墨前景（确保高对比度）
    static let onYellow = Color(red: 0.125, green: 0.106, blue: 0.063)
    /// 语义色（浅色模式下加深以满足文字 AA ≥ 4.5:1）
    static let green = Color(UIColor { trait in
        trait.userInterfaceStyle == .dark
            ? UIColor(red: 0.345, green: 0.722, blue: 0.447, alpha: 1)   // #58B872
            : UIColor(red: 0.122, green: 0.431, blue: 0.208, alpha: 1)   // #1F6E35
    })
    static let red = Color(UIColor { trait in
        trait.userInterfaceStyle == .dark
            ? UIColor(red: 0.910, green: 0.400, blue: 0.400, alpha: 1)   // #E86666
            : UIColor(red: 0.710, green: 0.149, blue: 0.149, alpha: 1)   // #B52626
    })
    static let orange = Color(UIColor { trait in
        trait.userInterfaceStyle == .dark
            ? UIColor(red: 0.941, green: 0.643, blue: 0.196, alpha: 1)   // #F0A432
            : UIColor(red: 0.604, green: 0.353, blue: 0.000, alpha: 1)   // #9A5A00
    })
}

/// 统一动效曲线
enum DuckMotion {
    static let press: Animation = .spring(response: 0.22, dampingFraction: 0.88)
    static let snap: Animation = .easeOut(duration: 0.2)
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
                reduceMotion ? nil : DuckMotion.press,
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
                .overlay(
                    RoundedRectangle(cornerRadius: cornerRadius, style: .continuous)
                        .strokeBorder(Duck.hairline, lineWidth: 0.5)
                )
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

/// 统一签名基线：首页账本、结果汇总、历史统计共用的 44 × 4pt 鸭黄胶囊标尺
struct DuckBaseline: View {
    var color: Color = Duck.duckYellow
    var body: some View {
        Rectangle()
            .fill(color)
            .frame(width: 44, height: 4)
            .clipShape(Capsule())
    }
}
