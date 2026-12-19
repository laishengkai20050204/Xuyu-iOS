import SwiftUI

/// 暖橘星芒徽标：对标 Claude 的极简放射星形。
/// 静止时温暖沉静；思考或回复时由系统渲染线程轻柔旋转与呼吸，零 CPU 定时重绘。
struct Mascot: View {
    var size: CGFloat = 32
    var active: Bool = false

    @Environment(\.accessibilityReduceMotion) private var reduceMotion
    @State private var spinning = false
    @State private var breathing = false

    var body: some View {
        SparkShape(rays: 10)
            .fill(Theme.accent)
            .frame(width: size, height: size)
            .scaleEffect(breathing ? 1.08 : 0.96)
            .rotationEffect(.degrees(spinning ? 360 : 0))
            .onAppear { syncAnimation() }
            .onChange(of: active) { _, _ in syncAnimation() }
            .onChange(of: reduceMotion) { _, _ in syncAnimation() }
            .accessibilityHidden(true)
    }

    private func syncAnimation() {
        guard active && !reduceMotion else {
            withAnimation(.easeOut(duration: 0.25)) {
                spinning = false
                breathing = false
            }
            return
        }
        spinning = false
        breathing = false
        withAnimation(.linear(duration: 7.2).repeatForever(autoreverses: false)) {
            spinning = true
        }
        withAnimation(.easeInOut(duration: 1.4).repeatForever(autoreverses: true)) {
            breathing = true
        }
    }
}

/// 柔边放射星芒：由若干圆头放射短瓣围绕中心汇合而成。
struct SparkShape: Shape {
    var rays: Int = 10

    func path(in rect: CGRect) -> Path {
        let count = max(rays, 4)
        let cx = rect.midX
        let cy = rect.midY
        let r = min(rect.width, rect.height) * 0.5
        let innerR = r * 0.22
        let rayWidth = r * 0.185

        var path = Path()
        path.addEllipse(in: CGRect(x: cx - innerR, y: cy - innerR, width: innerR * 2, height: innerR * 2))

        for i in 0..<count {
            let angle = (Double(i) / Double(count)) * 2.0 * .pi - .pi / 2.0
            let lengthFactor: CGFloat = (i % 2 == 0) ? 0.98 : 0.84
            let rayLength = r * lengthFactor
            let capsuleRect = CGRect(x: -rayWidth * 0.5, y: -rayLength, width: rayWidth, height: rayLength)
            let capsule = Path(roundedRect: capsuleRect, cornerRadius: rayWidth * 0.5, style: .continuous)
            let transform = CGAffineTransform(translationX: cx, y: cy)
                .rotated(by: CGFloat(angle))
            path.addPath(capsule.applying(transform))
        }
        return path
    }
}
