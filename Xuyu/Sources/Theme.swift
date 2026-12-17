import SwiftUI
import UIKit

enum Theme {
    static let accent = Color(red: 0.357, green: 0.361, blue: 0.902)
    static let accentTeal = Color(red: 0.23, green: 0.65, blue: 0.76)
    static let accentPink = Color(red: 0.93, green: 0.45, blue: 0.62)

    /// 发送按钮、你的消息用的渐变
    static let accentGradient = LinearGradient(colors: [accent, Color(red: 0.42, green: 0.36, blue: 0.95)],
                                               startPoint: .topLeading, endPoint: .bottomTrailing)

    private static func dynamic(light: (CGFloat, CGFloat, CGFloat), dark: (CGFloat, CGFloat, CGFloat)) -> Color {
        Color(UIColor { trait in
            let c = trait.userInterfaceStyle == .dark ? dark : light
            return UIColor(red: c.0, green: c.1, blue: c.2, alpha: 1)
        })
    }

    /// 偏暖的米白背景
    static let background = dynamic(light: (0.976, 0.972, 0.962), dark: (0.067, 0.067, 0.075))
    /// AI 回复的卡片
    static let assistantCard = dynamic(light: (0.933, 0.929, 0.918), dark: (0.133, 0.133, 0.145))
    /// 你发的消息气泡（淡淡的靛蓝）
    static let userBubble = dynamic(light: (0.875, 0.878, 0.988), dark: (0.204, 0.208, 0.420))
    static let codeBlock = dynamic(light: (0.890, 0.886, 0.875), dark: (0.090, 0.090, 0.102))
}

// MARK: - 液态玻璃（iOS 26），旧系统退回到毛玻璃

@available(iOS 26.0, *)
private func makeGlass(tint: Color?, interactive: Bool) -> Glass {
    var g = Glass.regular
    if let tint { g = g.tint(tint) }
    if interactive { g = g.interactive() }
    return g
}

extension View {
    @ViewBuilder
    func glass<S: Shape>(_ shape: S, interactive: Bool = false, tint: Color? = nil) -> some View {
        if #available(iOS 26.0, *) {
            self.glassEffect(makeGlass(tint: tint, interactive: interactive), in: shape)
        } else {
            self
                .background {
                    ZStack {
                        shape.fill(.regularMaterial)
                        if let tint { shape.fill(tint) }
                    }
                }
                .overlay(shape.stroke(Color.primary.opacity(0.08), lineWidth: 0.5))
                .shadow(color: .black.opacity(0.08), radius: 12, y: 4)
        }
    }
}

/// 把几块玻璃放进同一个容器，让它们在 iOS 26 上能互相融合、变形。
struct GlassGroup<Content: View>: View {
    var spacing: CGFloat = 12
    @ViewBuilder var content: Content

    var body: some View {
        if #available(iOS 26.0, *) {
            GlassEffectContainer(spacing: spacing) { content }
        } else {
            content
        }
    }
}

/// 圆形玻璃图标按钮
struct GlassIconButton: View {
    let systemName: String
    var size: CGFloat = 50
    var badge: Bool = false
    let action: () -> Void

    var body: some View {
        Button(action: action) {
            Image(systemName: systemName)
                .font(.system(size: 19, weight: .medium))
                .foregroundStyle(.primary)
                .frame(width: size, height: size)
                .contentShape(Circle())
                .overlay(alignment: .topTrailing) {
                    if badge {
                        Circle().fill(Theme.accent).frame(width: 9, height: 9).offset(x: -10, y: 10)
                    }
                }
        }
        .buttonStyle(.plain)
        .glass(Circle(), interactive: true)
    }
}

extension View {
    /// 让页面顶部、底部有一条渐隐，内容从玻璃按钮下面滑过时更好看。
    func edgeFade(_ edge: VerticalEdge) -> some View {
        background {
            // 一层逐渐变淡的毛玻璃，背景的彩光还能透出来。
            Rectangle()
                .fill(.ultraThinMaterial)
                .mask {
                    LinearGradient(
                        colors: [.black, .black.opacity(0.75), .black.opacity(0)],
                        startPoint: edge == .top ? .top : .bottom,
                        endPoint: edge == .top ? .bottom : .top
                    )
                }
                .ignoresSafeArea()
                .allowsHitTesting(false)
        }
    }
}

enum Haptics {
    static func tap() { UIImpactFeedbackGenerator(style: .light).impactOccurred() }
    static func soft() { UIImpactFeedbackGenerator(style: .soft).impactOccurred() }
}
