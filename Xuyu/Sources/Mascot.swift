import SwiftUI

/// 极简几何 L 徽标：建筑感直角折线配右上角精密圆点，统一全应用深海靛青与钛银蓝语言。
/// 静止时沉稳克制；思考或回复时主体保持正向轻柔呼吸，右上角圆点呈微光脉冲。
struct Mascot: View {
    var size: CGFloat = 32
    var active: Bool = false

    @Environment(\.accessibilityReduceMotion) private var reduceMotion
    @State private var breathing = false
    @State private var pulsing = false

    private let heightRatio: CGFloat = 0.84
    private let aspect: CGFloat = 0.56 / 0.66
    private let strokeRatio: CGFloat = 0.145 / 0.66

    var body: some View {
        let h = size * heightRatio
        let w = h * aspect
        let t = h * strokeRatio

        ZStack {
            ArchitecturalLShape()
                .fill(
                    LinearGradient(
                        colors: [Theme.accent, Theme.accentDeep],
                        startPoint: .topLeading,
                        endPoint: .bottomTrailing
                    )
                )

            Circle()
                .fill(Theme.accentGlow)
                .frame(width: t, height: t)
                .scaleEffect(pulsing ? 1.18 : (active && !reduceMotion ? 0.74 : 1.0))
                .opacity(pulsing ? 1.0 : (active && !reduceMotion ? 0.38 : 1.0))
                .offset(x: (w - t) * 0.5, y: -(h - t) * 0.5)
        }
        .frame(width: size, height: size)
        .scaleEffect(breathing ? 1.04 : (active && !reduceMotion ? 0.96 : 1.0))
        .onAppear { syncAnimation() }
        .onChange(of: active) { _, _ in syncAnimation() }
        .onChange(of: reduceMotion) { _, _ in syncAnimation() }
        .accessibilityHidden(true)
    }

    private func syncAnimation() {
        guard active && !reduceMotion else {
            withAnimation(.easeOut(duration: 0.25)) {
                breathing = false
                pulsing = false
            }
            return
        }
        breathing = false
        pulsing = false
        withAnimation(.easeInOut(duration: 1.5).repeatForever(autoreverses: true)) {
            breathing = true
        }
        withAnimation(.easeInOut(duration: 1.05).repeatForever(autoreverses: true)) {
            pulsing = true
        }
    }
}

/// 与 App 图标同比例的极简建筑几何 L 矢量轮廓：外底圆润微切、内拐柔和倒角。
struct ArchitecturalLShape: Shape {
    func path(in rect: CGRect) -> Path {
        let s = min(rect.width, rect.height)
        let h = s * 0.84
        let w = h * (0.56 / 0.66)
        let t = h * (0.145 / 0.66)

        let x0 = rect.midX - w * 0.5
        let x1 = rect.midX + w * 0.5
        let y0 = rect.midY - h * 0.5
        let y1 = rect.midY + h * 0.5

        let rCap = t * 0.22
        let rInner = t * 0.26
        let rOuter = t * 0.72

        var path = Path()
        path.move(to: CGPoint(x: x0, y: y0 + rCap))
        path.addArc(tangent1End: CGPoint(x: x0, y: y0),
                    tangent2End: CGPoint(x: x0 + t, y: y0),
                    radius: rCap)
        path.addArc(tangent1End: CGPoint(x: x0 + t, y: y0),
                    tangent2End: CGPoint(x: x0 + t, y: y1 - t),
                    radius: rCap)
        path.addArc(tangent1End: CGPoint(x: x0 + t, y: y1 - t),
                    tangent2End: CGPoint(x: x1, y: y1 - t),
                    radius: rInner)
        path.addArc(tangent1End: CGPoint(x: x1, y: y1 - t),
                    tangent2End: CGPoint(x: x1, y: y1),
                    radius: rCap)
        path.addArc(tangent1End: CGPoint(x: x1, y: y1),
                    tangent2End: CGPoint(x: x0, y: y1),
                    radius: rCap)
        path.addArc(tangent1End: CGPoint(x: x0, y: y1),
                    tangent2End: CGPoint(x: x0, y: y0),
                    radius: rOuter)
        path.closeSubpath()
        return path
    }
}
