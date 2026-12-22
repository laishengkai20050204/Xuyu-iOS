import SwiftUI
import UIKit

// MARK: - 统一左滑浮起胶囊操作行（供对话目录、常驻工件、记忆与定时任务列表共用）

struct SwipeRowAction: Identifiable {
    let id: String
    let title: String
    let icon: String
    let tint: Color
    let foreground: Color
    let role: ButtonRole?
    let handler: () -> Void

    init(
        id: String? = nil,
        title: String,
        icon: String,
        tint: Color,
        foreground: Color? = nil,
        role: ButtonRole? = nil,
        handler: @escaping () -> Void
    ) {
        self.id = id ?? title
        self.title = title
        self.icon = icon
        self.tint = tint
        self.foreground = foreground ?? (role == .destructive ? .white : Theme.onAccent)
        self.role = role
        self.handler = handler
    }
}

/// 零嵌套 UIHostingController + UIKit 方向锁定左滑操作行：
/// - 彻底移除会拦截 ScrollView 竖向滚动的 SwiftUI `simultaneousGesture(DragGesture)`；
/// - 由挂载在最近外层 `UIScrollView` 上的 `UIPanGestureRecognizer` 精确判定方向，
///   任何竖向/斜向滑动第一时间返回 `false`，让列表保持原生满帧 120Hz 滚动；
/// - 仅在明显向左滑动（或已展开时水平滑动）才短暂抑制 `UIScrollView.panGestureRecognizer`；
/// - 通过 `openID` 绑定全局互斥，同一列表一次只展开一行，轻点或滑动其他行自动弹回。
struct SwipeActionRow<Content: View>: View {
    let rowID: String
    @Binding var openID: String?
    var cornerRadius: CGFloat = 12
    var actionWidth: CGFloat = 54
    var actionSpacing: CGFloat = 6
    var leadingGap: CGFloat = 8
    let actions: [SwipeRowAction]
    @ViewBuilder let content: () -> Content

    @State private var offset: CGFloat = 0
    @State private var dragStartOffset: CGFloat = 0
    @State private var crossedSnap = false

    private var revealWidth: CGFloat {
        guard !actions.isEmpty else { return 0 }
        return leadingGap
            + CGFloat(actions.count) * actionWidth
            + CGFloat(max(0, actions.count - 1)) * actionSpacing
    }

    private var isOpen: Bool {
        openID == rowID
    }

    private var revealed: CGFloat {
        max(0, -offset)
    }

    private var progress: CGFloat {
        revealWidth > 0 ? min(revealed / revealWidth, 1.0) : 0
    }

    private var showActions: Bool {
        !actions.isEmpty && (offset < -0.5 || isOpen)
    }

