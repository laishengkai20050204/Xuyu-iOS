import SwiftUI

struct ChatScreen: View {
    @EnvironmentObject private var store: ChatStore
    @EnvironmentObject private var settings: SettingsStore
    @Binding var tab: AppTab

    @State private var renaming = false
    @State private var newTitle = ""

    private var messages: [ChatMessage] { store.current?.messages ?? [] }

    var body: some View {
        ScrollViewReader { proxy in
            ScrollView {
                if messages.isEmpty {
                    EmptyState(configured: settings.isConfigured) { tab = .settings }
                        .frame(maxWidth: .infinity)
                        .containerRelativeFrame(.vertical)
                } else {
                    LazyVStack(spacing: 14) {
                        ForEach(messages) { m in
                            MessageRow(message: m,
                                       isLast: m.id == messages.last?.id,
                                       isStreaming: store.isStreaming && m.id == messages.last?.id)
                                .id(m.id)
                        }
                        Color.clear.frame(height: 1).id("bottom")
                    }
                    .padding(.horizontal, 16)
                    .padding(.top, 8)
                }
            }
            .scrollDismissesKeyboard(.interactively)
            .defaultScrollAnchor(.bottom)
            .onChange(of: messages.last?.content) { _, _ in
                if store.isStreaming { proxy.scrollTo("bottom", anchor: .bottom) }
            }
            .onChange(of: messages.count) { _, _ in
                withAnimation(.smooth) { proxy.scrollTo("bottom", anchor: .bottom) }
            }
            .onChange(of: store.currentID) { _, _ in
                proxy.scrollTo("bottom", anchor: .bottom)
            }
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
        switch store.phase {
        case .thinking: return "正在思考…"
        case .writing: return "正在回复…"
        case .idle: return settings.model.isEmpty ? "未选择模型" : settings.model
        }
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
                    ForEach(settings.knownModels, id: \.self) { id in
                        Button {
                            settings.model = id
                        } label: {
                            if id == settings.model {
                                Label(id, systemImage: "checkmark")
                            } else {
                                Text(id)
                            }
                        }
                    }
                    Divider()
                    Button { tab = .settings } label: { Label("接口设置", systemImage: "gearshape") }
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

/// 没有消息时的欢迎页
struct EmptyState: View {
    let configured: Bool
    let openSettings: () -> Void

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
            Mascot(size: 46)
            Text(greeting)
                .font(.system(size: 28, weight: .regular, design: .serif))
                .multilineTextAlignment(.center)
            if !configured {
                Button(action: openSettings) {
                    Text("先去设置里填访问密码")
                        .font(.subheadline.weight(.semibold))
                        .padding(.horizontal, 18)
                        .padding(.vertical, 10)
                }
                .buttonStyle(.plain)
                .foregroundStyle(Theme.accent)
                .glass(Capsule(), interactive: true, tint: Theme.accent.opacity(0.12))
            }
        }
        .padding(.horizontal, 32)
        .padding(.bottom, 60)
    }
}
