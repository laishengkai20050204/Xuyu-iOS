import SwiftUI
import UniformTypeIdentifiers

struct ChatScreen: View {
    @Environment(ChatStore.self) private var store
    @Environment(SettingsStore.self) private var settings

    @Binding var draft: String
    @Binding var quotedText: String?
    @Binding var jumpTargetID: String?
    var inputFocused: Binding<Bool>
    let hasSideChatActivity: Bool
    let isSideChatRunning: Bool
    let openDrawer: () -> Void
    let openSideChat: (String?) -> Void
    var onOpenRightTab: ((RightPanelTab) -> Void)? = nil
    let openSettings: () -> Void
    let onNewChat: () -> Void

    @State private var renaming = false
    @State private var newTitle = ""
    @State private var editingMessage: EditingMessageTarget? = nil
    @State private var selectingText: SelectTextPayload? = nil
    @State private var showWorkspaceFiles = false
    @State private var showVoiceCall = false
    @State private var voiceManager = VoiceCallManager()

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

                if messages.isEmpty {
                    if let cur = store.current, !cur.loaded, store.syncError == nil {
                        ProgressView()
                            .tint(Theme.secondaryInk)
                            .frame(maxWidth: .infinity, maxHeight: .infinity)
                    } else {
                        EmptyState(
                            configured: settings.isConfigured,
                            activeProject: store.activeProject,
                            onClearProject: { store.activeProjectID = nil },
                            openSettings: openSettings
                        )
                        .frame(maxWidth: .infinity, maxHeight: .infinity)
                        .offset(y: -24)
                        .contentShape(Rectangle())
                        .onTapGesture {
                            if inputFocused.wrappedValue {
                                inputFocused.wrappedValue = false
                            }
                        }
                    }
                } else {
                    ChatMessagesScrollView(
                        convID: store.currentID ?? "__new__",
                        messages: messages,
                        stopping: store.stopping,
                        lastSentUserClientID: store.lastSentUserClientID,
                        isBusy: store.isBusy,
                        sendPulse: store.sendPulse,
                        tracePulse: store.tracePulse,
                        finishPulse: store.finishPulse,
                        jumpTargetID: $jumpTargetID,
                        onRetry: { msgID in
                            store.retry(assistantMessageID: msgID, config: settings.config)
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
                        onRecallQueued: { msgID in
                            store.recallQueued(assistantMessageID: msgID, config: settings.config) { restored in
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
                        },
                        onSendQueuedNow: { msgID in
                            store.sendQueuedNow(assistantMessageID: msgID, config: settings.config)
                        },
                        onReload: {
                            if let id = store.currentID { await store.reload(id) }
                        }
                    )
                    .id(store.currentID ?? "__new__")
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
                }
            }
            .onChange(of: store.currentID) { _, _ in
                editingMessage = nil
            }
            .safeAreaInset(edge: .top, spacing: 0) {
                if PhoneMediaPlayer.shared.currentTrack != nil {
                    PhoneMediaMiniBar()
                        .padding(.horizontal, 12)
                        .padding(.top, 6)
                        .padding(.bottom, 4)
                        .transition(.move(edge: .top).combined(with: .opacity))
                }
            }
            .animation(.easeOut(duration: 0.2), value: PhoneMediaPlayer.shared.currentTrack != nil)
            .safeAreaInset(edge: .bottom, spacing: 0) {
                bottomInputArea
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
            .fullScreenCover(isPresented: $showVoiceCall) {
                VoiceCallView(
                    manager: voiceManager,
                    onMinimize: { showVoiceCall = false },
                    onHangUp: {
                        voiceManager.endCall()
                        showVoiceCall = false
                    }
                )
                .environment(store)
                .environment(settings)
                .tint(Theme.accent)
                .preferredColorScheme(settings.appearanceMode.colorScheme)
            }
            .sheet(isPresented: Binding(
                get: { !showVoiceCall && PhoneMediaPlayer.shared.showSheet },
                set: { PhoneMediaPlayer.shared.showSheet = $0 }
            )) {
                NowPlayingSheet()
                    .tint(Theme.accent)
                    .preferredColorScheme(settings.appearanceMode.colorScheme)
                    .presentationDetents([.medium, .large])
                    .presentationDragIndicator(.visible)
            }
        }
    }

