import SwiftUI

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

/// 纯 SwiftUI 丝滑 120Hz 左滑操作行：
/// - 彻底移除嵌套 UIHostingController，零 sizeThatFits 卡顿，保证 ScrollView 原生满帧滚动；
/// - 严格水平方向锁（abs(dx) > abs(dy) * 1.85），斜向/竖向滑动直接放行给列表；
/// - 右侧浮起圆角胶囊按需挂载（仅在展开或拖动时渲染），大幅降低闲置行视图层级；
/// - 通过 `openID` 绑定全局互斥，同一列表一次只展开一行，轻点或滑动其他行自动弹回。
struct SwipeActionRow<Content: View>: View {
    private enum DragAxis {
        case undecided
        case horizontal
        case vertical
    }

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
    @State private var dragStartDX: CGFloat = 0
    @State private var dragAxis: DragAxis = .undecided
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
            .simultaneousGesture(
                DragGesture(minimumDistance: 16, coordinateSpace: .local)
                    .onChanged { value in
                        let dx = value.translation.width
                        let dy = value.translation.height

                        if dragAxis == .undecided {
                            guard abs(dx) >= 12 || abs(dy) >= 12 else { return }
                            let isHorizontal = abs(dx) > abs(dy) * 1.85
                            let validDir = isOpen || dx < 0
                            if isHorizontal && validDir && !actions.isEmpty {
                                dragAxis = .horizontal
                                dragStartOffset = offset
                                dragStartDX = dx
                                crossedSnap = isOpen
                                if openID != nil && openID != rowID {
                                    openID = nil
                                }
                            } else {
                                dragAxis = .vertical
                                return
                            }
                        }

                        guard dragAxis == .horizontal else { return }
                        let effectiveDX = dx - dragStartDX
                        let raw = dragStartOffset + effectiveDX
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
                    }
                    .onEnded { value in
                        let wasHorizontal = (dragAxis == .horizontal)
                        let effectiveDX = value.translation.width - dragStartDX
                        let predictedDX = value.predictedEndTranslation.width - dragStartDX
                        dragAxis = .undecided
                        dragStartDX = 0
                        guard wasHorizontal else { return }

                        let raw = dragStartOffset + effectiveDX
                        let vxHint = predictedDX - effectiveDX
                        let shouldOpen: Bool
                        if vxHint < -110 {
                            shouldOpen = true
                        } else if vxHint > 110 {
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
