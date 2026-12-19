import SwiftUI

/// 暖橘星芒徽标：对标 Claude 的极简放射星形。
/// 静止时温暖沉静；思考或回复时轻柔旋转与呼吸。
struct Mascot: View {
    var size: CGFloat = 32
    var active: Bool = false

    @Environment(\.accessibilityReduceMotion) private var reduceMotion

    var body: some View {
        Group {
            if active && !reduceMotion {
                TimelineView(.animation(minimumInterval: 1.0 / 30.0)) { ctx in
                    let t = ctx.date.timeIntervalSinceReferenceDate
                    let angle = (t * 48).truncatingRemainder(dividingBy: 360)
                    let pulse = 1.0 + 0.08 * sin(t * 3.8)
                    sparkMark
                        .scaleEffect(pulse)
                        .rotationEffect(.degrees(angle))
                }
            } else {
                sparkMark
            }
        }
        .frame(width: size, height: size)
        .accessibilityHidden(true)
    }

    private var sparkMark: some View {
        SparkShape(rays: 10)
            .fill(Theme.accent)
            .frame(width: size, height: size)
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
        // 中心柔圆，使各瓣自然衔接
        path.addEllipse(in: CGRect(x: cx - innerR, y: cy - innerR, width: innerR * 2, height: innerR * 2))

        for i in 0..<count {
            let angle = (Double(i) / Double(count)) * 2.0 * .pi - .pi / 2.0
            // 交替微调瓣长，营造手工感与有机节奏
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
