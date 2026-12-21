import SwiftUI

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
    let openSettings: () -> Void
    let onNewChat: () -> Void

    @State private var renaming = false
    @State private var atBottom = true
    @State private var autoScroll = true
    @State private var newTitle = ""
    @State private var editingMessage: EditingMessageTarget? = nil
    @State private var highlightedStableID: String? = nil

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

                ScrollViewReader { proxy in
                    ScrollView {
                        if messages.isEmpty {
                            EmptyState(configured: settings.isConfigured,
                                       openSettings: openSettings,
                                       pick: { prompt in
                                           guard !store.isBusy else { return }
                                           Haptics.send()
                                           inputFocused.wrappedValue = false
                                           withAnimation(.spring(response: 0.36, dampingFraction: 0.84)) {
                                               store.send(prompt, config: settings.config)
                                           }
                                       })
                                .frame(maxWidth: .infinity)
                                .padding(.top, 52)
                                .contentShape(Rectangle())
                                .onTapGesture {
                                    if inputFocused.wrappedValue {
                                        inputFocused.wrappedValue = false
                                    }
                                }
                                .transition(.opacity.combined(with: .scale(scale: 0.97)))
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
                                                editingMessage = EditingMessageTarget(id: userMsg.id, preview: userMsg.content)
                                                quotedText = nil
                                                draft = userMsg.content
                                            }
                                            Task { @MainActor in
                                                try? await Task.sleep(nanoseconds: 80_000_000)
                                                inputFocused.wrappedValue = true
                                            }
                                        }
                                    )
                                    .equatable()
                                    .id(m.stableID)
                                    .transition(.messageIn)
                                }
                                Color.clear.frame(height: 18).id("bottom")
                            }
                            .padding(.horizontal, 20)
                            .padding(.top, 10)
                            .transition(.opacity)
                        }
                    }
                    .animation(.spring(response: 0.36, dampingFraction: 0.86), value: messages.isEmpty)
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
                        }
                    ))
                    .softScrollEdge([.top, .bottom])
                    .modifier(ScrollTrackingModifier(atBottom: $atBottom, autoScroll: $autoScroll))
                    .overlay(alignment: .bottom) {
                        if !atBottom && !messages.isEmpty {
                            Button {
                                Haptics.soft()
                                autoScroll = true
                                withAnimation(.snappy(duration: 0.28)) {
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
                    .scrollDismissesKeyboard(.interactively)
                    .refreshable {
                        if let id = store.currentID { await store.reload(id) }
                    }
                    .onChange(of: store.sendPulse) { _, _ in
                        autoScroll = true
                        Task { @MainActor in
                            try? await Task.sleep(nanoseconds: 25_000_000)
                            withAnimation(.spring(response: 0.38, dampingFraction: 0.86)) {
                                proxy.scrollTo("bottom", anchor: .bottom)
                            }
                        }
                    }
                    .onChange(of: store.tracePulse) { _, _ in
                        if autoScroll {
                            withAnimation(.snappy(duration: 0.25)) {
                                proxy.scrollTo("bottom", anchor: .bottom)
                            }
                        }
                    }
                    .onChange(of: store.finishPulse) { _, _ in
                        if autoScroll {
                            withAnimation(.snappy(duration: 0.3)) {
                                proxy.scrollTo("bottom", anchor: .bottom)
                            }
                        }
                    }
                    .onChange(of: "\(store.currentID ?? "")|\(store.current?.loaded ?? false)") { _, _ in
                        autoScroll = true
                        editingMessage = nil
                        guard !messages.isEmpty else { return }
                        Task { @MainActor in
                            try? await Task.sleep(nanoseconds: 20_000_000)
                            proxy.scrollTo("bottom", anchor: .bottom)
                        }
                    }
                    .onChange(of: jumpTargetID) { _, target in
                        guard let target, !target.isEmpty else { return }
                        autoScroll = false
                        withAnimation(.spring(response: 0.36, dampingFraction: 0.86)) {
                            proxy.scrollTo(target, anchor: .top)
                        }
                        highlightedStableID = target
                        jumpTargetID = nil
                        Task { @MainActor in
                            try? await Task.sleep(nanoseconds: 1_200_000_000)
                            if highlightedStableID == target {
                                withAnimation(.easeOut(duration: 0.35)) {
                                    highlightedStableID = nil
                                }
                            }
                        }
                    }
                }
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
                    VStack(spacing: 1) {
                        Menu {
                            if store.current != nil {
                                Button {
                                    newTitle = store.current?.title ?? ""
                                    renaming = true
                                } label: { Label("重命名对话", systemImage: "pencil") }
                                Button {
                                    UIPasteboard.general.string = transcript()
                                    Haptics.success()
                                } label: { Label("复制整段对话", systemImage: "doc.on.doc") }
                                Divider()
                                Button(role: .destructive) {
                                    if let id = store.currentID { store.delete(id) }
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
                            HStack(spacing: 4) {
                                Text(headerTitle)
                                    .font(store.current == nil
                                          ? .system(size: 18, weight: .medium, design: .serif)
                                          : .system(size: 16, weight: .medium))
                                    .foregroundStyle(Theme.ink)
                                    .lineLimit(1)
                                Image(systemName: "chevron.down")
                                    .font(.system(size: 10, weight: .semibold))
                                    .foregroundStyle(Theme.tertiaryInk)
                            }
                            .frame(maxWidth: 210)
                        }
                        .buttonStyle(.plain)

                        if let activity = store.activity {
                            Text(activity)
                                .font(.system(size: 11, weight: .medium))
                                .foregroundStyle(Theme.accent)
                                .lineLimit(1)
                                .shimmer(true)
                                .transition(.opacity)
                        }
                    }
                    .animation(.easeOut(duration: 0.2), value: store.activity)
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
        }
    }

    private func transcript() -> String {
        messages.map { ($0.role == .user ? "我：" : "AI：") + $0.content.hiddenStripped }.joined(separator: "\n\n")
    }
}

struct EmptyState: View {
    let configured: Bool
    let openSettings: () -> Void
    let pick: (String) -> Void

    private struct Starter: Identifiable {
        let id = UUID()
        let icon: String
        let title: String
        let prompt: String
    }

    private let starters: [Starter] = [
        Starter(icon: "doc.text.magnifyingglass", title: "分析一份文件",
                prompt: "我想发给你一份文件帮你分析，告诉我你想怎么处理就行。"),
        Starter(icon: "chart.bar", title: "画图或导出表格",
                prompt: "帮我整理一组数据，生成图表和表格文件，先问我数据源是什么。"),
        Starter(icon: "pencil.and.scribble", title: "润色一段文字",
                prompt: "帮我润色一段文字，让它更通顺自然。我接下来把文字发给你。"),
        Starter(icon: "lightbulb", title: "讲清楚一个概念",
                prompt: "用通俗的话给我讲清楚一个概念，先问我想了解哪个。")
    ]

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
        VStack(spacing: 20) {
            Mascot(size: 46)
                .appearIn(delay: 0.0, offset: 6)

            Text(greeting)
                .font(.system(size: 30, weight: .regular, design: .serif))
                .foregroundStyle(Theme.ink)
                .multilineTextAlignment(.center)
                .appearIn(delay: 0.05)

            if !configured {
                Button(action: openSettings) {
                    Text("去设置选择模型")
                        .font(.subheadline.weight(.semibold))
                        .foregroundStyle(.white)
                        .padding(.horizontal, 12)
                        .padding(.vertical, 6)
                }
                .liquidGlassButton(prominent: true, circle: false)
                .appearIn(delay: 0.12)
            } else {
                LazyVGrid(columns: [GridItem(.flexible(), spacing: 10), GridItem(.flexible(), spacing: 10)],
                          spacing: 10) {
                    ForEach(Array(starters.enumerated()), id: \.element.title) { index, s in
                        Button { pick(s.prompt) } label: {
                            HStack(spacing: 10) {
                                Image(systemName: s.icon)
                                    .font(.system(size: 15, weight: .medium))
                                    .foregroundStyle(Theme.accent)
                                    .frame(width: 20)
                                Text(s.title)
                                    .font(.system(size: 14, weight: .medium))
                                    .foregroundStyle(Theme.ink)
                                    .lineLimit(1)
                                Spacer(minLength: 0)
                            }
                            .padding(.horizontal, 14)
                            .padding(.vertical, 13)
                            .background(Theme.surface, in: RoundedRectangle(cornerRadius: 15, style: .continuous))
                            .overlay {
                                RoundedRectangle(cornerRadius: 15, style: .continuous)
                                    .strokeBorder(Theme.hairline, lineWidth: 0.8)
                            }
                            .contentShape(RoundedRectangle(cornerRadius: 15, style: .continuous))
                        }
                        .buttonStyle(PressableStyle(scale: 0.97))
                        .appearIn(delay: 0.10 + Double(index) * 0.035)
                    }
                }
                .padding(.top, 8)
            }
        }
        .padding(.horizontal, 24)
        .padding(.bottom, 24)
    }
}

struct ScrollTrackingModifier: ViewModifier {
    @Binding var atBottom: Bool
    @Binding var autoScroll: Bool
    @State private var userInteracting = false

    func body(content: Content) -> some View {
        if #available(iOS 18.0, *) {
            content
                .onScrollGeometryChange(for: Bool.self) { geo in
                    geo.visibleRect.maxY >= geo.contentSize.height - 96
                } action: { _, isAtBottom in
                    atBottom = isAtBottom
                    if isAtBottom {
                        autoScroll = true
                    } else if userInteracting {
                        autoScroll = false
                    }
                }
                .onScrollPhaseChange { _, newPhase in
                    userInteracting = (newPhase == .interacting || newPhase == .tracking)
                    if userInteracting && !atBottom {
                        autoScroll = false
                    }
                }
        } else {
            content
        }
    }
}
