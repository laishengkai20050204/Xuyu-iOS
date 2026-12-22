import SwiftUI
import UIKit

enum RootSidePanel: Equatable {
    case none
    case leftHistory
    case rightSide
}

/// 隔离 120Hz 拖拽状态的抽屉舞台容器：
/// `dragTranslation` 仅存在于本视图内部，手势移动时不会触发 RootView 或三个重型子视图的 body 重算；
/// 配合底层独占 UIPanGestureRecognizer 彻底阻断 ScrollView 并行滚动与滚动条错位。
struct DrawerStageView<Left: View, Center: View, Right: View>: View {
    @Binding var panel: RootSidePanel
    let onPanelCommitted: (RootSidePanel) -> Void
    let onBeginDrag: () -> Void
    let left: Left
    let center: Center
    let right: Right

    @State private var dragTranslation: CGFloat = 0
    @State private var isDragging = false
    @State private var transitionPulse = 0

    init(
        panel: Binding<RootSidePanel>,
        onPanelCommitted: @escaping (RootSidePanel) -> Void,
        onBeginDrag: @escaping () -> Void,
        @ViewBuilder left: () -> Left,
        @ViewBuilder center: () -> Center,
        @ViewBuilder right: () -> Right
    ) {
        self._panel = panel
        self.onPanelCommitted = onPanelCommitted
        self.onBeginDrag = onBeginDrag
        self.left = left()
        self.center = center()
        self.right = right()
    }

    var body: some View {
        GeometryReader { geo in
            let leftWidth = min(geo.size.width * 0.82, 316)
            let rightWidth = min(geo.size.width * 0.88, 360)
            let stageFrame = geo.frame(in: .global)
            let baseOffset: CGFloat = {
                switch panel {
                case .none: return 0
                case .leftHistory: return leftWidth
                case .rightSide: return -rightWidth
                }
            }()
            let rawOffset = baseOffset + dragTranslation
            let clampedOffset: CGFloat = {
                switch panel {
                case .leftHistory: return min(max(rawOffset, 0), leftWidth)
                case .rightSide: return min(max(rawOffset, -rightWidth), 0)
                case .none: return min(max(rawOffset, -rightWidth), leftWidth)
                }
            }()
            let leftProgress = leftWidth > 0 ? max(0, clampedOffset) / leftWidth : 0
            let rightProgress = rightWidth > 0 ? max(0, -clampedOffset) / rightWidth : 0
            let anyProgress = max(leftProgress, rightProgress)

            ZStack(alignment: .leading) {
                left
                    .frame(width: leftWidth)
                    .offset(x: clampedOffset - leftWidth)
                    .allowsHitTesting(panel == .leftHistory && !isDragging)
                    .opacity(leftProgress > 0.001 ? 1 : 0)

                right
                    .frame(width: rightWidth)
                    .offset(x: geo.size.width + clampedOffset)
                    .allowsHitTesting(panel == .rightSide && !isDragging)
                    .opacity(rightProgress > 0.001 ? 1 : 0)

                center
                    .offset(x: clampedOffset)
                    .allowsHitTesting(panel == .none && !isDragging)

                // 轻量化方向渐变边缘阴影（避免对整个 NavigationStack + 液态玻璃逐帧离屏渲染 shadow）
                LinearGradient(
                    colors: [.clear, Color.black.opacity(0.12 * leftProgress)],
                    startPoint: .leading,
                    endPoint: .trailing
                )
                .frame(width: 18)
                .ignoresSafeArea()
                .offset(x: clampedOffset - 18)
                .allowsHitTesting(false)

                LinearGradient(
                    colors: [Color.black.opacity(0.12 * rightProgress), .clear],
                    startPoint: .leading,
                    endPoint: .trailing
                )
                .frame(width: 18)
                .ignoresSafeArea()
                .offset(x: geo.size.width + clampedOffset)
                .allowsHitTesting(false)

                // 常驻轻暗遮罩（不随进度增删视图，拖拽过程零掉帧）
                Color.black
                    .opacity(0.24 * anyProgress)
                    .ignoresSafeArea()
                    .offset(x: clampedOffset)
                    .allowsHitTesting(panel != .none && !isDragging)
                    .onTapGesture {
                        commitPanel(.none, duration: 0.28)
                    }
            }
            .background(
                DrawerPanHost(
                    panel: panel,
                    stageFrame: stageFrame,
                    leftWidth: leftWidth,
                    rightWidth: rightWidth,
                    transitionPulse: transitionPulse,
                    onBegan: {
                        isDragging = true
                        onBeginDrag()
                    },
                    onChanged: { dx in
                        var tx = Transaction()
                        tx.disablesAnimations = true
                        withTransaction(tx) {
                            dragTranslation = dx
                        }
                    },
                    onEnded: { target, duration in
                        isDragging = false
                        commitPanel(target, duration: duration)
                    }
                )
            )
            .onChange(of: panel) { _, _ in
                transitionPulse &+= 1
            }
        }
    }

