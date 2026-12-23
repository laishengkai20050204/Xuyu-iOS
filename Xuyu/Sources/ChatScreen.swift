import SwiftUI
import UniformTypeIdentifiers

struct ChatScreen: View {
    @Environment(ChatStore.self) private var store
    @Environment(SettingsStore.self) private var settings

    @Binding var draft: String
    @Binding var quotedText: String?
    @Binding var jumpTargetID: String?
    var inputFocused: FocusState<Bool>.Binding
    let hasSideChatActivity: Bool
    let isSideChatRunning: Bool
    let openDrawer: () -> Void
    let openSideChat: (String?) -> Void
    var onOpenRightTab: ((RightPanelTab) -> Void)? = nil
    let openSettings: () -> Void
    let onNewChat: () -> Void

    @State private var renaming = false
    @State private var atBottom = true
    @State private var autoScroll = true
    @State private var newTitle = ""
    @State private var editingMessage: EditingMessageTarget? = nil
    @State private var highlightedStableID: String? = nil
    @State private var selectingText: SelectTextPayload? = nil
    @State private var showWorkspaceFiles = false
    @State private var pendingJumpID: String? = nil
    @State private var isPinningInitialBottom = false
    @State private var pinHopCount = 0
    @State private var activePinConvID: String? = nil
    @State private var pinHopTask: Task<Void, Never>? = nil
    @State private var pinDeadlineTask: Task<Void, Never>? = nil
    @State private var lastDistToBottom: CGFloat = 0

    private var messages: [ChatMessage] { store.current?.messages ?? [] }

    private var hasOtherRunning: Bool {
        store.conversations.contains { $0.running && $0.id != store.currentID }
    }

    private var headerTitle: String {
        if let conv = store.current, !conv.title.isEmpty, conv.title != Conversation.defaultTitle {
            return conv.title
        }
        return "絮语"
    }

