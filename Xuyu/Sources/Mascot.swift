import SwiftUI

/// 絮语的小吉祥物：一个圆滚滚的对话气泡，有两只眼睛。回复时会轻轻跳动、眨眼。
struct Mascot: View {
    var size: CGFloat = 34
    var active: Bool = false

    @State private var blink = false
    @State private var bounce = false

    var body: some View {
        ZStack {
            // 回复时身后有一圈柔和的光
            Circle()
                .fill(Theme.accent.opacity(active ? 0.45 : 0))
                .blur(radius: size * 0.32)
                .scaleEffect(active ? (bounce ? 1.35 : 1.1) : 0.8)
                .animation(.easeInOut(duration: 0.45), value: bounce)
                .animation(.easeInOut(duration: 0.4), value: active)
            BubbleShape()
                .fill(LinearGradient(colors: [Theme.accent, Theme.accentTeal],
                                     startPoint: .topLeading, endPoint: .bottomTrailing))
            HStack(spacing: size * 0.18) {
                eye
                eye
            }
            .offset(y: -size * 0.06)
        }
        .frame(width: size, height: size)
        .scaleEffect(bounce ? 1.08 : 1.0)
        .offset(y: bounce ? -1.5 : 0)
        .task(id: active) {
            bounce = false
            guard active else { return }
            while !Task.isCancelled {
                withAnimation(.easeInOut(duration: 0.45)) { bounce.toggle() }
                try? await Task.sleep(nanoseconds: 450_000_000)
            }
            bounce = false
        }
        .task {
            while !Task.isCancelled {
                try? await Task.sleep(nanoseconds: UInt64.random(in: 2_500_000_000...5_000_000_000))
                withAnimation(.easeInOut(duration: 0.08)) { blink = true }
                try? await Task.sleep(nanoseconds: 120_000_000)
                withAnimation(.easeInOut(duration: 0.08)) { blink = false }
            }
        }
        .accessibilityHidden(true)
    }

    private var eye: some View {
        Capsule()
            .fill(.white)
            .frame(width: size * 0.13, height: blink ? size * 0.03 : size * 0.17)
    }
}

/// 圆角气泡 + 左下角的小尾巴
struct BubbleShape: Shape {
    func path(in rect: CGRect) -> Path {
        let w = rect.width, h = rect.height
        var p = Path()
        let body = CGRect(x: 0, y: h * 0.06, width: w, height: h * 0.74)
        p.addRoundedRect(in: body, cornerSize: CGSize(width: h * 0.36, height: h * 0.36), style: .continuous)
        p.move(to: CGPoint(x: w * 0.22, y: h * 0.70))
        p.addLine(to: CGPoint(x: w * 0.16, y: h * 0.98))
        p.addLine(to: CGPoint(x: w * 0.46, y: h * 0.78))
        p.closeSubpath()
        return p
    }
}