    private func commitPanel(_ target: RootSidePanel, duration: TimeInterval) {
        onPanelCommitted(target)
        withAnimation(.spring(duration: duration, bounce: 0.0)) {
            panel = target
            dragTranslation = 0
        }
    }
}

// MARK: - 独占水平抽屉手势桥接（阻断 ScrollView 并行滚动与滚动条闪烁/错位）

private final class WeakScrollViewBox {
    weak var view: UIScrollView?
    init(_ view: UIScrollView) { self.view = view }
}

private final class DrawerPanBridgeView: UIView {
    var onWindowChange: ((UIWindow?) -> Void)?

    override init(frame: CGRect) {
        super.init(frame: frame)
        isUserInteractionEnabled = false
        backgroundColor = .clear
    }

    @available(*, unavailable)
    required init?(coder: NSCoder) {
        fatalError("init(coder:) has not been implemented")
    }

    override func willMove(toWindow newWindow: UIWindow?) {
        super.willMove(toWindow: newWindow)
        if newWindow == nil {
            onWindowChange?(nil)
        }
    }

    override func didMoveToWindow() {
        super.didMoveToWindow()
        onWindowChange?(window)
    }
}

private struct DrawerPanHost: UIViewRepresentable {
    let panel: RootSidePanel
    let stageFrame: CGRect
    let leftWidth: CGFloat
    let rightWidth: CGFloat
    let transitionPulse: Int
    let onBegan: () -> Void
    let onChanged: (CGFloat) -> Void
    let onEnded: (RootSidePanel, TimeInterval) -> Void

    func makeCoordinator() -> Coordinator {
        Coordinator()
    }

    func makeUIView(context: Context) -> DrawerPanBridgeView {
        let view = DrawerPanBridgeView()
        let coordinator = context.coordinator
        coordinator.panel = panel
        coordinator.stageFrame = stageFrame
        coordinator.leftWidth = leftWidth
        coordinator.rightWidth = rightWidth
        coordinator.lastTransitionPulse = transitionPulse
        coordinator.onBegan = onBegan
        coordinator.onChanged = onChanged
        coordinator.onEnded = onEnded
        view.onWindowChange = { [weak coordinator, weak view] window in
            guard let coordinator else { return }
            if window == nil {
                coordinator.tearDown()
            } else if let view {
                coordinator.attachIfNeeded(from: view)
            }
        }
        return view
    }

    func updateUIView(_ uiView: DrawerPanBridgeView, context: Context) {
        let coordinator = context.coordinator
        coordinator.panel = panel
        coordinator.stageFrame = stageFrame
        coordinator.leftWidth = leftWidth
        coordinator.rightWidth = rightWidth
        coordinator.onBegan = onBegan
        coordinator.onChanged = onChanged
        coordinator.onEnded = onEnded
        coordinator.attachIfNeeded(from: uiView)

        if coordinator.lastTransitionPulse != transitionPulse {
            coordinator.lastTransitionPulse = transitionPulse
            if !coordinator.isActivelyDragging {
                coordinator.suppressScrollViewsDuringTransition(autoRestoreAfter: 0.32)
            }
        }
    }

    static func dismantleUIView(_ uiView: DrawerPanBridgeView, coordinator: Coordinator) {
        uiView.onWindowChange = nil
        coordinator.tearDown()
    }

    @MainActor
    final class Coordinator: NSObject, UIGestureRecognizerDelegate {
        var panel: RootSidePanel = .none
        var stageFrame: CGRect = .zero
        var leftWidth: CGFloat = 0
        var rightWidth: CGFloat = 0
        var lastTransitionPulse: Int = 0
        var onBegan: (() -> Void)?
        var onChanged: ((CGFloat) -> Void)?
        var onEnded: ((RootSidePanel, TimeInterval) -> Void)?