    var body: some View {
        NavigationStack {
            ZStack {
                AmbientBackground()

                let viewConvID = store.currentID
                ScrollViewReader { proxy in
                    ScrollView {
                        if messages.isEmpty {
                            EmptyState(
                                configured: settings.isConfigured,
                                activeProject: store.activeProject,
                                onClearProject: { store.activeProjectID = nil },
                                openSettings: openSettings
                            )
                                .frame(maxWidth: .infinity)
                                .containerRelativeFrame(.vertical, alignment: .center)
                                .offset(y: -24)
                                .contentShape(Rectangle())
                                .onTapGesture {
                                    if inputFocused.wrappedValue {
                                        inputFocused.wrappedValue = false
                                    }
                                }
                        } else {
                            LazyVStack(spacing: 22) {
                                ForEach(messages, id: \.stableID) { m in
                                    MessageRow(
                                        message: m,
                                        isLast: m.stableID == messages.last?.stableID,
                                        isStopping: store.stopping.contains(m.id),
                                        animateLaunch: m.role == .user && m.clientID == store.lastSentUserClientID,
                                        isHighlighted: highlightedStableID == m.stableID,
                                        onRetry: store.isBusy ? nil : {
                                            store.retry(assistantMessageID: m.id, config: settings.config)
                                        },
                                        onEditUserMessage: { userMsg in
                                            withAnimation(.snappy(duration: 0.22)) {
                                                let preview = String(userMsg.content.prefix(120)).replacingOccurrences(of: "\n", with: " ")
                                                editingMessage = EditingMessageTarget(id: userMsg.id, preview: preview)
                                                quotedText = nil
                                                draft = userMsg.content
                                            }
                                            Task { @MainActor in
                                                try? await Task.sleep(nanoseconds: 80_000_000)
                                                inputFocused.wrappedValue = true
                                            }
                                        },
                                        onRecallQueued: (m.status == "queued" && m.runID != nil) ? {
                                            store.recallQueued(assistantMessageID: m.id, config: settings.config) { restored in
                                                if draft.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty {
                                                    draft = restored
                                                } else {
                                                    draft += "\n" + restored
                                                }
                                                Haptics.selection()
                                                Task { @MainActor in
                                                    try? await Task.sleep(nanoseconds: 80_000_000)
                                                    inputFocused.wrappedValue = true
                                                }
                                            }
                                        } : nil,
                                        onSendQueuedNow: (m.status == "queued" && m.runID != nil) ? {
                                            store.sendQueuedNow(assistantMessageID: m.id, config: settings.config)
                                        } : nil
                                    )
                                    .equatable()
                                    .id(m.stableID)
                                }
                                Color.clear.frame(height: 18).id("bottom")
                            }
                            .padding(.horizontal, 20)
                            .padding(.top, 10)
                        }
                    }
                    .environment(\.textSelectionActions, TextSelectionActions(
                        onQuote: { snippet in
                            withAnimation(.snappy(duration: 0.22)) {
                                quotedText = snippet
                            }
                            Task { @MainActor in
                                try? await Task.sleep(nanoseconds: 80_000_000)
                                inputFocused.wrappedValue = true
                            }
                        },
                        onSideChat: { snippet in
                            openSideChat(snippet)
                        },
                        onSelectText: { fullText in
                            selectingText = SelectTextPayload(
                                text: fullText,
                                onQuote: { snippet in
                                    withAnimation(.snappy(duration: 0.22)) {
                                        quotedText = snippet
                                    }
                                    Task { @MainActor in
                                        try? await Task.sleep(nanoseconds: 240_000_000)
                                        inputFocused.wrappedValue = true
                                    }
                                },
                                onSideChat: { snippet in
                                    Task { @MainActor in
                                        try? await Task.sleep(nanoseconds: 220_000_000)
                                        openSideChat(snippet)
                                    }
                                }
                            )
                        }
                    ))
                    .softScrollEdge([.top, .bottom])
                    .modifier(ScrollTrackingModifier(
                        atBottom: $atBottom,
                        autoScroll: $autoScroll,
                        suppressAtBottomFlip: isPinningInitialBottom,
                        onMetricsChanged: { dist, contentHeight in
                            lastDistToBottom = dist
                            handleInitialBottomMetrics(
                                dist: dist,
                                contentHeight: contentHeight,
                                proxy: proxy,
                                convID: viewConvID
                            )
                        },
                        onUserScrollBegan: {
                            stopInitialBottomPin()
                        }
                    ))
                    .overlay(alignment: .bottom) {
                        ZStack {
                            if !atBottom && !isPinningInitialBottom && !messages.isEmpty {
                                Button {
                                    Haptics.soft()
                                    autoScroll = true
                                    withAnimation(.easeOut(duration: 0.24)) {
                                        proxy.scrollTo("bottom", anchor: .bottom)
                                    }
                                } label: {
                                    Image(systemName: "arrow.down")
                                        .font(.system(size: 14, weight: .semibold))
                                        .foregroundStyle(Theme.ink)
                                        .frame(width: 24, height: 24)
                                }
                                .liquidGlassButton(prominent: false, circle: true)
                                .padding(.bottom, 12)
                                .transition(.scale(scale: 0.72).combined(with: .opacity))
                                .accessibilityLabel("回到底部")
                            }
                        }
                        .animation(.snappy(duration: 0.22), value: atBottom)
                    }
                    .scrollDismissesKeyboard(.interactively)
                    .refreshable {
                        if let id = store.currentID { await store.reload(id) }
                    }
                    .onChange(of: autoScroll) { _, enabled in
                        if !enabled {
                            stopInitialBottomPin()
                        }
                    }
                    .onChange(of: store.sendPulse) { _, _ in
                        stopInitialBottomPin()
                        autoScroll = true
                        Task { @MainActor in
                            try? await Task.sleep(nanoseconds: 30_000_000)
                            withAnimation(.easeOut(duration: 0.24)) {
                                proxy.scrollTo("bottom", anchor: .bottom)
                            }
                            // 键盘收起动画约 250~300ms，收起后再补一次轻滚动，确保新消息与思考条完整落在输入框上方
                            try? await Task.sleep(nanoseconds: 290_000_000)
                            if autoScroll {
                                withAnimation(.easeOut(duration: 0.22)) {
                                    proxy.scrollTo("bottom", anchor: .bottom)
                                }
                            }
                        }
                    }
                    .onChange(of: store.tracePulse) { _, _ in
                        if autoScroll && !messages.isEmpty {
                            withAnimation(.easeOut(duration: 0.22)) {
                                proxy.scrollTo("bottom", anchor: .bottom)
                            }
                        }
                    }
                    .onChange(of: store.finishPulse) { _, _ in
                        if autoScroll && !messages.isEmpty {
                            withAnimation(.easeOut(duration: 0.25)) {
                                proxy.scrollTo("bottom", anchor: .bottom)
                            }
                        }
                    }
                    .onAppear {
                        atBottom = true
                        autoScroll = true
                        editingMessage = nil
                        if let target = jumpTargetID, !target.isEmpty {
                            jumpTargetID = nil
                            pendingJumpID = target
                            attemptPendingJump(proxy: proxy)
                        } else if !messages.isEmpty {
                            beginInitialBottomPin(proxy: proxy, convID: viewConvID)
                        }
                    }
                    .onDisappear {
                        // 仅当离开的是当前正在贴底的会话时才取消，防止旧 ScrollView 的 onDisappear 误杀新会话的贴底任务
                        if activePinConvID == viewConvID {
                            stopInitialBottomPin()
                        }
                    }
                    .onChange(of: store.current?.loaded ?? false) { _, loaded in
                        guard loaded, pendingJumpID == nil, !messages.isEmpty else { return }
                        autoScroll = true
                        editingMessage = nil
                        beginInitialBottomPin(proxy: proxy, convID: viewConvID)
                    }
                    .onChange(of: messages.isEmpty) { wasEmpty, isEmpty in
                        if wasEmpty && !isEmpty && pendingJumpID == nil && autoScroll {
                            beginInitialBottomPin(proxy: proxy, convID: viewConvID)
                        }
                    }
                    .onChange(of: jumpTargetID) { _, target in
                        guard let target, !target.isEmpty else { return }
                        stopInitialBottomPin()
                        jumpTargetID = nil
                        pendingJumpID = target
                        attemptPendingJump(proxy: proxy)
                    }
                    .onChange(of: messages.count) { _, _ in
                        if pendingJumpID != nil {
                            attemptPendingJump(proxy: proxy)
                        } else if isPinningInitialBottom && !messages.isEmpty {
                            beginInitialBottomPin(proxy: proxy, convID: viewConvID)
                        }
                    }
                }
                .id(viewConvID ?? "__new__")
            }
            .safeAreaInset(edge: .bottom, spacing: 0) {
                InputBar(
                    text: $draft,
                    quotedText: $quotedText,
                    editingMessage: $editingMessage,
                    focused: inputFocused,
                    openSettings: openSettings
                )
                .padding(.horizontal, 14)
                .padding(.top, 6)
                .padding(.bottom, 8)
                .paperFadeFallback(.bottom)
            }
            .navigationBarTitleDisplayMode(.inline)
            .toolbar {
                ToolbarItem(placement: .topBarLeading) {
                    Button {
                        Haptics.tap()
                        openDrawer()
                    } label: {
                        Image(systemName: "line.3.horizontal")
                            .font(.system(size: 17, weight: .regular))
                            .foregroundStyle(Theme.ink)
                            .overlay(alignment: .topTrailing) {
                                if hasOtherRunning {
                                    Circle()
                                        .fill(Theme.accent)
                                        .frame(width: 7, height: 7)
                                        .offset(x: 4, y: -3)
                                }
                            }
                    }
                    .accessibilityLabel("历史对话")
                }

                ToolbarItem(placement: .principal) {
                    Menu {
                        if let cur = store.current {
                            Button {
                                store.togglePin(cur.id)
                            } label: {
                                Label(cur.pinned ? "取消置顶" : "置顶对话", systemImage: cur.pinned ? "pin.slash" : "pin")
                            }
                            Button {
                                newTitle = cur.title
                                renaming = true
                            } label: { Label("重命名对话", systemImage: "pencil") }
                            Button {
                                UIPasteboard.general.string = transcript()
                                Haptics.success()
                            } label: { Label("复制整段对话", systemImage: "doc.on.doc") }
                            Button {
                                if let onOpenRightTab {
                                    onOpenRightTab(.files)
                                } else {
                                    showWorkspaceFiles = true
                                }
                            } label: { Label("本对话文件", systemImage: "folder") }
                            if !messages.isEmpty {
                                ShareLink(
                                    item: markdownDocument(),
                                    preview: SharePreview("\(sanitizedFilename(headerTitle)).md")
                                ) {
                                    Label("导出 Markdown", systemImage: "square.and.arrow.up")
                                }
                            }
                            Divider()
                            Button(role: .destructive) {
                                store.delete(cur.id)
                            } label: { Label("删除这个对话", systemImage: "trash") }
                            Divider()
                        }
                        if !settings.knownModels.isEmpty {
                            ForEach(settings.modelGroups, id: \.0) { group, items in
                                Section(group) {
                                    ForEach(Array(items.prefix(8))) { m in
                                        Button {
                                            Haptics.selection()
                                            settings.model = m.id
                                        } label: {
                                            if m.id == settings.model {
                                                Label(m.label, systemImage: "checkmark")
                                            } else {
                                                Text(m.label)
                                            }
                                        }
                                    }
                                }
                            }
                            Divider()
                        }
                        Button { openSettings() } label: { Label("全部模型和设置", systemImage: "gearshape") }
                    } label: {
                        HStack(spacing: 5) {
                            Text(headerTitle)
                                .font(store.current == nil
                                      ? .system(size: 18, weight: .medium, design: .serif)
                                      : .system(size: 16, weight: .medium))
                                .foregroundStyle(Theme.ink)
                                .lineLimit(1)
                                .truncationMode(.tail)
                            Image(systemName: "chevron.down")
                                .font(.system(size: 9.5, weight: .semibold))
                                .foregroundStyle(Theme.tertiaryInk)
                        }
                        .padding(.horizontal, 8)
                        .padding(.vertical, 5)
                    }
                    .buttonStyle(.plain)
                }

                ToolbarItemGroup(placement: .topBarTrailing) {
                    if !messages.isEmpty {
                        Button {
                            Haptics.selection()
                            onNewChat()
                        } label: {
                            Image(systemName: "square.and.pencil")
                                .font(.system(size: 16, weight: .regular))
                                .foregroundStyle(Theme.ink)
                        }
                        .accessibilityLabel("新建对话")
                    }

                    Button {
                        Haptics.tap()
                        openSideChat(nil)
                    } label: {
                        Image(systemName: "sidebar.trailing")
                            .font(.system(size: 16.5, weight: .regular))
                            .foregroundStyle(Theme.ink)
                            .overlay(alignment: .topTrailing) {
                                if isSideChatRunning {
                                    Circle()
                                        .fill(Theme.accent)
                                        .frame(width: 7.5, height: 7.5)
                                        .shimmer(true)
                                        .offset(x: 4, y: -3)
                                } else if hasSideChatActivity {
                                    Circle()
                                        .fill(Theme.accent)
                                        .frame(width: 7, height: 7)
                                        .offset(x: 4, y: -3)
                                }
                            }
                    }
                    .accessibilityLabel("临时对话")
                }
            }
            .alert("重命名对话", isPresented: $renaming) {
                TextField("标题", text: $newTitle)
                Button("取消", role: .cancel) {}
                Button("保存") {
                    if let id = store.currentID { store.rename(id, to: newTitle) }
                }
            }
            .sheet(item: $selectingText) { payload in
                TextSelectionSheet(payload: payload)
                    .tint(Theme.accent)
                    .preferredColorScheme(settings.appearanceMode.colorScheme)
            }
            .sheet(isPresented: $showWorkspaceFiles) {
                if let convID = store.currentID {
                    WorkspaceFilesSheet(conversationID: convID)
                        .environment(settings)
                        .tint(Theme.accent)
                        .preferredColorScheme(settings.appearanceMode.colorScheme)
                }
            }
        }
    }

