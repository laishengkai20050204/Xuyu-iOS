import SwiftUI

// MARK: - 纯净纸感画布背景（无花哨彩色光斑）

struct AmbientBackground: View {
    var body: some View {
        Theme.background
            .ignoresSafeArea()
            .allowsHitTesting(false)
            .accessibilityHidden(true)
    }
}

// MARK: - 文字上的一道柔光扫过（“正在思考…”）

struct ShimmerModifier: ViewModifier {
    var active: Bool

    func body(content: Content) -> some View {
        if active {
            content.mask {
                TimelineView(.animation(minimumInterval: 1.0 / 30.0)) { ctx in
                    let t = ctx.date.timeIntervalSinceReferenceDate
                    let p = t.truncatingRemainder(dividingBy: 1.8) / 1.8
                    LinearGradient(
                        stops: [
                            .init(color: .black.opacity(0.4), location: 0),
                            .init(color: .black, location: 0.5),
                            .init(color: .black.opacity(0.4), location: 1)
                        ],
                        startPoint: UnitPoint(x: p * 2.6 - 1.3, y: 0.5),
                        endPoint: UnitPoint(x: p * 2.6 - 0.3, y: 0.5)
                    )
                }
            }
        } else {
            content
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
                withAnimation(.easeOut(duration: 0.42).delay(delay)) { shown = true }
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
            .opacity(configuration.isPressed ? 0.85 : 1)
            .animation(.easeOut(duration: 0.16), value: configuration.isPressed)
    }
}

// MARK: - 新消息进场方式

extension AnyTransition {
    static var messageIn: AnyTransition {
        .asymmetric(
            insertion: .move(edge: .bottom).combined(with: .opacity),
            removal: .opacity
        )
    }
}