    var body: some View {
        content()
            .overlay {
                if isOpen {
                    Color.clear
                        .contentShape(Rectangle())
                        .onTapGesture {
                            close()
                        }
                }
            }
            .offset(x: offset)
            .background {
                if !actions.isEmpty {
                    SwipeRowPanBridge(
                        isOpen: isOpen,
                        hasActions: !actions.isEmpty,
                        onBegan: {
                            dragStartOffset = offset
                            crossedSnap = isOpen
                            if openID != nil && openID != rowID {
                                openID = nil
                            }
                        },
                        onChanged: { dx in
                            let raw = dragStartOffset + dx
                            let nextOffset: CGFloat
                            if raw > 0 {
                                nextOffset = 0
                            } else if raw < -revealWidth {
                                let extra = -raw - revealWidth
                                nextOffset = -(revealWidth + extra * 0.22)
                            } else {
                                nextOffset = raw
                            }

                            var tx = Transaction()
                            tx.disablesAnimations = true
                            withTransaction(tx) {
                                offset = nextOffset
                            }

                            let pastSnap = -nextOffset >= revealWidth * 0.44
                            if pastSnap != crossedSnap {
                                crossedSnap = pastSnap
                                Haptics.selection()
                            }
                        },
                        onEnded: { dx, vx in
                            let raw = dragStartOffset + dx
                            let shouldOpen: Bool
                            if vx < -220 {
                                shouldOpen = true
                            } else if vx > 220 {
                                shouldOpen = false
                            } else {
                                shouldOpen = -raw >= revealWidth * 0.44
                            }
                            if shouldOpen {
                                open()
                            } else {
                                close()
                            }
                        }
                    )
                }
            }
            .background(alignment: .trailing) {
                if showActions {
                    HStack(spacing: actionSpacing) {
                        ForEach(actions) { action in
                            Button(role: action.role) {
                                Haptics.tap()
                                close()
                                action.handler()
                            } label: {
                                VStack(spacing: 2) {
                                    Image(systemName: action.icon)
                                        .font(.system(size: 13.5, weight: .semibold))
                                    Text(action.title)
                                        .font(.system(size: 10, weight: .medium))
                                        .lineLimit(1)
                                }
                                .foregroundStyle(action.foreground)
                                .frame(width: actionWidth)
                                .frame(maxHeight: .infinity)
                                .background(
                                    action.tint,
                                    in: RoundedRectangle(cornerRadius: cornerRadius, style: .continuous)
                                )
                                .contentShape(RoundedRectangle(cornerRadius: cornerRadius, style: .continuous))
                            }
                            .buttonStyle(PressableStyle(scale: 0.93))
                            .accessibilityLabel(action.title)
                        }
                    }
                    .padding(.vertical, 1)
                    .padding(.leading, leadingGap)
                    .frame(width: revealWidth)
                    .scaleEffect(0.82 + 0.18 * progress, anchor: .trailing)
                    .opacity(min(progress * 1.65, 1))
                    .offset(x: max(0, revealWidth - revealed) * 0.22)
                    .mask {
                        HStack(spacing: 0) {
                            Spacer(minLength: 0)
                            Rectangle().frame(width: revealed)
                        }
                    }
                    .allowsHitTesting(progress > 0.35)
                }
            }
            .onChange(of: openID) { _, newID in
                if newID != rowID && offset != 0 {
                    withAnimation(.spring(response: 0.28, dampingFraction: 0.85)) {
                        offset = 0
                    }
                } else if newID == rowID && abs(offset + revealWidth) > 0.5 {
                    withAnimation(.spring(response: 0.28, dampingFraction: 0.85)) {
                        offset = -revealWidth
                    }
                }
            }
    }

    private func open() {
        openID = rowID
        withAnimation(.spring(response: 0.26, dampingFraction: 0.84)) {
            offset = -revealWidth
        }
    }

    private func close() {
        if openID == rowID {
            openID = nil
        }
        withAnimation(.spring(response: 0.26, dampingFraction: 0.85)) {
            offset = 0
        }
    }
}

// MARK: - 轻量 UIKit 水平方向锁桥接（100% 不抢占 ScrollView 竖向滚动）

private final class SwipeBridgeHostView: UIView {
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

private struct SwipeRowPanBridge: UIViewRepresentable {
    let isOpen: Bool
    let hasActions: Bool
    let onBegan: () -> Void
    let onChanged: (CGFloat) -> Void
    let onEnded: (CGFloat, CGFloat) -> Void

    func makeCoordinator() -> Coordinator {
        Coordinator()
    }

    func makeUIView(context: Context) -> SwipeBridgeHostView {
        let view = SwipeBridgeHostView()
        let coordinator = context.coordinator
        coordinator.bridgeView = view
        coordinator.isOpen = isOpen
        coordinator.hasActions = hasActions
        coordinator.onBegan = onBegan
        coordinator.onChanged = onChanged
        coordinator.onEnded = onEnded
        view.onWindowChange = { [weak coordinator] window in
            guard let coordinator else { return }
            if window == nil {
                coordinator.detach()
            } else {
                coordinator.attachIfNeeded()
            }
        }
        return view
    }

    func updateUIView(_ uiView: SwipeBridgeHostView, context: Context) {
        let coordinator = context.coordinator
        coordinator.bridgeView = uiView
        coordinator.isOpen = isOpen
        coordinator.hasActions = hasActions
        coordinator.onBegan = onBegan
        coordinator.onChanged = onChanged
        coordinator.onEnded = onEnded
        coordinator.attachIfNeeded()
    }