    /// 闭环无动画贴底：针对 LazyVStack 离屏行高度估算偏小导致单次 scrollTo 停在中间的问题，
    /// 结合 onScrollGeometryChange 真实距底距离迭代无动画逼近至底部（最多 10 跳 / 850ms 硬上限，用户触碰立刻终止，零振荡）。
    private func beginInitialBottomPin(proxy: ScrollViewProxy, convID: String?) {
        pinHopTask?.cancel()
        pinDeadlineTask?.cancel()
        activePinConvID = convID
        isPinningInitialBottom = true
        pinHopCount = 0
        atBottom = true
        autoScroll = true

        // 首帧与次帧无动画跳底，触发 LazyVStack 实例化尾部消息并回报真实 contentSize
        pinHopTask = Task { @MainActor in
            jumpToBottomWithoutAnimation(proxy: proxy)
            try? await Task.sleep(nanoseconds: 35_000_000)
            guard !Task.isCancelled,
                  isPinningInitialBottom,
                  activePinConvID == convID,
                  store.currentID == convID,
                  pendingJumpID == nil,
                  !messages.isEmpty else { return }
            jumpToBottomWithoutAnimation(proxy: proxy)

            // iOS 17 兜底（无 onScrollGeometryChange 时再补两次渐进落底）
            if #unavailable(iOS 18.0) {
                for delayMs in [110, 260] {
                    try? await Task.sleep(nanoseconds: UInt64(delayMs) * 1_000_000)
                    guard !Task.isCancelled, isPinningInitialBottom, activePinConvID == convID else { return }
                    jumpToBottomWithoutAnimation(proxy: proxy)
                }
            }
        }

