import SwiftUI
import UIKit

/// 原生 UIKit 长按说话 / 轻点识别层：
/// 避开 SwiftUI DragGesture 与 UITextView 手势竞争，140ms 稳定触发按住说话，
/// 容忍 32pt 手指抖动并支持上滑 44pt 取消。主输入框与临时对话框共用。
struct HoldToTalkOverlay: UIViewRepresentable {
    var onTap: () -> Void
    var onHoldBegan: () -> Void
    var onSlideCancelChanged: (Bool) -> Void
    var onHoldEnded: (Bool) -> Void

    func makeCoordinator() -> Coordinator {
        Coordinator(parent: self)
    }

    func makeUIView(context: Context) -> UIView {
        let view = UIView(frame: .zero)
        view.backgroundColor = .clear
        view.isUserInteractionEnabled = true

        let longPress = UILongPressGestureRecognizer(
            target: context.coordinator,
            action: #selector(Coordinator.handleLongPress(_:))
        )
        longPress.minimumPressDuration = 0.14
        longPress.allowableMovement = 32
        longPress.cancelsTouchesInView = false
        longPress.delegate = context.coordinator

        let tap = UITapGestureRecognizer(
            target: context.coordinator,
            action: #selector(Coordinator.handleTap(_:))
        )
        tap.cancelsTouchesInView = false
        tap.delegate = context.coordinator

        context.coordinator.longPress = longPress
        view.addGestureRecognizer(longPress)
        view.addGestureRecognizer(tap)
        return view
    }

    func updateUIView(_ uiView: UIView, context: Context) {
        context.coordinator.parent = self
    }

    @MainActor
    final class Coordinator: NSObject, UIGestureRecognizerDelegate {
        var parent: HoldToTalkOverlay
        weak var longPress: UILongPressGestureRecognizer?
        private var startY: CGFloat = 0
        private var lastCancel = false

        init(parent: HoldToTalkOverlay) {
            self.parent = parent
        }

        @objc func handleTap(_ gr: UITapGestureRecognizer) {
            guard gr.state == .ended else { return }
            if let lp = longPress, lp.state == .began || lp.state == .changed {
                return
            }
            parent.onTap()
        }

        @objc func handleLongPress(_ gr: UILongPressGestureRecognizer) {
            guard let view = gr.view else { return }
            let y = gr.location(in: view).y
            switch gr.state {
            case .began:
                startY = y
                lastCancel = false
                parent.onHoldBegan()
            case .changed:
                let shouldCancel = (y - startY) < -44
                if shouldCancel != lastCancel {
                    lastCancel = shouldCancel
                    parent.onSlideCancelChanged(shouldCancel)
                }
            case .ended:
                let shouldCancel = (y - startY) < -44 || lastCancel
                lastCancel = false
                parent.onHoldEnded(shouldCancel)
            case .cancelled, .failed:
                lastCancel = false
                parent.onHoldEnded(true)
            default:
                break
            }
        }

        func gestureRecognizer(
            _ gestureRecognizer: UIGestureRecognizer,
            shouldRecognizeSimultaneouslyWith otherGestureRecognizer: UIGestureRecognizer
        ) -> Bool {
            false
        }
    }
}
