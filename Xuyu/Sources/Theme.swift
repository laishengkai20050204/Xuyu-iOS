import SwiftUI
import UIKit

/// 极简曜石黑白灰（Obsidian & Ivory Monochrome）视觉体系，搭配 iOS 26 原生液态玻璃控制层：
/// 浅色呈纯净纸白与曜石黑，深色呈深邃曜石与象牙白，严格避免玻璃叠玻璃。
enum Theme {
    /// 主强调色：浅色曜石黑（#111113），深色象牙白（#F2F2F0）
    static let accent = dynamic(light: (0.067, 0.067, 0.075), dark: (0.949, 0.949, 0.941))
    /// 实心强调色按钮上的前景色（浅色白字 / 深色黑字，确保极致对比度）
    static let onAccent = dynamic(light: (1.000, 1.000, 1.000), dark: (0.067, 0.067, 0.075))
    /// 强调高对比极值（行内代码与核心强调：#000000 / #FFFFFF）
    static let accentDeep = dynamic(light: (0.000, 0.000, 0.000), dark: (1.000, 1.000, 1.000))
    /// 柔和强调底（#ECECE9 / #242427）
    static let accentSoft = dynamic(light: (0.925, 0.925, 0.914), dark: (0.141, 0.141, 0.153))
    /// 删除警示红（克制纯正的深红：#C83232 / #E54D4D）
    static let destructive = dynamic(light: (0.784, 0.196, 0.196), dark: (0.898, 0.302, 0.302))
    /// 柔和成功绿（低饱和鼠尾草绿，不破坏黑白极简基调）
    static let success = dynamic(light: (0.180, 0.490, 0.357), dark: (0.361, 0.722, 0.541))
    /// 柔和提醒琥珀（低饱和暖琥珀）
    static let warning = dynamic(light: (0.722, 0.478, 0.118), dark: (0.878, 0.643, 0.294))

    private static func dynamic(light: (CGFloat, CGFloat, CGFloat),
                                dark: (CGFloat, CGFloat, CGFloat)) -> Color {
        Color(UIColor { trait in
            let c = trait.userInterfaceStyle == .dark ? dark : light
            return UIColor(red: c.0, green: c.1, blue: c.2, alpha: 1)
        })
    }

    /// 主画布背景：浅色 #FAFAFA 纯净纸白，深色 #0C0C0E 曜石黑
    static let background = dynamic(light: (0.980, 0.980, 0.980), dark: (0.047, 0.047, 0.055))
    /// 左侧抽屉背景：浅色 #F3F3F2，深色 #08080A
    static let sidebar = dynamic(light: (0.953, 0.953, 0.949), dark: (0.031, 0.031, 0.039))
    /// 浮层卡片与表单表面：浅色纯白，深色 #151518
    static let surface = dynamic(light: (1.000, 1.000, 1.000), dark: (0.082, 0.082, 0.094))
    /// 次级表面（工具调用、次级容器）：浅色 #F1F1EF，深色 #1A1A1D
    static let surfaceSubtle = dynamic(light: (0.945, 0.945, 0.937), dark: (0.102, 0.102, 0.114))
    /// 抽屉选中项高亮（#E7E7E4 / #222226）
    static let sidebarActive = dynamic(light: (0.906, 0.906, 0.894), dark: (0.133, 0.133, 0.149))
    /// 用户消息气泡：低调克制的素灰（#EFEFED / #1E1E22）
    static let userBubble = dynamic(light: (0.937, 0.937, 0.929), dark: (0.118, 0.118, 0.133))
    /// 代码块与行内代码底色（#F3F3F1 / #09090B）
    static let codeBlock = dynamic(light: (0.953, 0.953, 0.945), dark: (0.035, 0.035, 0.043))
    /// 代码块顶栏与表格表头底色（#EAEAE7 / #121215）
    static let codeHeader = dynamic(light: (0.918, 0.918, 0.906), dark: (0.071, 0.071, 0.082))
    /// 表格偶数行微弱斑马纹（#F6F6F4 / #111114）
    static let tableStripe = dynamic(light: (0.965, 0.965, 0.957), dark: (0.067, 0.067, 0.078))

    /// 主文字：曜石黑 / 象牙白（#111113 / #F2F2F0）
    static let ink = dynamic(light: (0.067, 0.067, 0.075), dark: (0.949, 0.949, 0.941))
    /// 次级文字（#636366 / #98989D）
    static let secondaryInk = dynamic(light: (0.388, 0.388, 0.400), dark: (0.596, 0.596, 0.616))
    /// 辅助文字（#9A9A9E / #636368）
    static let tertiaryInk = dynamic(light: (0.604, 0.604, 0.620), dark: (0.388, 0.388, 0.408))

    /// 极细分隔线与描边
    static let hairline = Color(UIColor { trait in
        trait.userInterfaceStyle == .dark
            ? UIColor(white: 1.0, alpha: 0.10)
            : UIColor(white: 0.0, alpha: 0.08)
    })

    /// 强调描边（如聚焦时的输入框回退样式）
    static let borderFocus = Color(UIColor { trait in
        trait.userInterfaceStyle == .dark
            ? UIColor(white: 1.0, alpha: 0.28)
            : UIColor(white: 0.0, alpha: 0.24)
    })

    /// 卡片阴影色
    static let shadow = Color(UIColor { trait in
        trait.userInterfaceStyle == .dark
            ? UIColor(white: 0.0, alpha: 0.45)
            : UIColor(white: 0.0, alpha: 0.07)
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

    /// 低版本回退的极简边缘渐隐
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

// MARK: - 全局复用日期格式化器（消除列表滚动每行重复初始化开销）

@MainActor
enum XuyuDateFormatters {
    static let relativeCN: RelativeDateTimeFormatter = {
        let f = RelativeDateTimeFormatter()
        f.locale = Locale(identifier: "zh_CN")
        f.unitsStyle = .short
        return f
    }()

    static let timeHHmm: DateFormatter = {
        let f = DateFormatter()
        f.dateFormat = "HH:mm"
        return f
    }()

    static let monthDayTime: DateFormatter = {
        let f = DateFormatter()
        f.dateFormat = "MM/dd HH:mm"
        return f
    }()

    static let todayTime: DateFormatter = {
        let f = DateFormatter()
        f.dateFormat = "'今天' HH:mm"
        return f
    }()

    static func relativeString(for date: Date) -> String {
        relativeCN.localizedString(for: date, relativeTo: Date())
    }

    static func shortDateTime(for date: Date) -> String {
        Calendar.current.isDateInToday(date) ? timeHHmm.string(from: date) : monthDayTime.string(from: date)
    }

    static func todayOrMonthDayTime(for ts: Double) -> String {
        let d = Date(timeIntervalSince1970: ts)
        return Calendar.current.isDateInToday(d) ? todayTime.string(from: d) : monthDayTime.string(from: d)
    }

    static func monthDayTimeString(for ts: Double) -> String {
        monthDayTime.string(from: Date(timeIntervalSince1970: ts))
    }
}
