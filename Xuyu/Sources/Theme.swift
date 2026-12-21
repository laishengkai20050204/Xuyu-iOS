import SwiftUI
import UIKit

/// 深海靛青与钛银蓝（Deep Indigo & Titanium Slate）视觉体系，搭配 iOS 26 原生液态玻璃控制层：
/// 内容画布保持冷雾白/午夜蓝灰的克制质感，悬浮控制层使用苹果原生 Liquid Glass（严格避免玻璃叠玻璃）。
enum Theme {
    /// 主强调色：深海靛青（#2D5288 / 深色 #4E7EC7）
    static let accent = dynamic(light: (0.176, 0.322, 0.533), dark: (0.306, 0.494, 0.780))
    /// 强调深色态（行内代码、徽标渐变与高对比强调：#1E3A66 / #8CB4F0）
    static let accentDeep = dynamic(light: (0.118, 0.227, 0.400), dark: (0.549, 0.706, 0.941))
    /// 徽标精密圆点高光色（#4F82D1 / #8CB4F0）
    static let accentGlow = dynamic(light: (0.310, 0.510, 0.820), dark: (0.549, 0.706, 0.941))
    /// 浅色柔光底（#E9EFF8 / #1E2B40）
    static let accentSoft = dynamic(light: (0.914, 0.937, 0.973), dark: (0.118, 0.169, 0.251))
    /// 柔和删除警示红（与深海靛青体系协调的克制绯红：#C93B42 / #E55A60）
    static let destructive = dynamic(light: (0.788, 0.231, 0.259), dark: (0.898, 0.353, 0.376))

    private static func dynamic(light: (CGFloat, CGFloat, CGFloat),
                                dark: (CGFloat, CGFloat, CGFloat)) -> Color {
        Color(UIColor { trait in
            let c = trait.userInterfaceStyle == .dark ? dark : light
            return UIColor(red: c.0, green: c.1, blue: c.2, alpha: 1)
        })
    }

    /// 主画布背景：浅色 #F6F8FB 冷雾白，深色 #13161C 午夜蓝灰
    static let background = dynamic(light: (0.965, 0.973, 0.984), dark: (0.075, 0.086, 0.110))
    /// 左侧抽屉背景：浅色 #EEF2F7，深色 #0F1217
    static let sidebar = dynamic(light: (0.933, 0.949, 0.969), dark: (0.059, 0.071, 0.090))
    /// 浮层卡片与表单表面：浅色纯白，深色 #1B2029
    static let surface = dynamic(light: (1.000, 1.000, 1.000), dark: (0.106, 0.125, 0.161))
    /// 次级表面（工具调用、次级容器）：浅色 #EBF0F6，深色 #1F2530
    static let surfaceSubtle = dynamic(light: (0.922, 0.941, 0.965), dark: (0.122, 0.145, 0.188))
    /// 抽屉选中项高亮（#E2E9F2 / #242C3A）
    static let sidebarActive = dynamic(light: (0.886, 0.914, 0.949), dark: (0.141, 0.173, 0.227))
    /// 用户消息气泡：克制清朗的冷雾灰蓝（#E9EFF7 / #222A38）
    static let userBubble = dynamic(light: (0.914, 0.937, 0.969), dark: (0.133, 0.165, 0.220))
    /// 代码块与行内代码底色（#EEF2F7 / #0E1116）
    static let codeBlock = dynamic(light: (0.933, 0.949, 0.969), dark: (0.055, 0.067, 0.086))
    /// 代码块顶栏与表格表头底色（#E5EBF3 / #151A22）
    static let codeHeader = dynamic(light: (0.898, 0.922, 0.953), dark: (0.082, 0.102, 0.133))
    /// 表格偶数行微弱斑马纹（#F2F5FA / #171C24）
    static let tableStripe = dynamic(light: (0.949, 0.961, 0.980), dark: (0.090, 0.110, 0.141))

    /// 主文字：深邃曜蓝黑 / 冷白钛银（#141923 / #ECEFF5）
    static let ink = dynamic(light: (0.078, 0.098, 0.137), dark: (0.925, 0.937, 0.961))
    /// 次级文字（#5B6577 / #99A3B5）
    static let secondaryInk = dynamic(light: (0.357, 0.396, 0.467), dark: (0.600, 0.639, 0.710))
    /// 辅助文字（#8E97A8 / #687387）
    static let tertiaryInk = dynamic(light: (0.557, 0.592, 0.659), dark: (0.408, 0.451, 0.529))

    /// 极细分隔线与描边
    static let hairline = Color(UIColor { trait in
        trait.userInterfaceStyle == .dark
            ? UIColor(red: 0.86, green: 0.91, blue: 1.0, alpha: 0.10)
            : UIColor(red: 0.08, green: 0.12, blue: 0.20, alpha: 0.08)
    })

    /// 强调描边（如聚焦时的输入框回退样式）
    static let borderFocus = Color(UIColor { trait in
        trait.userInterfaceStyle == .dark
            ? UIColor(red: 0.47, green: 0.65, blue: 0.92, alpha: 0.28)
            : UIColor(red: 0.18, green: 0.32, blue: 0.53, alpha: 0.24)
    })

    /// 卡片阴影色
    static let shadow = Color(UIColor { trait in
        trait.userInterfaceStyle == .dark
            ? UIColor(white: 0.0, alpha: 0.38)
            : UIColor(red: 0.06, green: 0.10, blue: 0.18, alpha: 0.08)
    })
}