    static func dismantleUIView(_ uiView: SwipeBridgeHostView, coordinator: Coordinator) {
        uiView.onWindowChange = nil
        coordinator.detach()
    }

    @MainActor
    final class Coordinator: NSObject, UIGestureRecognizerDelegate {
        weak var bridgeView: SwipeBridgeHostView?
        var isOpen = false
        var hasActions = false
        var onBegan: (() -> Void)?
        var onChanged: ((CGFloat) -> Void)?
        var onEnded: ((CGFloat, CGFloat) -> Void)?

        private weak var attachedView: UIView?
        private weak var attachedScrollView: UIScrollView?
        private var isTrackingRowTouch = false

        private lazy var panGesture: UIPanGestureRecognizer = {
            let gr = UIPanGestureRecognizer(target: self, action: #selector(handlePan(_:)))
            gr.maximumNumberOfTouches = 1
            gr.cancelsTouchesInView = true
            gr.delaysTouchesBegan = false
            gr.delegate = self
            return gr
        }()

        func attachIfNeeded() {
            guard let bridge = bridgeView, bridge.window != nil else { return }
            let scroll = Self.enclosingScrollView(for: bridge)
            let target: UIView? = scroll ?? bridge.superview
            guard let target else { return }
            attachedScrollView = scroll
            if attachedView === target { return }
            attachedView?.removeGestureRecognizer(panGesture)
            target.addGestureRecognizer(panGesture)
            attachedView = target
        }

        func detach() {
            attachedView?.removeGestureRecognizer(panGesture)
            attachedView = nil
            attachedScrollView = nil
            isTrackingRowTouch = false
        }

        private static func enclosingScrollView(for view: UIView) -> UIScrollView? {
            var cur = view.superview
            while let v = cur {
                if let sv = v as? UIScrollView { return sv }
                cur = v.superview
            }
            return nil
        }

        // MARK: - UIGestureRecognizerDelegate

        func gestureRecognizer(_ gestureRecognizer: UIGestureRecognizer, shouldReceive touch: UITouch) -> Bool {
            isTrackingRowTouch = false
            if let sv = attachedScrollView, sv.isDragging || sv.isDecelerating {
                return false
            }
            guard hasActions,
                  let bridge = bridgeView,
                  bridge.window != nil,
                  bridge.bounds.width > 0,
                  bridge.bounds.height > 0 else {
                return false
            }
            let pt = touch.location(in: bridge)
            guard bridge.bounds.contains(pt) else { return false }
            isTrackingRowTouch = true
            return true
        }

        func gestureRecognizerShouldBegin(_ gestureRecognizer: UIGestureRecognizer) -> Bool {
            guard isTrackingRowTouch, let host = attachedView else { return false }
            let vel = panGesture.velocity(in: host)
            let tr = panGesture.translation(in: host)
            let useVel = hypot(vel.x, vel.y) >= 10
            let dx = useVel ? vel.x : tr.x
            let dy = useVel ? vel.y : tr.y

            // 严格水平方向锁：竖向/斜向滚动直接放行给 UIScrollView，零抢占
            guard abs(dx) > abs(dy) * 1.35 else {
                isTrackingRowTouch = false
                return false
            }
            let validDir = isOpen || dx < 0
            if !validDir {
                isTrackingRowTouch = false
            }
            return validDir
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
            guard isTrackingRowTouch, let scroll = attachedScrollView else { return false }
            return otherGestureRecognizer === scroll.panGestureRecognizer
        }

        @objc private func handlePan(_ pan: UIPanGestureRecognizer) {
            // 使用窗口坐标系（in: nil），避免前景行 offset 移动引起位移抖动
            let dx = pan.translation(in: nil).x
            switch pan.state {
            case .began:
                onBegan?()
                onChanged?(dx)
            case .changed:
                onChanged?(dx)
            case .ended, .cancelled, .failed:
                isTrackingRowTouch = false
                let vx = pan.velocity(in: nil).x
                onEnded?(dx, vx)
            default:
                break
            }
        }
    }
}
