import SwiftUI

struct ChatScreen: View {
    @EnvironmentObject private var store: ChatStore
    @EnvironmentObject private var settings: SettingsStore
    @Binding var tab: AppTab

    @State private var renaming = false
    @State private var atBottom = true
    @State private var newTitle = ""

    private var messages: [ChatMessage] { store.current?.messages ?? [] }

    var body: some View {
        ScrollViewReader { proxy in
            ScrollView {
                if messages.isEmpty {
                    EmptyState(configured: settings.isConfigured,
                               openSettings: { tab = .settings },
                               pick: { prompt in
                                   Haptics.tap()
                                   store.send(prompt, config: settings.config)
                               })
                        .frame(maxWidth: .infinity)
                        .containerRelativeFrame(.vertical)
                } else {
                    LazyVStack(spacing: 14) {
                        ForEach(messages) { m in
                            MessageRow(message: m, isLast: m.id == messages.last?.id)
                                .id(m.id)
                                .transition(.messageIn)
                        }
                        Color.clear.frame(height: 1).id("bottom")
                    }
                    .padding(.horizontal, 16)
                    .padding(.top, 8)
                    .animation(.spring(response: 0.45, dampingFraction: 0.84), value: messages.count)
                }
            }
            .modifier(BottomTracker(atBottom: $atBottom))
            .overlay(alignment: .bottom) {
                if !atBottom && !messages.isEmpty {
                    GlassIconButton(systemName: "arrow.down", size: 42) {
                        Haptics.soft()
                        withAnimation(.smooth) { proxy.scrollTo("bottom", anchor: .bottom) }
                    }
                    .padding(.bottom, 10)
                    .transition(.scale(scale: 0.6).combined(with: .opacity))
                }
            }
            .animation(.spring(response: 0.35, dampingFraction: 0.8), value: atBottom)
            .scrollDismissesKeyboard(.interactively)
            .defaultScrollAnchor(.bottom)
            .refreshable {
                if let id = store.currentID { await store.reload(id) }
            }
            .onChange(of: messages.last?.events.count) { _, _ in
                if store.isStreaming && atBottom { proxy.scrollTo("bottom", anchor: .bottom) }
            }
            .onChange(of: messages.count) { _, _ in
                withAnimation(.smooth) { proxy.scrollTo("bottom", anchor: .bottom) }
            }
            .onChange(of: store.currentID) { _, _ in
                proxy.scrollTo("bottom", anchor: .bottom)
            }
        }
        .sensoryFeedback(trigger: store.phase) { old, new in
            if new == .writing && old == .thinking { return .impact(weight: .light, intensity: 0.6) }
            if new == .idle && old != .idle { return .success }
            return nil
        }
        .safeAreaInset(edge: .top, spacing: 0) {
            topBar
        }
        .alert("重命名对话", isPresented: $renaming) {
            TextField("标题", text: $newTitle)
            Button("取消", role: .cancel) {}
            Button("保存") {
                if let id = store.currentID { store.rename(id, to: newTitle) }
            }
        }
    }

    // MARK: 顶栏

    private var statusText: String {
        if let a = store.activity { return a }
        return settings.model.isEmpty ? "未选择模型" : settings.label(settings.model)
    }

