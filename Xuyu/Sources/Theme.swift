import SwiftUI
import UIKit

/// Claude 风格的暖纸与陶土橘视觉体系，搭配 iOS 26 原生液态玻璃控制层：
/// 内容画布保持温润纸感，悬浮按钮与输入栏使用苹果原生 Liquid Glass。
enum Theme {
    /// 标志性陶土橘（Terracotta #D97757）
    static let accent = Color(red: 0.851, green: 0.467, blue: 0.341)
    /// 陶土橘深色态（行内代码与高对比强调）
    static let accentDeep = dynamic(light: (0.710, 0.325, 0.200), dark: (0.910, 0.560, 0.440))
    /// 浅色柔光底
    static let accentSoft = dynamic(light: (0.969, 0.918, 0.894), dark: (0.282, 0.204, 0.176))

    private static func dynamic(light: (CGFloat, CGFloat, CGFloat),
                                dark: (CGFloat, CGFloat, CGFloat)) -> Color {
        Color(UIColor { trait in
            let c = trait.userInterfaceStyle == .dark ? dark : light
            return UIColor(red: c.0, green: c.1, blue: c.2, alpha: 1)
        })
    }

    /// 主画布背景：浅色 #FAF9F5 暖米白，深色 #262624 暖炭灰
    static let background = dynamic(light: (0.980, 0.976, 0.961), dark: (0.149, 0.149, 0.141))
    /// 左侧抽屉背景：浅色 #F4F3EE，深色 #1F1F1D
    static let sidebar = dynamic(light: (0.957, 0.953, 0.933), dark: (0.122, 0.122, 0.114))
    /// 浮层卡片与表单表面：浅色纯白，深色 #30302E
    static let surface = dynamic(light: (1.000, 1.000, 1.000), dark: (0.188, 0.188, 0.180))
    /// 次级表面（工具调用、快捷卡片）：浅色 #F0EEE6，深色 #2D2D2B
    static let surfaceSubtle = dynamic(light: (0.941, 0.933, 0.902), dark: (0.176, 0.176, 0.169))
    /// 抽屉选中项高亮
    static let sidebarActive = dynamic(light: (0.902, 0.894, 0.859), dark: (0.212, 0.212, 0.200))
    /// 用户消息气泡：低调温润的暖米灰（#F0EEE6 / #343431）
    static let userBubble = dynamic(light: (0.941, 0.933, 0.902), dark: (0.204, 0.204, 0.192))
    /// 代码块与行内代码底色
    static let codeBlock = dynamic(light: (0.953, 0.945, 0.918), dark: (0.110, 0.110, 0.102))
    /// 代码块顶栏与表格表头底色
    static let codeHeader = dynamic(light: (0.922, 0.914, 0.882), dark: (0.137, 0.137, 0.129))
    /// 表格偶数行微弱斑马纹
    static let tableStripe = dynamic(light: (0.969, 0.965, 0.945), dark: (0.165, 0.165, 0.157))

    /// 主文字：柔墨黑 / 暖象牙白
    static let ink = dynamic(light: (0.098, 0.094, 0.086), dark: (0.929, 0.925, 0.906))
    /// 次级文字
    static let secondaryInk = dynamic(light: (0.420, 0.412, 0.392), dark: (0.651, 0.639, 0.612))
    /// 辅助文字
    static let tertiaryInk = dynamic(light: (0.612, 0.600, 0.573), dark: (0.467, 0.459, 0.439))

    /// 极细分隔线与描边
    static let hairline = Color(UIColor { trait in
        trait.userInterfaceStyle == .dark
            ? UIColor(white: 1.0, alpha: 0.09)
            : UIColor(white: 0.0, alpha: 0.08)
    })

    /// 强调描边（如聚焦时的输入框回退样式）
    static let borderFocus = Color(UIColor { trait in
        trait.userInterfaceStyle == .dark
            ? UIColor(white: 1.0, alpha: 0.18)
            : UIColor(white: 0.0, alpha: 0.16)
    })

    /// 卡片阴影色
    static let shadow = Color(UIColor { trait in
        trait.userInterfaceStyle == .dark
            ? UIColor(white: 0.0, alpha: 0.32)
            : UIColor(red: 0.12, green: 0.10, blue: 0.08, alpha: 0.07)
    })
}

// MARK: - iOS 26 原生液态玻璃（Liquid Glass）容器与材质适配

/// iOS 26+ 使用原生 GlassEffectContainer，支持玻璃元素融合变形（Morphing）；
/// 低版本透明直出。
struct AdaptiveGlassContainer<Content: View>: View {
    var spacing: CGFloat = 10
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
    /// 液态玻璃圆角卡片（用于底部输入栏、抽屉设置入口等悬浮控制面）
    @ViewBuilder
    func liquidGlassCard(cornerRadius: CGFloat = 26, interactive: Bool = false, focused: Bool = false) -> some View {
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

    /// 液态玻璃胶囊（用于搜索栏、悬浮提示等）
    @ViewBuilder
    func liquidGlassCapsule(tint: Color? = nil, interactive: Bool = true) -> some View {
        if #available(iOS 26.0, *) {
            if let tint {
                self.glassEffect(
                    interactive ? .regular.tint(tint).interactive() : .regular.tint(tint),
                    in: Capsule()
                )
            } else {
                self.glassEffect(
                    interactive ? .regular.interactive() : .regular,
                    in: Capsule()
                )
            }
        } else {
            self
                .background {
                    if let tint {
                        Capsule().fill(tint)
                    } else {
                        Capsule().fill(.ultraThinMaterial)
                    }
                }
                .overlay {
                    if tint == nil {
                        Capsule().strokeBorder(Theme.hairline, lineWidth: 0.7).allowsHitTesting(false)
                    }
                }
        }
    }

    /// 液态玻璃圆钮（用于回到底部、发送、语音、抽屉新建按钮）
    @ViewBuilder
    func liquidGlassCircle(tint: Color? = nil, interactive: Bool = true) -> some View {
        if #available(iOS 26.0, *) {
            if let tint {
                self.glassEffect(
                    interactive ? .regular.tint(tint).interactive() : .regular.tint(tint),
                    in: Circle()
                )
            } else {
                self.glassEffect(
                    interactive ? .regular.interactive() : .regular,
                    in: Circle()
                )
            }
        } else {
            self
                .background {
                    if let tint {
                        Circle().fill(tint)
                    } else {
                        Circle().fill(.ultraThinMaterial)
                    }
                }
                .overlay {
                    if tint == nil {
                        Circle().strokeBorder(Theme.hairline, lineWidth: 0.8).allowsHitTesting(false)
                    }
                }
                .shadow(color: Theme.shadow, radius: 8, y: 3)
        }
    }

    /// iOS 26 液态玻璃形变 ID（与 AdaptiveGlassContainer 配合实现语音/发送融合过渡）
    @ViewBuilder
    func liquidGlassID(_ id: String, in namespace: Namespace.ID) -> some View {
        if #available(iOS 26.0, *) {
            self.glassEffectID(id, in: namespace)
        } else {
            self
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

    /// 低版本回退的暖纸边缘渐隐（iOS 26 已由原生 softScrollEdge + Liquid Glass 接管）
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