        schedulePinDeadline(afterMs: 850, convID: convID)
    }

    private func handleInitialBottomMetrics(dist: CGFloat, contentHeight: CGFloat, proxy: ScrollViewProxy, convID: String?) {
        guard isPinningInitialBottom,
              activePinConvID == convID,
              store.currentID == convID,
              pendingJumpID == nil,
              !messages.isEmpty else { return }

        guard contentHeight > 40 else { return }

        if dist <= 16 {
            // 已稳稳贴底：给图片 / 内联卡片留 240ms 静默观察期，若无继续撑高则自动结束贴底窗
            schedulePinDeadline(afterMs: 240, convID: convID)
            return
        }

        guard pinHopCount < 10 else {
            stopInitialBottomPin()
            return
        }
        pinHopCount += 1
        pinHopTask?.cancel()
        pinHopTask = Task { @MainActor in
            // 隔一帧再跳，避免被 SwiftUI 与同一布局周期内的上一次 scrollTo 合并忽略
            try? await Task.sleep(nanoseconds: 16_000_000)
            guard !Task.isCancelled,
                  isPinningInitialBottom,
                  activePinConvID == convID,
                  store.currentID == convID,
                  pendingJumpID == nil,
                  !messages.isEmpty else { return }
            jumpToBottomWithoutAnimation(proxy: proxy)
        }
    }

    private func schedulePinDeadline(afterMs: UInt64, convID: String?) {
        pinDeadlineTask?.cancel()
        pinDeadlineTask = Task { @MainActor in
            try? await Task.sleep(nanoseconds: afterMs * 1_000_000)
            guard !Task.isCancelled, activePinConvID == convID else { return }
            stopInitialBottomPin()
        }
    }

    private func stopInitialBottomPin() {
        pinHopTask?.cancel()
        pinHopTask = nil
        pinDeadlineTask?.cancel()
        pinDeadlineTask = nil
        if isPinningInitialBottom {
            isPinningInitialBottom = false
            atBottom = lastDistToBottom <= 80
        }
    }

    private func jumpToBottomWithoutAnimation(proxy: ScrollViewProxy) {
        var tx = Transaction()
        tx.disablesAnimations = true
        withTransaction(tx) {
            proxy.scrollTo("bottom", anchor: .bottom)
        }
    }

    private func attemptPendingJump(proxy: ScrollViewProxy) {
        guard let target = pendingJumpID, !target.isEmpty else { return }
        guard let hit = messages.first(where: { $0.stableID == target || $0.id == target }) else { return }
        let dest = hit.stableID
        pendingJumpID = nil
        autoScroll = false
        Task { @MainActor in
            try? await Task.sleep(nanoseconds: 40_000_000)
            withAnimation(.spring(response: 0.36, dampingFraction: 0.86)) {
                proxy.scrollTo(dest, anchor: .top)
            }
            highlightedStableID = dest
            try? await Task.sleep(nanoseconds: 1_200_000_000)
            if highlightedStableID == dest {
                withAnimation(.easeOut(duration: 0.35)) {
                    highlightedStableID = nil
                }
            }
        }
    }

    private func transcript() -> String {
        messages.map { ($0.role == .user ? "我：" : "AI：") + $0.content.hiddenStripped }.joined(separator: "\n\n")
    }

    private func sanitizedFilename(_ raw: String) -> String {
        let invalid = CharacterSet(charactersIn: "/\\:*?\"<>|\n\r\t")
        let cleaned = raw.components(separatedBy: invalid).joined(separator: "_").trimmingCharacters(in: .whitespacesAndNewlines)
        return cleaned.isEmpty ? "xuyu-chat" : String(cleaned.prefix(48))
    }

    private func markdownDocument() -> MarkdownExportDocument {
        var lines: [String] = ["# \(headerTitle)", ""]
        for m in messages {
            let body = m.content.hiddenStripped.trimmingCharacters(in: .whitespacesAndNewlines)
            guard !body.isEmpty else { continue }
            lines.append(m.role == .user ? "## 我" : "## 絮语")
            lines.append("")
            lines.append(body)
            lines.append("")
        }
        return MarkdownExportDocument(
            filename: "\(sanitizedFilename(headerTitle)).md",
            content: lines.joined(separator: "\n")
        )
    }
}

