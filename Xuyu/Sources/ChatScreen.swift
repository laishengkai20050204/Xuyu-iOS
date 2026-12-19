import SwiftUI

struct ChatScreen: View {
    @EnvironmentObject private var store: ChatStore
    @EnvironmentObject private var settings: SettingsStore

    let openDrawer: () -> Void
    let openSettings: () -> Void
    let onNewChat: () -> Void

    @State private var renaming = false
    @State private var atBottom = true
    @State private var newTitle = ""

    private var messages: [ChatMessage] { store.current?.messages ?? [] }

    /// 除当前对话外，是否有其他对话正在后台运行
    private var hasOtherRunning: Bool {
        store.conversations.contains { $0.running && $0.id != store.currentID }
    }

    var body: some View {
        ScrollViewReader { proxy in
            ScrollView {
                if messages.isEmpty {
                    EmptyState(configured: settings.isConfigured,
                               openSettings: openSettings,
                               pick: { prompt in
                                   Haptics.tap()
                                   store.send(prompt, config: settings.config)
                               })
                        .frame(maxWidth: .infinity)
                        .containerRelativeFrame(.vertical)
                } else {
                    LazyVStack(spacing: 22) {
                        ForEach(messages) { m in
                            MessageRow(message: m, isLast: m.id == messages.last?.id)
                                .id(m.id)
                                .transition(.messageIn)
                        }
                        Color.clear.frame(height: 16).id("bottom")
                    }
                    .padding(.horizontal, 20)
                    .padding(.top, 12)
                    .animation(.easeOut(duration: 0.25), value: messages.count)
                }
            }
            .modifier(BottomTracker(atBottom: $atBottom))
            .overlay(alignment: .bottom) {
                if !atBottom && !messages.isEmpty {
                    Button {
                        Haptics.soft()
                        withAnimation(.easeOut(duration: 0.25)) { proxy.scrollTo("bottom", anchor: .bottom) }
                    } label: {
                        Image(systemName: "arrow.down")
                            .font(.system(size: 14, weight: .semibold))
                            .foregroundStyle(Theme.ink)
                            .frame(width: 36, height: 36)
                            .background(Theme.surface, in: Circle())
                            .overlay { Circle().strokeBorder(Theme.hairline, lineWidth: 0.8) }
                            .shadow(color: Theme.shadow, radius: 8, y: 3)
                    }
                    .buttonStyle(PressableStyle(scale: 0.9))
                    .padding(.bottom, 12)
                    .transition(.scale(scale: 0.7).combined(with: .opacity))
                    .accessibilityLabel("回到底部")
                }
            }
            .animation(.easeOut(duration: 0.2), value: atBottom)
            .scrollDismissesKeyboard(.interactively)
            .defaultScrollAnchor(.bottom)
            .refreshable {
                if let id = store.currentID { await store.reload(id) }
            }
            .onChange(of: messages.last?.events.count) { _, _ in
                if store.isStreaming && atBottom { proxy.scrollTo("bottom", anchor: .bottom) }
            }
            .onChange(of: messages.count) { _, _ in
                withAnimation(.easeOut(duration: 0.25)) { proxy.scrollTo("bottom", anchor: .bottom) }
            }
            .onChange(of: store.currentID) { _, _ in
                proxy.scrollTo("bottom", anchor: .bottom)
            }
        }
        .sensoryFeedback(trigger: store.phase) { old, new in
            if new == .writing && old == .thinking { return .impact(weight: .light, intensity: 0.5) }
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

    // MARK: 极简单行顶栏（Claude 风格）

    private var headerTitle: String {
        if let conv = store.current, !conv.title.isEmpty, conv.title != Conversation.defaultTitle {
            return conv.title
        }
        return "絮语"
    }

    private var topBar: some View {
        ZStack {
            // 中央标题与活动状态
            VStack(spacing: 1) {
                Menu {
                    if store.current != nil {
                        Button {
                            newTitle = store.current?.title ?? ""
                            renaming = true
                        } label: { Label("重命名对话", systemImage: "pencil") }
                        Button {
                            UIPasteboard.general.string = transcript()
                            Haptics.soft()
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
                                        Haptics.soft()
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
                    .frame(maxWidth: 200)
                }
                .buttonStyle(.plain)

                if let activity = store.activity {
                    Text(activity)
                        .font(.system(size: 11.5, weight: .medium))
                        .foregroundStyle(Theme.accent)
                        .lineLimit(1)
                        .shimmer(true)
                        .transition(.opacity)
                }
            }
            .animation(.easeOut(duration: 0.2), value: store.activity)

            // 左右功能按钮
            HStack {
                ChromeIconButton(systemName: "line.3.horizontal", badge: hasOtherRunning) {
                    Haptics.tap()
                    openDrawer()
                }
                .accessibilityLabel("历史对话")

                Spacer()

                if !messages.isEmpty {
                    ChromeIconButton(systemName: "square.and.pencil", iconSize: 17) {
                        Haptics.tap()
                        onNewChat()
                    }
                    .accessibilityLabel("新建对话")
                }
            }
        }
        .frame(height: 46)
        .padding(.horizontal, 12)
        .padding(.bottom, 6)
        .paperFade(.top)
    }

    private func transcript() -> String {
        messages.map { ($0.role == .user ? "我：" : "AI：") + $0.content.hiddenStripped }.joined(separator: "\n\n")
    }
}

/// 欢迎页：暖橘星芒 + 衬线体问候语 + 克制的快捷提示卡片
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
                .appearIn(delay: 0.06)

            if !configured {
                Button(action: openSettings) {
                    Text("去设置填写访问密码")
                        .font(.subheadline.weight(.semibold))
                        .foregroundStyle(.white)
                        .padding(.horizontal, 20)
                        .padding(.vertical, 11)
                        .background(Theme.accent, in: Capsule())
                }
                .buttonStyle(PressableStyle())
                .appearIn(delay: 0.14)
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
                            .background(Theme.surface, in: RoundedRectangle(cornerRadius: 14, style: .continuous))
                            .overlay {
                                RoundedRectangle(cornerRadius: 14, style: .continuous)
                                    .strokeBorder(Theme.hairline, lineWidth: 0.8)
                            }
                            .contentShape(RoundedRectangle(cornerRadius: 14, style: .continuous))
                        }
                        .buttonStyle(PressableStyle(scale: 0.97))
                        .appearIn(delay: 0.12 + Double(index) * 0.04)
                    }
                }
                .padding(.top, 8)
            }
        }
        .padding(.horizontal, 24)
        .padding(.bottom, 40)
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
