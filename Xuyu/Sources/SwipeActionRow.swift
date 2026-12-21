import SwiftUI
import UIKit

// MARK: - 统一左滑浮起胶囊操作行（供对话目录、常驻工件等列表共用）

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

/// 丝滑 1:1 跟手左滑操作行：
/// - 底层用 UIPanGestureRecognizer 精确锁定水平方向（绝不抢竖向滚动，滑动时零垂直抖动）；
/// - 样式为与卡片同圆角的浮起圆角胶囊按钮，按拖动进度平滑缩放淡入，完全不渗入正文下方；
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

    var body: some View {
        // 前景行内容决定精确自然高度；右侧浮起胶囊放在 .background(alignment: .trailing) 自动贴合行高、绝不撑高
        SwipePanHost(
            isOpen: isOpen,
            onBegan: {
                dragStartOffset = offset
                crossedSnap = isOpen
                if openID != nil && openID != rowID {
                    openID = nil
                }
            },
            onChanged: { dx in
                let raw = dragStartOffset + dx
                if raw > 0 {
                    offset = 0
                } else if raw < -revealWidth {
                    // 超出展开宽度后柔和阻尼回弹，防止误删
                    let extra = -raw - revealWidth
                    offset = -(revealWidth + extra * 0.22)
                } else {
                    offset = raw
                }
                let pastSnap = -offset >= revealWidth * 0.44
                if pastSnap != crossedSnap {
                    crossedSnap = pastSnap
                    Haptics.selection()
                }
            },
            onEnded: { dx, vx in
                let raw = dragStartOffset + dx
                let shouldOpen: Bool
                if vx < -280 {
                    shouldOpen = true
                } else if vx > 280 {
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
        ) {
            content()
                .overlay {
                    // 展开状态下轻点前景行即刻平滑收回，防止误进详情
                    if isOpen {
                        Color.clear
                            .contentShape(Rectangle())
                            .onTapGesture {
                                close()
                            }
                    }
                }
        }
        .offset(x: offset)
        .background(alignment: .trailing) {
            if !actions.isEmpty {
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
                withAnimation(.spring(response: 0.30, dampingFraction: 0.84)) {
                    offset = 0
                }
            } else if newID == rowID && abs(offset + revealWidth) > 0.5 {
                withAnimation(.spring(response: 0.30, dampingFraction: 0.84)) {
                    offset = -revealWidth
                }
            }
        }
    }

    private func open() {
        openID = rowID
        withAnimation(.spring(response: 0.28, dampingFraction: 0.82)) {
            offset = -revealWidth
        }
    }

    private func close() {
        if openID == rowID {
            openID = nil
        }
        withAnimation(.spring(response: 0.28, dampingFraction: 0.84)) {
            offset = 0
        }
    }
}

// MARK: - 水平方向锁定手势宿主（UIHostingController + UIPanGestureRecognizer）

private struct SwipePanHost<Content: View>: UIViewControllerRepresentable {
    let isOpen: Bool
    let onBegan: () -> Void
    let onChanged: (CGFloat) -> Void
    let onEnded: (CGFloat, CGFloat) -> Void
    let content: Content

    init(
        isOpen: Bool,
        onBegan: @escaping () -> Void,
        onChanged: @escaping (CGFloat) -> Void,
        onEnded: @escaping (CGFloat, CGFloat) -> Void,
        @ViewBuilder content: () -> Content
    ) {
        self.isOpen = isOpen
        self.onBegan = onBegan
        self.onChanged = onChanged
        self.onEnded = onEnded
        self.content = content()
    }

    func makeCoordinator() -> Coordinator {
        Coordinator(isOpen: isOpen, onBegan: onBegan, onChanged: onChanged, onEnded: onEnded)
    }

    func makeUIViewController(context: Context) -> UIHostingController<Content> {
        let hc = UIHostingController(rootView: content)
        hc.sizingOptions = .intrinsicContentSize
        hc.view.backgroundColor = .clear
        let pan = UIPanGestureRecognizer(target: context.coordinator, action: #selector(Coordinator.handlePan(_:)))
        pan.delegate = context.coordinator
        pan.cancelsTouchesInView = true
        hc.view.addGestureRecognizer(pan)
        return hc
    }

    func updateUIViewController(_ uiViewController: UIHostingController<Content>, context: Context) {
        uiViewController.rootView = content
        context.coordinator.isOpen = isOpen
        context.coordinator.onBegan = onBegan
        context.coordinator.onChanged = onChanged
        context.coordinator.onEnded = onEnded
    }

    func sizeThatFits(_ proposal: ProposedViewSize, uiViewController: UIHostingController<Content>, context: Context) -> CGSize? {
        let proposedW = proposal.width ?? UIView.layoutFittingExpandedSize.width
        let target = CGSize(width: proposedW, height: UIView.layoutFittingExpandedSize.height)
        let fitted = uiViewController.sizeThatFits(in: target)
        let w = (proposal.width != nil && proposedW.isFinite) ? proposedW : fitted.width
        return CGSize(width: max(w, 1), height: max(ceil(fitted.height), 1))
    }

    final class Coordinator: NSObject, UIGestureRecognizerDelegate {
        var isOpen: Bool
        var onBegan: () -> Void
        var onChanged: (CGFloat) -> Void
        var onEnded: (CGFloat, CGFloat) -> Void

        init(
            isOpen: Bool,
            onBegan: @escaping () -> Void,
            onChanged: @escaping (CGFloat) -> Void,
            onEnded: @escaping (CGFloat, CGFloat) -> Void
        ) {
            self.isOpen = isOpen
            self.onBegan = onBegan
            self.onChanged = onChanged
            self.onEnded = onEnded
        }

        func gestureRecognizerShouldBegin(_ gestureRecognizer: UIGestureRecognizer) -> Bool {
            guard let pan = gestureRecognizer as? UIPanGestureRecognizer else { return false }
            let v = pan.velocity(in: nil)
            // 严格水平方向锁：竖向滚动直接放行给 ScrollView，零抢占
            guard abs(v.x) > abs(v.y) * 1.15 else { return false }
            // 未展开时只响应向左滑；已展开时左右都响应以便顺手收回
            return isOpen || v.x < 0
        }

        func gestureRecognizer(
            _ gestureRecognizer: UIGestureRecognizer,
            shouldRecognizeSimultaneouslyWith otherGestureRecognizer: UIGestureRecognizer
        ) -> Bool {
            false
        }

        @objc func handlePan(_ pan: UIPanGestureRecognizer) {
            // 使用窗口坐标系（in: nil），避免前景行自身 .offset(x:) 移动导致翻译量抖动
            let dx = pan.translation(in: nil).x
            switch pan.state {
            case .began:
                onBegan()
                onChanged(dx)
            case .changed:
                onChanged(dx)
            case .ended, .cancelled, .failed:
                let vx = pan.velocity(in: nil).x
                onEnded(dx, vx)
            default:
                break
            }
        }
    }
}