struct MarkdownExportDocument: Transferable {
    let filename: String
    let content: String

    static var transferRepresentation: some TransferRepresentation {
        FileRepresentation(exportedContentType: .plainText) { doc in
            let url = FileManager.default.temporaryDirectory.appendingPathComponent(doc.filename)
            try doc.content.write(to: url, atomically: true, encoding: .utf8)
            return SentTransferredFile(url)
        }
    }
}

struct EmptyState: View {
    let configured: Bool
    var activeProject: ProjectItem? = nil
    var onClearProject: (() -> Void)? = nil
    let openSettings: () -> Void

    private var greeting: String {
        let h = Calendar.current.component(.hour, from: Date())
        switch h {
        case 5..<11: return "早上好，聊点什么？"
        case 11..<14: return "午安，想聊些什么？"
        case 14..<18: return "下午好，有什么想问的？"
        case 18..<23: return "晚上好，今晚聊点什么？"
        default: return "夜深了，还在想事情？"
        }
    }

    var body: some View {
        VStack(spacing: 18) {
            Mascot(size: 54)
                .appearIn(delay: 0.0, offset: 6)

            Text(greeting)
                .font(.system(size: 28, weight: .regular, design: .serif))
                .foregroundStyle(Theme.ink)
                .multilineTextAlignment(.center)
                .appearIn(delay: 0.05)

            if let proj = activeProject {
                HStack(spacing: 7) {
                    Image(systemName: proj.safeIcon)
                        .font(.system(size: 12, weight: .medium))
                        .foregroundStyle(Theme.ink)
                    Text("项目：\(proj.name)")
                        .font(.system(size: 13, weight: .medium))
                        .foregroundStyle(Theme.ink)
                    if let onClearProject {
                        Button {
                            Haptics.tap()
                            onClearProject()
                        } label: {
                            Image(systemName: "xmark.circle.fill")
                                .font(.system(size: 13.5))
                                .foregroundStyle(Theme.tertiaryInk)
                        }
                        .buttonStyle(.plain)
                    }
                }
                .padding(.horizontal, 12)
                .padding(.vertical, 6)
                .background(Theme.surface, in: Capsule())
                .overlay {
                    Capsule().strokeBorder(Theme.hairline, lineWidth: 0.8)
                }
                .appearIn(delay: 0.08)
            }

            if !configured {
                Button(action: openSettings) {
                    Text("去设置选择模型")
                        .font(.subheadline.weight(.semibold))
                        .foregroundStyle(Theme.onAccent)
                        .padding(.horizontal, 12)
                        .padding(.vertical, 6)
                }
                .liquidGlassButton(prominent: true, circle: false)
                .appearIn(delay: 0.12)
            }
        }
        .padding(.horizontal, 24)
    }
}

