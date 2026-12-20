import SwiftUI

// MARK: - 纯净纸感画布背景

struct AmbientBackground: View {
    var body: some View {
        Theme.background
            .ignoresSafeArea()
            .allowsHitTesting(false)
            .accessibilityHidden(true)
    }
}

// MARK: - 轻量柔和呼吸光（替代高频 TimelineView，流畅省电）

struct ShimmerModifier: ViewModifier {
    var active: Bool
    @State private var dim = false
    @Environment(\.accessibilityReduceMotion) private var reduceMotion

    func body(content: Content) -> some View {
        content
            .opacity(active && dim && !reduceMotion ? 0.45 : 1.0)
            .onAppear { sync() }
            .onChange(of: active) { _, _ in sync() }
    }

    private func sync() {
        guard active && !reduceMotion else {
            withAnimation(.easeOut(duration: 0.2)) { dim = false }
            return
        }
        dim = false
        withAnimation(.easeInOut(duration: 1.05).repeatForever(autoreverses: true)) {
            dim = true
        }
    }
}

extension View {
    func shimmer(_ active: Bool = true) -> some View { modifier(ShimmerModifier(active: active)) }
}

// MARK: - 进场：淡入、轻移，可错开时间

struct AppearIn: ViewModifier {
    var delay: Double = 0
    var offset: CGFloat = 10
    @State private var shown = false
    @Environment(\.accessibilityReduceMotion) private var reduceMotion

    func body(content: Content) -> some View {
        content
            .opacity(shown ? 1 : 0)
            .offset(y: shown || reduceMotion ? 0 : offset)
            .onAppear {
                withAnimation(.easeOut(duration: 0.38).delay(delay)) { shown = true }
            }
    }
}

extension View {
    func appearIn(delay: Double = 0, offset: CGFloat = 10) -> some View {
        modifier(AppearIn(delay: delay, offset: offset))
    }
}

// MARK: - 按下时轻柔缩放的按钮样式

struct PressableStyle: ButtonStyle {
    var scale: CGFloat = 0.95

    func makeBody(configuration: Configuration) -> some View {
        configuration.label
            .scaleEffect(configuration.isPressed ? scale : 1)
            .opacity(configuration.isPressed ? 0.86 : 1)
            .animation(.snappy(duration: 0.16), value: configuration.isPressed)
    }
}

// MARK: - 发送消息从输入框飞入对话流的丝滑弹簧动画

struct MessageLaunchModifier: ViewModifier {
    let active: Bool
    @State private var settled: Bool
    @Environment(\.accessibilityReduceMotion) private var reduceMotion

    init(active: Bool) {
        self.active = active
        _settled = State(initialValue: !active)
    }

    func body(content: Content) -> some View {
        content
            .opacity(settled || reduceMotion ? 1 : 0.18)
            .scaleEffect(settled || reduceMotion ? 1 : 0.86, anchor: .bottomTrailing)
            .offset(y: settled || reduceMotion ? 0 : 62)
            .onAppear {
                guard active, !settled else { return }
                withAnimation(.spring(response: 0.42, dampingFraction: 0.80)) {
                    settled = true
                }
            }
    }
}

extension View {
    func launchFromInput(_ active: Bool) -> some View {
        modifier(MessageLaunchModifier(active: active))
    }
}

// MARK: - 新消息进场方式（平滑柔和，无重播闪烁）

extension AnyTransition {
    static var messageIn: AnyTransition {
        .asymmetric(
            insertion: .offset(y: 14).combined(with: .opacity),
            removal: .opacity
        )
    }
}
