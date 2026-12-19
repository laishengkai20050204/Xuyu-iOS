import SwiftUI
import UIKit

/// Claude 风格的暖纸与陶土橘视觉体系：
/// 浅色如温润米白书页，深色如柔和暖炭灰，主色克制使用陶土橘。
enum Theme {
    /// 标志性陶土橘（Terracotta #D97757）
    static let accent = Color(red: 0.851, green: 0.467, blue: 0.341)
    /// 陶土橘按压/深色态（#C6613F）
    static let accentDeep = Color(red: 0.776, green: 0.380, blue: 0.247)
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
    /// 浮层卡片与输入框表面：浅色纯白，深色 #30302E
    static let surface = dynamic(light: (1.000, 1.000, 1.000), dark: (0.188, 0.188, 0.180))
    /// 次级表面（工具调用、搜索框、快捷卡片）：浅色 #F0EEE6，深色 #2D2D2B
    static let surfaceSubtle = dynamic(light: (0.941, 0.933, 0.902), dark: (0.176, 0.176, 0.169))
    /// 抽屉选中项高亮
    static let sidebarActive = dynamic(light: (0.910, 0.902, 0.871), dark: (0.204, 0.204, 0.196))
    /// 用户消息气泡：低调温润的暖米灰（#F0EEE6 / #343431）
    static let userBubble = dynamic(light: (0.941, 0.933, 0.902), dark: (0.204, 0.204, 0.192))
    /// 代码块底色
    static let codeBlock = dynamic(light: (0.953, 0.945, 0.918), dark: (0.110, 0.110, 0.102))
    /// 代码块顶栏底色
    static let codeHeader = dynamic(light: (0.922, 0.914, 0.882), dark: (0.137, 0.137, 0.129))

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

    /// 强调描边（如聚焦时的输入框）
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

/// 轻巧的无框图标按钮，用于顶栏与工具栏
struct ChromeIconButton: View {
    let systemName: String
    var size: CGFloat = 38
    var iconSize: CGFloat = 18
    var badge: Bool = false
    let action: () -> Void

    var body: some View {
        Button(action: action) {
            Image(systemName: systemName)
                .font(.system(size: iconSize, weight: .regular))
                .foregroundStyle(Theme.ink)
                .frame(width: size, height: size)
                .contentShape(Circle())
                .overlay(alignment: .topTrailing) {
                    if badge {
                        Circle()
                            .fill(Theme.accent)
                            .frame(width: 7, height: 7)
                            .offset(x: -7, y: 7)
                    }
                }
        }
        .buttonStyle(PressableStyle(scale: 0.9))
    }
}

extension View {
    /// 与暖纸背景无缝衔接的顶部/底部纯色渐隐
    func paperFade(_ edge: VerticalEdge) -> some View {
        background {
            LinearGradient(
                stops: [
                    .init(color: Theme.background, location: 0.0),
                    .init(color: Theme.background.opacity(0.92), location: 0.72),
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

enum Haptics {
    static func tap() { UIImpactFeedbackGenerator(style: .light).impactOccurred() }
    static func soft() { UIImpactFeedbackGenerator(style: .soft).impactOccurred() }
}