        private lazy var panGesture: UIPanGestureRecognizer = {
            let gr = UIPanGestureRecognizer(target: self, action: #selector(handlePan(_:)))
            gr.maximumNumberOfTouches = 1
            gr.cancelsTouchesInView = true
            gr.delaysTouchesBegan = false
            gr.delegate = self
            return gr
        }()

        private weak var attachedView: UIView?
        private weak var hostViewController: UIViewController?
        private var isTrackingEligibleTouch = false
        private var startLocalPoint: CGPoint = .zero
        private var crossedThreshold = false
        private var suppressedScrollViews: [ObjectIdentifier: (WeakScrollViewBox, Bool)] = [:]
        private var restoreWorkItem: DispatchWorkItem?

        var isActivelyDragging: Bool {
            panGesture.state == .began || panGesture.state == .changed
        }

        func attachIfNeeded(from bridgeView: UIView) {
            guard bridgeView.window != nil else { return }
            let vc = Self.owningViewController(for: bridgeView)
            let targetView = vc?.view ?? bridgeView.window?.rootViewController?.view
            guard let targetView else { return }
            hostViewController = vc
            if attachedView === targetView {
                return
            }
            if let previous = attachedView {
                previous.removeGestureRecognizer(panGesture)
            }
            targetView.addGestureRecognizer(panGesture)
            attachedView = targetView
        }

        func tearDown() {
            restoreWorkItem?.cancel()
            restoreWorkItem = nil
            restoreScrollIndicatorsNow()
            if let view = attachedView {
                view.removeGestureRecognizer(panGesture)
            }
            attachedView = nil
            hostViewController = nil
            isTrackingEligibleTouch = false
            crossedThreshold = false
        }

        private static func owningViewController(for view: UIView) -> UIViewController? {
            var responder: UIResponder? = view.next
            while let current = responder {
                if let vc = current as? UIViewController {
                    return vc
                }
                responder = current.next
            }
            return nil
        }

        // MARK: - UIGestureRecognizerDelegate

        func gestureRecognizer(_ gestureRecognizer: UIGestureRecognizer, shouldReceive touch: UITouch) -> Bool {
            if panGesture.state == .began || panGesture.state == .changed {
                return false
            }
            isTrackingEligibleTouch = false

            guard let hostView = attachedView,
                  let window = hostView.window,
                  stageFrame.width > 0 else {
                return false
            }
            if let presented = hostViewController?.presentedViewController,
               !presented.isBeingDismissed {
                return false
            }
            guard let touchView = touch.view,
                  touchView.isDescendant(of: hostView),
                  !(touchView is UISlider) else {
                return false
            }

            let windowPoint = touch.location(in: window)
            let localX = windowPoint.x - stageFrame.minX
            let localY = windowPoint.y - stageFrame.minY

            let eligible: Bool
            switch panel {
            case .none:
                eligible = localY >= 0 && localY < stageFrame.height - 115 && (localX < 48 || localX > stageFrame.width - 48)
            case .leftHistory:
                // 抽屉自身宽度 100% 留给内部左滑操作行（置顶/重命名/删除），仅在右侧露出主对话区域划动才关闭抽屉
                eligible = localX >= leftWidth
            case .rightSide:
                eligible = localX <= (stageFrame.width - rightWidth)
            }
            guard eligible else { return false }

            startLocalPoint = CGPoint(x: localX, y: localY)
            isTrackingEligibleTouch = true
            return true
        }

        func gestureRecognizerShouldBegin(_ gestureRecognizer: UIGestureRecognizer) -> Bool {
            guard isTrackingEligibleTouch, let hostView = attachedView else {
                return false
            }
            let velocity = panGesture.velocity(in: hostView)
            let translation = panGesture.translation(in: hostView)
            let useVelocity = hypot(velocity.x, velocity.y) >= 10
            let dx = useVelocity ? velocity.x : translation.x
            let dy = useVelocity ? velocity.y : translation.y

            guard abs(dx) > abs(dy) * 1.25 else {
                isTrackingEligibleTouch = false
                return false
            }

            let validDirection: Bool
            switch panel {
            case .none:
                if startLocalPoint.x < 48 {
                    validDirection = dx > 0
                } else if startLocalPoint.x > stageFrame.width - 48 {
                    validDirection = dx < 0
                } else {
                    validDirection = false
                }
            case .leftHistory:
                validDirection = dx < 0
            case .rightSide:
                validDirection = dx > 0
            }

            guard validDirection else {
                isTrackingEligibleTouch = false
                return false
            }
            return true
        }

        func gestureRecognizer(
            _ gestureRecognizer: UIGestureRecognizer,
            shouldRecognizeSimultaneouslyWith otherGestureRecognizer: UIGestureRecognizer
        ) -> Bool {
            false
        }

        func gestureRecognizer(
            _ gestureRecognizer: UIGestureRecognizer,
            shouldBeRequiredToFailBy otherGestureRecognizer: UIGestureRecognizer
        ) -> Bool {
            guard isTrackingEligibleTouch,
                  let hostView = attachedView,
                  let otherView = otherGestureRecognizer.view,
                  otherGestureRecognizer !== panGesture else {
                return false
            }

            var current: UIView? = otherView
            while let view = current {
                if let scrollView = view as? UIScrollView {
                    if otherGestureRecognizer === scrollView.panGestureRecognizer {
                        return true
                    }
                    if otherGestureRecognizer is UIPanGestureRecognizer {
                        return true
                    }
                    if String(describing: type(of: otherView)).contains("Indicator") {
                        return true
                    }
                    return false
                }
                if view === hostView { break }
                current = view.superview
            }
            return false
        }

        // MARK: - 滚动条抑制与恢复

        func suppressScrollViewsDuringTransition(autoRestoreAfter delay: TimeInterval?) {
            guard let hostView = attachedView else { return }
            walkAndSuppressScrollViews(in: hostView)
            restoreWorkItem?.cancel()
            restoreWorkItem = nil
            if let delay {
                scheduleRestoreScrollIndicators(after: delay)
            }
        }

        private func walkAndSuppressScrollViews(in view: UIView) {
            if let scrollView = view as? UIScrollView {
                if scrollView.isDecelerating {
                    scrollView.setContentOffset(scrollView.contentOffset, animated: false)
                }
                let scrollPan = scrollView.panGestureRecognizer
                if scrollPan.state == .began || scrollPan.state == .changed {
                    scrollPan.isEnabled = false
                    scrollPan.isEnabled = true
                }
                let key = ObjectIdentifier(scrollView)
                if suppressedScrollViews[key] == nil {
                    suppressedScrollViews[key] = (WeakScrollViewBox(scrollView), scrollView.showsVerticalScrollIndicator)
                }
                if scrollView.showsVerticalScrollIndicator {
                    scrollView.showsVerticalScrollIndicator = false
                }
            }
            for subview in view.subviews {
                walkAndSuppressScrollViews(in: subview)
            }
        }

        private func scheduleRestoreScrollIndicators(after delay: TimeInterval) {
            restoreWorkItem?.cancel()
            let item = DispatchWorkItem { [weak self] in
                Task { @MainActor [weak self] in
                    self?.restoreScrollIndicatorsNow()
                }
            }
            restoreWorkItem = item
            DispatchQueue.main.asyncAfter(deadline: .now() + delay, execute: item)
        }

        private func restoreScrollIndicatorsNow() {
            restoreWorkItem = nil
            for (_, entry) in suppressedScrollViews {
                entry.0.view?.showsVerticalScrollIndicator = entry.1
            }
            suppressedScrollViews.removeAll()
        }

        // MARK: - 手势状态机

        @objc private func handlePan(_ pan: UIPanGestureRecognizer) {
            guard let hostView = attachedView else { return }

            switch pan.state {
            case .began:
                crossedThreshold = false
                suppressScrollViewsDuringTransition(autoRestoreAfter: nil)
                pan.setTranslation(.zero, in: hostView)
                onBegan?()

            case .changed:
                let dx = pan.translation(in: hostView).x
                onChanged?(dx)

                switch panel {
                case .none:
                    if startLocalPoint.x < 48, dx > leftWidth * 0.26, !crossedThreshold {
                        crossedThreshold = true
                        Haptics.selection()
                    } else if startLocalPoint.x > stageFrame.width - 48, -dx > rightWidth * 0.24, !crossedThreshold {
                        crossedThreshold = true
                        Haptics.selection()
                    }
                case .leftHistory:
                    if dx < -leftWidth * 0.24, !crossedThreshold {
                        crossedThreshold = true
                        Haptics.selection()
                    }
                case .rightSide:
                    if dx > rightWidth * 0.24, !crossedThreshold {
                        crossedThreshold = true
                        Haptics.selection()
                    }
                }

            case .ended, .cancelled, .failed:
                isTrackingEligibleTouch = false
                let dx = pan.translation(in: hostView).x
                let vx = pan.velocity(in: hostView).x
                let predicted = dx + vx * 0.18
                let target: RootSidePanel

                if pan.state == .ended {
                    switch panel {
                    case .none:
                        if startLocalPoint.x < 48 && (dx > leftWidth * 0.26 || predicted > 220) {
                            target = .leftHistory
                        } else if startLocalPoint.x > stageFrame.width - 48 && (dx < -rightWidth * 0.24 || predicted < -220) {
                            target = .rightSide
                        } else {
                            target = .none
                        }
                    case .leftHistory:
                        if dx < -leftWidth * 0.24 || predicted < -220 {
                            target = .none
                        } else {
                            target = .leftHistory
                        }
                    case .rightSide:
                        if dx > rightWidth * 0.24 || predicted > 220 {
                            target = .none
                        } else {
                            target = .rightSide
                        }
                    }
                } else {
                    target = panel
                }

                let duration: TimeInterval = abs(vx) > 700 ? 0.24 : 0.28
                onEnded?(target, duration)
                scheduleRestoreScrollIndicators(after: duration + 0.04)

            default:
                break
            }
        }
    }
}