    private var bottomInputArea: some View {
        let showMiniBar = voiceManager.isCallActive && !showVoiceCall
        return VStack(spacing: 8) {
            if showMiniBar {
                VoiceCallMiniBar(
                    manager: voiceManager,
                    onExpand: { showVoiceCall = true },
                    onHangUp: { voiceManager.endCall() }
                )
                .padding(.horizontal, 14)
                .transition(.move(edge: .bottom).combined(with: .opacity))
            }

            InputBar(
                text: $draft,
                quotedText: $quotedText,
                editingMessage: $editingMessage,
                focused: inputFocused,
                openSettings: openSettings,
                onOpenVoiceCall: {
                    if !voiceManager.isCallActive {
                        voiceManager.start(store: store, settings: settings)
                    }
                    showVoiceCall = true
                }
            )
            .padding(.horizontal, 14)
            .padding(.top, showMiniBar ? 0 : 6)
            .padding(.bottom, 8)
        }
        .animation(.easeOut(duration: 0.2), value: showMiniBar)
        .paperFadeFallback(.bottom)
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

// MARK: - 独立消息滚动视图（尾部窗口非懒加载 VStack：首帧精确贴底 + 零振荡 + 120Hz 零重绘）

private struct ChatMessagesScrollView: View {
    let convID: String
    let messages: [ChatMessage]
    let stopping: Set<String>
    let lastSentUserClientID: String?
    let isBusy: Bool
    let sendPulse: Int
    let tracePulse: Int
    let finishPulse: Int
    @Binding var jumpTargetID: String?
    let onRetry: (String) -> Void
    let onEditUserMessage: (ChatMessage) -> Void
    let onRecallQueued: (String) -> Void
    let onSendQueuedNow: (String) -> Void
    let onReload: () async -> Void

    private static let pageSize = 24

    @State private var visibleLimit: Int = ChatMessagesScrollView.pageSize
    @State private var atBottom: Bool = true
    @State private var autoScroll: Bool = true
    @State private var highlightedStableID: String? = nil
    @State private var pendingJumpID: String? = nil

    private var hiddenCount: Int {
        max(0, messages.count - visibleLimit)
    }

    private var visibleMessages: [ChatMessage] {
        if hiddenCount == 0 { return messages }
        return Array(messages.suffix(visibleLimit))
    }

    var body: some View {
        ScrollViewReader { proxy in
            ScrollView {
                // 使用尾部窗口化的非懒加载 VStack：
                // 1) 首帧一次性测得全部可见消息精确高度，配合 .defaultScrollAnchor(.bottom, for: .initialOffset)
                //    打开瞬间即精准落底，绝不会像 LazyVStack 那样停在半路或因高度重估来回振荡；
                // 2) 滚动全程不销毁/重建行视图，保持 120fps 丝滑无卡顿。
                VStack(spacing: 22) {
                    if hiddenCount > 0 {
                        let batch = min(Self.pageSize, hiddenCount)
                        Button {
                            loadEarlierMessages(proxy: proxy)
                        } label: {
                            HStack(spacing: 6) {
                                Image(systemName: "arrow.up.circle")
                                    .font(.system(size: 13, weight: .medium))
                                Text("加载更早 \(batch) 条消息（共余 \(hiddenCount) 条）")
                                    .font(.system(size: 12.5, weight: .medium))
                            }
                            .foregroundStyle(Theme.secondaryInk)
                            .padding(.horizontal, 14)
                            .padding(.vertical, 8)
                            .background(Theme.surface, in: Capsule())
                            .overlay {
                                Capsule().strokeBorder(Theme.hairline, lineWidth: 0.8)
                            }
                            .contentShape(Capsule())
                        }
                        .buttonStyle(PressableStyle(scale: 0.97))
                        .padding(.top, 4)
                    }

                    ForEach(visibleMessages, id: \.stableID) { m in
                        MessageRow(
                            message: m,
                            isLast: m.stableID == messages.last?.stableID,
                            isStopping: stopping.contains(m.id),
                            animateLaunch: m.role == .user && m.clientID == lastSentUserClientID,
                            isHighlighted: highlightedStableID == m.stableID,
                            onRetry: isBusy ? nil : {
                                onRetry(m.id)
                            },
                            onEditUserMessage: onEditUserMessage,
                            onRecallQueued: (m.status == "queued" && m.runID != nil) ? {
                                onRecallQueued(m.id)
                            } : nil,
                            onSendQueuedNow: (m.status == "queued" && m.runID != nil) ? {
                                onSendQueuedNow(m.id)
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
            .softScrollEdge([.top, .bottom])
            .modifier(ChatScrollAnchorModifier())
            .modifier(ScrollTrackingModifier(atBottom: $atBottom, autoScroll: $autoScroll))
            .overlay(alignment: .bottom) {
                ZStack {
                    if !atBottom {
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
                await onReload()
            }
            .onAppear {
                if let target = jumpTargetID, !target.isEmpty {
                    jumpTargetID = nil
                    pendingJumpID = target
                    attemptPendingJump(proxy: proxy)
                }
            }
            .onChange(of: sendPulse) { _, _ in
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
            .onChange(of: tracePulse) { _, _ in
                if autoScroll {
                    withAnimation(.easeOut(duration: 0.22)) {
                        proxy.scrollTo("bottom", anchor: .bottom)
                    }
                }
            }
            .onChange(of: finishPulse) { _, _ in
                if autoScroll {
                    withAnimation(.easeOut(duration: 0.25)) {
                        proxy.scrollTo("bottom", anchor: .bottom)
                    }
                }
            }
            .onChange(of: messages.last?.stableID) { oldID, newID in
                guard oldID != nil, newID != nil, oldID != newID, pendingJumpID == nil, autoScroll, !isBusy else { return }
                var tx = Transaction()
                tx.disablesAnimations = true
                withTransaction(tx) {
                    proxy.scrollTo("bottom", anchor: .bottom)
                }
            }
            .onChange(of: jumpTargetID) { _, target in
                guard let target, !target.isEmpty else { return }
                jumpTargetID = nil
                pendingJumpID = target
                attemptPendingJump(proxy: proxy)
            }
            .onChange(of: messages.count) { _, _ in
                if pendingJumpID != nil {
                    attemptPendingJump(proxy: proxy)
                }
            }
        }
    }

    private func loadEarlierMessages(proxy: ScrollViewProxy) {
        Haptics.selection()
        let anchorID = visibleMessages.first?.stableID
        var tx = Transaction()
        tx.disablesAnimations = true
        withTransaction(tx) {
            visibleLimit += Self.pageSize
        }
        guard let anchorID else { return }
        Task { @MainActor in
            var tx2 = Transaction()
            tx2.disablesAnimations = true
            withTransaction(tx2) {
                proxy.scrollTo(anchorID, anchor: .top)
            }
        }
    }

    private func attemptPendingJump(proxy: ScrollViewProxy) {
        guard let target = pendingJumpID, !target.isEmpty else { return }
        guard let hitIdx = messages.firstIndex(where: { $0.stableID == target || $0.id == target }) else { return }
        let dest = messages[hitIdx].stableID
        let needed = messages.count - hitIdx + 4
        if needed > visibleLimit {
            var tx = Transaction()
            tx.disablesAnimations = true
            withTransaction(tx) {
                visibleLimit = needed
            }
        }
        pendingJumpID = nil
        autoScroll = false
        Task { @MainActor in
            try? await Task.sleep(nanoseconds: 40_000_000)
            withAnimation(.easeOut(duration: 0.28)) {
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
}

private struct ChatScrollAnchorModifier: ViewModifier {
    func body(content: Content) -> some View {
        if #available(iOS 18.0, *) {
            content
                .defaultScrollAnchor(.bottom, for: .initialOffset)
                .defaultScrollAnchor(.top, for: .alignment)
        } else {
            content
                .defaultScrollAnchor(.bottom)
        }
    }
}

private enum ScrollBottomZone: Equatable {
    case bottom   // <= 48pt：明确在底部
    case middle   // 48~140pt：滞回死区，保持现状避免临界点抖动
    case far      // > 140pt：明确离开底部
}

struct ScrollTrackingModifier: ViewModifier {
    @Binding var atBottom: Bool
    @Binding var autoScroll: Bool
    @State private var userInteracting = false

    func body(content: Content) -> some View {
        if #available(iOS 18.0, *) {
            content
                .onScrollGeometryChange(for: ScrollBottomZone.self) { geo in
                    if geo.contentSize.height <= geo.visibleRect.height + 24 {
                        return .bottom
                    }
                    let dist = max(0, geo.contentSize.height - geo.visibleRect.maxY)
                    if dist <= 48 { return .bottom }
                    if dist <= 140 { return .middle }
                    return .far
                } action: { _, zone in
                    switch zone {
                    case .bottom:
                        if !atBottom { atBottom = true }
                        if !autoScroll { autoScroll = true }
                    case .far:
                        if atBottom { atBottom = false }
                        if userInteracting && autoScroll { autoScroll = false }
                    case .middle:
                        break
                    }
                }
                .onScrollPhaseChange { _, newPhase in
                    userInteracting = (newPhase == .interacting || newPhase == .tracking)
                    if userInteracting && !atBottom && autoScroll {
                        autoScroll = false
                    }
                }
        } else {
            content
        }
    }
}
