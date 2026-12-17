import SwiftUI

// MARK: - 背景：几团很淡的彩色光，慢慢飘动，让玻璃有东西可以折射

struct AmbientBackground: View {
    @Environment(\.colorScheme) private var scheme
    @Environment(\.accessibilityReduceMotion) private var reduceMotion
    @State private var drift = false

    var body: some View {
        GeometryReader { geo in
            let w = geo.size.width, h = geo.size.height
            let strength = scheme == .dark ? 0.22 : 0.13
            ZStack {
                Theme.background
                Circle()
                    .fill(Theme.accent.opacity(strength))
                    .frame(width: w * 1.1, height: w * 1.1)
                    .offset(x: drift ? -w * 0.30 : -w * 0.12, y: drift ? -h * 0.30 : -h * 0.38)
                Circle()
                    .fill(Theme.accentTeal.opacity(strength * 0.9))
                    .frame(width: w * 0.95, height: w * 0.95)
                    .offset(x: drift ? w * 0.34 : w * 0.18, y: drift ? h * 0.10 : -h * 0.02)
                Circle()
                    .fill(Theme.accentPink.opacity(strength * 0.7))
                    .frame(width: w * 0.9, height: w * 0.9)
                    .offset(x: drift ? -w * 0.10 : -w * 0.32, y: drift ? h * 0.42 : h * 0.34)
            }
            .blur(radius: 70)
            .drawingGroup()
        }
        .ignoresSafeArea()
        .allowsHitTesting(false)
        .onAppear {
            guard !reduceMotion else { return }
            withAnimation(.easeInOut(duration: 16).repeatForever(autoreverses: true)) { drift = true }
        }
        .accessibilityHidden(true)
    }
}

// MARK: - 回复时卡片边缘的流光

struct StreamingGlow<S: InsettableShape>: View {
    let shape: S
    var lineWidth: CGFloat = 1.6

    private let colors: [Color] = [Theme.accent, Theme.accentTeal, Theme.accentPink, Theme.accent]

    var body: some View {
        TimelineView(.animation(minimumInterval: 1.0 / 30.0)) { ctx in
            let t = ctx.date.timeIntervalSinceReferenceDate
            let angle = Angle.degrees((t * 120).truncatingRemainder(dividingBy: 360))
            let gradient = AngularGradient(gradient: Gradient(colors: colors), center: .center, angle: angle)
            ZStack {
                shape.strokeBorder(gradient, lineWidth: lineWidth * 3)
                    .blur(radius: 8)
                    .opacity(0.55)
                shape.strokeBorder(gradient, lineWidth: lineWidth)
            }
        }
        .allowsHitTesting(false)
    }
}

// MARK: - 文字上的一道光扫过（“正在思考…”）

struct ShimmerModifier: ViewModifier {
    var active: Bool

    func body(content: Content) -> some View {
        if active {
            content.mask {
                TimelineView(.animation(minimumInterval: 1.0 / 30.0)) { ctx in
                    let t = ctx.date.timeIntervalSinceReferenceDate
                    let p = t.truncatingRemainder(dividingBy: 1.6) / 1.6   // 0...1
                    LinearGradient(
                        stops: [
                            .init(color: .black.opacity(0.35), location: 0),
                            .init(color: .black, location: 0.5),
                            .init(color: .black.opacity(0.35), location: 1)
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

// MARK: - 进场：淡入、上移、去模糊，可以错开时间

struct AppearIn: ViewModifier {
    var delay: Double = 0
    var offset: CGFloat = 14
    @State private var shown = false
    @Environment(\.accessibilityReduceMotion) private var reduceMotion

    func body(content: Content) -> some View {
        content
            .opacity(shown ? 1 : 0)
            .offset(y: shown || reduceMotion ? 0 : offset)
            .blur(radius: shown || reduceMotion ? 0 : 6)
            .onAppear {
                withAnimation(.spring(response: 0.6, dampingFraction: 0.82).delay(delay)) { shown = true }
            }
    }
}

extension View {
    func appearIn(delay: Double = 0, offset: CGFloat = 14) -> some View {
        modifier(AppearIn(delay: delay, offset: offset))
    }
}

// MARK: - 按下时轻轻缩小的按钮样式

struct PressableStyle: ButtonStyle {
    var scale: CGFloat = 0.94

    func makeBody(configuration: Configuration) -> some View {
        configuration.label
            .scaleEffect(configuration.isPressed ? scale : 1)
            .animation(.spring(response: 0.25, dampingFraction: 0.6), value: configuration.isPressed)
    }
}

// MARK: - 新消息的进场方式

extension AnyTransition {
    static var messageIn: AnyTransition {
        .asymmetric(
            insertion: .move(edge: .bottom)
                .combined(with: .opacity)
                .combined(with: .scale(scale: 0.94, anchor: .bottom)),
            removal: .opacity.combined(with: .scale(scale: 0.96))
        )
    }
}