private struct ScrollBottomMetrics: Equatable {
    let distToBottom: CGFloat
    let contentHeight: CGFloat
}

struct ScrollTrackingModifier: ViewModifier {
    @Binding var atBottom: Bool
    @Binding var autoScroll: Bool
    var suppressAtBottomFlip: Bool = false
    var onMetricsChanged: ((_ distToBottom: CGFloat, _ contentHeight: CGFloat) -> Void)? = nil
    var onUserScrollBegan: (() -> Void)? = nil
    @State private var userInteracting = false

    func body(content: Content) -> some View {
        if #available(iOS 18.0, *) {
            content
                .onScrollGeometryChange(for: ScrollBottomMetrics.self) { geo in
                    let quantizedH = (geo.contentSize.height / 8).rounded() * 8
                    if geo.contentSize.height <= geo.visibleRect.height + 24 {
                        return ScrollBottomMetrics(distToBottom: 0, contentHeight: quantizedH)
                    }
                    let dist = max(0, geo.contentSize.height - geo.visibleRect.maxY)
                    return ScrollBottomMetrics(
                        distToBottom: (dist / 8).rounded() * 8,
                        contentHeight: quantizedH
                    )
                } action: { _, metrics in
                    let dist = metrics.distToBottom
                    onMetricsChanged?(dist, metrics.contentHeight)

                    if suppressAtBottomFlip {
                        return
                    }
                    // 滞回阈值（离开 >140pt，回到底部 <48pt），彻底杜绝临界线附近反复翻转
                    let nextAtBottom: Bool
                    if atBottom {
                        nextAtBottom = dist <= 140
                    } else {
                        nextAtBottom = dist <= 48
                    }
                    if nextAtBottom != atBottom {
                        atBottom = nextAtBottom
                    }
                    if nextAtBottom {
                        if !autoScroll { autoScroll = true }
                    } else if userInteracting {
                        if autoScroll { autoScroll = false }
                    }
                }
                .onScrollPhaseChange { _, newPhase in
                    let interacting = (newPhase == .interacting || newPhase == .tracking)
                    if interacting && !userInteracting {
                        onUserScrollBegan?()
                    }
                    userInteracting = interacting
                    if userInteracting && !atBottom {
                        autoScroll = false
                    }
                }
        } else {
            content
        }
    }
}