    private var topBar: some View {
        ZStack(alignment: .top) {
            HStack(alignment: .top) {
                GlassIconButton(systemName: "line.3.horizontal") {
                    Haptics.tap()
                    tab = .history
                }
                Spacer()
                GlassGroup(spacing: 0) {
                    HStack(spacing: 0) {
                        Button {
                            Haptics.tap()
                            store.startNewConversation()
                        } label: {
                            Image(systemName: "plus.bubble")
                                .font(.system(size: 18, weight: .medium))
                                .frame(width: 50, height: 50)
                                .contentShape(Rectangle())
                        }
                        Menu {
                            Button {
                                newTitle = store.current?.title ?? ""
                                renaming = true
                            } label: { Label("重命名", systemImage: "pencil") }
                            .disabled(store.current == nil)
                            Button {
                                UIPasteboard.general.string = transcript()
                            } label: { Label("复制整段对话", systemImage: "doc.on.doc") }
                            .disabled(messages.isEmpty)
                            Divider()
                            Button(role: .destructive) {
                                if let id = store.currentID { store.delete(id) }
                            } label: { Label("删除这个对话", systemImage: "trash") }
                            .disabled(store.current == nil)
                        } label: {
                            Image(systemName: "ellipsis")
                                .font(.system(size: 18, weight: .medium))
                                .frame(width: 50, height: 50)
                                .contentShape(Rectangle())
                        }
                    }
                    .foregroundStyle(.primary)
                    .buttonStyle(.plain)
                    .glass(Capsule(), interactive: true)
                }
            }

            VStack(spacing: 6) {
                Menu {
                    if settings.knownModels.isEmpty {
                        Text("到设置里填访问密码后自动读取")
                    }
                    ForEach(settings.modelGroups, id: \.0) { group, items in
                        Section(group) {
                            // 这里只放前几个，全部模型在设置里选
                            ForEach(Array(items.prefix(8))) { m in
                                Button {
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
                    Button { tab = .settings } label: { Label("全部模型和设置", systemImage: "gearshape") }
                } label: {
                    Mascot(size: 34, active: store.isStreaming)
                        .frame(width: 62, height: 62)
                        .contentShape(Circle())
                }
                .buttonStyle(.plain)
                .glass(Circle(), interactive: true)

                Text(statusText)
                    .font(.footnote.weight(.medium))
                    .foregroundStyle(store.isStreaming ? Color.primary : Color.secondary)
                    .lineLimit(1)
                    .shimmer(store.isStreaming)
                    .padding(.horizontal, 14)
                    .padding(.vertical, 7)
                    .glass(Capsule())
                    .frame(maxWidth: 220)
                    .contentTransition(.opacity)
                    .animation(.smooth, value: statusText)
            }
        }
        .padding(.horizontal, 16)
        .padding(.top, 4)
        .padding(.bottom, 10)
        .edgeFade(.top)
    }

    private func transcript() -> String {
        messages.map { ($0.role == .user ? "我：" : "AI：") + $0.content.hiddenStripped }.joined(separator: "\n\n")
    }
}

/// 没有消息时的欢迎页：吉祥物、问候语、几条可以直接点的开场白，依次浮现。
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
        Starter(icon: "lightbulb", title: "讲清楚一个概念",
                prompt: "用通俗的话给我讲清楚一个概念，先问我想了解哪个。"),
        Starter(icon: "checklist", title: "帮我排个计划",
                prompt: "帮我把今天要做的事排一个合理的计划，先问我有哪些事。"),
        Starter(icon: "pencil.and.scribble", title: "润色一段文字",
                prompt: "帮我润色一段文字，让它更通顺自然。我接下来把文字发给你。"),
        Starter(icon: "cup.and.saucer", title: "随便聊聊",
                prompt: "我们随便聊聊吧，你先起个话题。")
    ]

    private var greeting: String {
        let h = Calendar.current.component(.hour, from: Date())
        switch h {
        case 5..<11: return "早上好，聊点什么？"
        case 11..<14: return "午安，想聊什么？"
        case 14..<18: return "下午好，有什么想问的？"
        case 18..<23: return "晚上好，今晚聊点什么？"
        default: return "夜深了，还在想事情？"
        }
    }

    var body: some View {
        VStack(spacing: 18) {
            Mascot(size: 52)
                .appearIn(delay: 0.0, offset: 8)
            Text(greeting)
                .font(.system(size: 28, weight: .regular, design: .serif))
                .multilineTextAlignment(.center)
                .appearIn(delay: 0.08)
            if !configured {
                Button(action: openSettings) {
                    Text("先去设置里填访问密码")
                        .font(.subheadline.weight(.semibold))
                        .padding(.horizontal, 18)
                        .padding(.vertical, 10)
                }
                .buttonStyle(PressableStyle())
                .foregroundStyle(Theme.accent)
                .glass(Capsule(), interactive: true, tint: Theme.accent.opacity(0.12))
                .appearIn(delay: 0.16)
            } else {
                LazyVGrid(columns: [GridItem(.flexible(), spacing: 10), GridItem(.flexible(), spacing: 10)],
                          spacing: 10) {
                    ForEach(Array(starters.enumerated()), id: \.element.title) { index, s in
                        Button { pick(s.prompt) } label: {
                            VStack(alignment: .leading, spacing: 8) {
                                Image(systemName: s.icon)
                                    .font(.system(size: 17, weight: .medium))
                                    .foregroundStyle(Theme.accent)
                                Text(s.title)
                                    .font(.subheadline.weight(.medium))
                                    .foregroundStyle(.primary)
                                    .lineLimit(1)
                            }
                            .frame(maxWidth: .infinity, alignment: .leading)
                            .padding(14)
                            .contentShape(RoundedRectangle(cornerRadius: 20, style: .continuous))
                        }
                        .buttonStyle(PressableStyle(scale: 0.96))
                        .glass(RoundedRectangle(cornerRadius: 20, style: .continuous), interactive: true)
                        .appearIn(delay: 0.18 + Double(index) * 0.06)
                    }
                }
                .padding(.top, 10)
            }
        }
        .padding(.horizontal, 24)
        .padding(.bottom, 60)
    }
}

/// 记录列表是否已经滚到底（iOS 18 起可用；更早的系统就一直当作在底部）。
struct BottomTracker: ViewModifier {
    @Binding var atBottom: Bool

    func body(content: Content) -> some View {
        if #available(iOS 18.0, *) {
            content.onScrollGeometryChange(for: Bool.self) { geo in
                geo.visibleRect.maxY >= geo.contentSize.height - 120
            } action: { _, isAtBottom in
                atBottom = isAtBottom
            }
        } else {
            content
        }
    }
}
