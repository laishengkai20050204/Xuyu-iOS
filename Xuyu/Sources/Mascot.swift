import SwiftUI

/// 极简曜石黑白几何 L 徽标：修长利落的建筑线条配双 45° 精密斜切角，无多余装饰。
/// 静止时克制沉静；思考或回复时保持正向轻柔呼吸。
struct Mascot: View {
    var size: CGFloat = 32
    var active: Bool = false

    @Environment(\.accessibilityReduceMotion) private var reduceMotion
    @State private var breathing = false

    var body: some View {
        ArchitecturalLShape()
            .fill(Theme.accent)
            .frame(width: size, height: size)
            .scaleEffect(breathing ? 1.04 : (active && !reduceMotion ? 0.94 : 1.0))
            .opacity(breathing ? 1.0 : (active && !reduceMotion ? 0.42 : 1.0))
            .onAppear { syncAnimation() }
            .onChange(of: active) { _, _ in syncAnimation() }
            .onChange(of: reduceMotion) { _, _ in syncAnimation() }
            .accessibilityHidden(true)
    }

    private func syncAnimation() {
        guard active && !reduceMotion else {
            withAnimation(.easeOut(duration: 0.25)) {
                breathing = false
            }
            return
        }
        breathing = false
        withAnimation(.easeInOut(duration: 1.25).repeatForever(autoreverses: true)) {
            breathing = true
        }
    }
}

/// 与 App 图标同比例的修长双切角建筑 L 矢量轮廓。
struct ArchitecturalLShape: Shape {
    func path(in rect: CGRect) -> Path {
        let s = min(rect.width, rect.height)
        let h = s * 0.84
        let w = h * (0.460 / 0.620)
        let t = h * (0.106 / 0.620)
        let c = t * (0.042 / 0.106)

        // 轻微向右视觉居中补偿，平衡竖笔视觉重心
        let x0 = rect.midX - w * 0.5 + w * 0.04
        let x1 = x0 + w
        let y0 = rect.midY - h * 0.5
        let y1 = y0 + h

        let rMicro = t * (0.012 / 0.106)
        let rInner = t * (0.020 / 0.106)
        let rOuter = t * (0.042 / 0.106)

        var path = Path()
        path.move(to: CGPoint(x: x0, y: y0 + rMicro))
        path.addArc(tangent1End: CGPoint(x: x0, y: y0),
                    tangent2End: CGPoint(x: x0 + t - c, y: y0),
                    radius: rMicro)
        path.addLine(to: CGPoint(x: x0 + t - c, y: y0))
        path.addLine(to: CGPoint(x: x0 + t, y: y0 + c))
        path.addArc(tangent1End: CGPoint(x: x0 + t, y: y1 - t),
                    tangent2End: CGPoint(x: x1 - c, y: y1 - t),
                    radius: rInner)
        path.addLine(to: CGPoint(x: x1 - c, y: y1 - t))
        path.addLine(to: CGPoint(x: x1, y: y1 - t + c))
        path.addArc(tangent1End: CGPoint(x: x1, y: y1),
                    tangent2End: CGPoint(x: x0, y: y1),
                    radius: rMicro)
        path.addArc(tangent1End: CGPoint(x: x0, y: y1),
                    tangent2End: CGPoint(x: x0, y: y0),
                    radius: rOuter)
        path.closeSubpath()
        return path
    }
}