// MARK: - iOS 26 原生液态玻璃（Liquid Glass）容器与按钮样式

/// iOS 26+ 原生 GlassEffectContainer：用于平级分体式液态玻璃控件（如左+ / 中输入槽 / 右发送钮），
/// 严格平级组合、绝不嵌套，既保留流体质感又 100% 保证系统原生点击灵敏度。
struct AdaptiveGlassContainer<Content: View>: View {
    var spacing: CGFloat = 8
    @ViewBuilder let content: () -> Content

    var body: some View {
        if #available(iOS 26.0, *) {
            GlassEffectContainer(spacing: spacing) {
                content()
            }
        } else {
            content()
        }
    }
}

extension View {
    /// 液态玻璃圆角容器（用于底部一体化输入栏、登录输入框、抽屉设置入口等；严禁再在内部嵌套 .glass 控件）
    @ViewBuilder
    func liquidGlassCard(cornerRadius: CGFloat = 26, focused: Bool = false, interactive: Bool = false) -> some View {
        if #available(iOS 26.0, *) {
            self.glassEffect(
                interactive ? .regular.interactive() : .regular,
                in: RoundedRectangle(cornerRadius: cornerRadius, style: .continuous)
            )
        } else {
            self
                .background(.ultraThinMaterial, in: RoundedRectangle(cornerRadius: cornerRadius, style: .continuous))
                .overlay {
                    RoundedRectangle(cornerRadius: cornerRadius, style: .continuous)
                        .strokeBorder(focused ? Theme.borderFocus : Theme.hairline, lineWidth: 0.9)
                        .allowsHitTesting(false)
                }
                .shadow(color: Theme.shadow, radius: 14, x: 0, y: 4)
        }
    }

    /// 液态玻璃胶囊容器（用于搜索框等非按钮容器）
    @ViewBuilder
    func liquidGlassCapsuleSurface() -> some View {
        if #available(iOS 26.0, *) {
            self.glassEffect(.regular, in: Capsule())
        } else {
            self
                .background(.ultraThinMaterial, in: Capsule())
                .overlay {
                    Capsule().strokeBorder(Theme.hairline, lineWidth: 0.7).allowsHitTesting(false)
                }
        }
    }

    /// 苹果原生 iOS 26 液态玻璃独立按钮样式（直接挂在 Button 上，原生交互弹性与点击零冲突）
    @ViewBuilder
    func liquidGlassButton(prominent: Bool = false, circle: Bool = false) -> some View {
        if #available(iOS 26.0, *) {
            if prominent {
                self
                    .buttonStyle(.glassProminent)
                    .buttonBorderShape(circle ? .circle : .capsule)
                    .tint(Theme.accent)
            } else {
                self
                    .buttonStyle(.glass)
                    .buttonBorderShape(circle ? .circle : .capsule)
            }
        } else {
            if prominent {
                self
                    .background(Theme.accent, in: Capsule())
                    .buttonStyle(PressableStyle(scale: 0.94))
            } else if circle {
                self
                    .background(.ultraThinMaterial, in: Circle())
                    .overlay {
                        Circle().strokeBorder(Theme.hairline, lineWidth: 0.8).allowsHitTesting(false)
                    }
                    .shadow(color: Theme.shadow, radius: 8, y: 3)
                    .buttonStyle(PressableStyle(scale: 0.9))
            } else {
                self
                    .background(.ultraThinMaterial, in: Capsule())
                    .overlay {
                        Capsule().strokeBorder(Theme.hairline, lineWidth: 0.8).allowsHitTesting(false)
                    }
                    .buttonStyle(PressableStyle(scale: 0.94))
            }
        }
    }

    /// iOS 26 原生滚动边缘柔化，让文字从顶栏与底栏液态玻璃下方自然柔隐
    @ViewBuilder
    func softScrollEdge(_ edges: Edge.Set) -> some View {
        if #available(iOS 26.0, *) {
            self.scrollEdgeEffectStyle(.soft, for: edges)
        } else {
            self
        }
    }

    /// 低版本回退的冷雾边缘渐隐
    @ViewBuilder
    func paperFadeFallback(_ edge: VerticalEdge) -> some View {
        if #available(iOS 26.0, *) {
            self
        } else {
            self.background {
                LinearGradient(
                    stops: [
                        .init(color: Theme.background, location: 0.0),
                        .init(color: Theme.background.opacity(0.9), location: 0.7),
                        .init(color: Theme.background.opacity(0.0), location: 1.0)
                    ],
                    startPoint: edge == .top ? .top : .bottom,
                    endPoint: edge == .top ? .bottom : .top
                )
                .ignoresSafeArea()
                .allowsHitTesting(false)
            }
        }
    }
}

// MARK: - 场景化精细触感

enum Haptics {
    static func tap() { UIImpactFeedbackGenerator(style: .light).impactOccurred() }
    static func soft() { UIImpactFeedbackGenerator(style: .soft).impactOccurred() }
    static func send() { UIImpactFeedbackGenerator(style: .rigid).impactOccurred(intensity: 0.65) }
    static func selection() { UISelectionFeedbackGenerator().selectionChanged() }
    static func success() { UINotificationFeedbackGenerator().notificationOccurred(.success) }
}
