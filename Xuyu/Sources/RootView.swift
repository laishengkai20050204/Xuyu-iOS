import SwiftUI

enum AppTab: Hashable, CaseIterable {
    case chat, history, settings

    var icon: String {
        switch self {
        case .chat: return "bubble.left.and.bubble.right.fill"
        case .history: return "clock.arrow.circlepath"
        case .settings: return "gearshape"
        }
    }

    var title: String {
        switch self {
        case .chat: return "聊天"
        case .history: return "历史"
        case .settings: return "设置"
        }
    }
}

struct RootView: View {
    @EnvironmentObject private var store: ChatStore
    @EnvironmentObject private var settings: SettingsStore
    @Environment(\.scenePhase) private var scenePhase

    @State private var tab: AppTab = .chat
    @State private var draft = ""
    @FocusState private var inputFocused: Bool

    var body: some View {
        ZStack {
            AmbientBackground()

            switch tab {
            case .chat:
                ChatScreen(tab: $tab)
                    .transition(.blurReplace)
            case .history:
                HistoryScreen(tab: $tab)
                    .transition(.blurReplace)
            case .settings:
                SettingsScreen()
                    .transition(.blurReplace)
            }
        }
        .animation(.spring(response: 0.42, dampingFraction: 0.86), value: tab)
        .safeAreaInset(edge: .bottom, spacing: 0) {
            bottomBars
        }
        .onAppear {
            if !settings.isConfigured { tab = .settings }
        }
        .task {
            if Demo.isOn {
                await runDemo()
                return
            }
            store.connect(settings.config)
            // 每次启动从后端刷新模型列表，后端加了新模型这里就能看到。
            if settings.config.hasAccessCode {
                try? await settings.refreshModels()
            }
        }
        .onChange(of: scenePhase) { _, phase in
            guard !Demo.isOn else { return }
            if phase == .active {
                store.setActive(true)
            } else if phase == .background {
                store.setActive(false)
            }
        }
        .onChange(of: settings.baseURL + "|" + settings.apiKey) { _, _ in
            store.connect(settings.config)
        }
    }

    /// 演示模式的自动脚本：欢迎页 → 打字 → 发送 → 看回复 → 历史 → 设置 → 回到聊天。
    /// 模拟器截图的时间点按这个节奏来（见 .github/workflows/preview.yml）。
    private func runDemo() async {
        func wait(_ s: Double) async { try? await Task.sleep(nanoseconds: UInt64(s * 1_000_000_000)) }
        tab = .chat
        await wait(4)
        for ch in Demo.question {
            draft.append(ch)
            await wait(0.07)
        }
        await wait(0.8)
        store.send(draft, config: settings.config)
        draft = ""
        await wait(12)
        tab = .history
        await wait(3)
        tab = .settings
        await wait(3)
        tab = .chat
    }

    private var bottomBars: some View {
        VStack(spacing: 10) {
            if tab == .chat {
                InputBar(text: $draft, focused: $inputFocused)
            }
            if !(tab == .chat && inputFocused) {
                HStack(spacing: 12) {
                    TabCapsule(selection: $tab)
                    GlassIconButton(systemName: "square.and.pencil", size: 58) {
                        Haptics.tap()
                        store.startNewConversation()
                        draft = ""
                        tab = .chat
                    }
                }
                .transition(.move(edge: .bottom).combined(with: .opacity))
            }
        }
        .padding(.horizontal, 16)
        .padding(.top, 8)
        .padding(.bottom, inputFocused ? 8 : 0)
        .animation(.smooth(duration: 0.25), value: inputFocused)
        .edgeFade(.bottom)
    }
}

/// 底部的玻璃标签栏，选中的那一项有一块会滑动的底。
struct TabCapsule: View {
    @Binding var selection: AppTab
    @Namespace private var ns

    var body: some View {
        HStack(spacing: 4) {
            ForEach(AppTab.allCases, id: \.self) { t in
                Button {
                    Haptics.tap()
                    withAnimation(.spring(response: 0.35, dampingFraction: 0.8)) { selection = t }
                } label: {
                    Image(systemName: t.icon)
                        .font(.system(size: 20, weight: selection == t ? .semibold : .regular))
                        .foregroundStyle(selection == t ? Color.primary : Color.secondary)
                        .symbolEffect(.bounce.down, value: selection == t)
                        .frame(maxWidth: .infinity)
                        .frame(height: 50)
                        .background {
                            if selection == t {
                                Capsule()
                                    .fill(Color.primary.opacity(0.08))
                                    .matchedGeometryEffect(id: "sel", in: ns)
                            }
                        }
                        .contentShape(Capsule())
                }
                .buttonStyle(.plain)
                .accessibilityLabel(t.title)
            }
        }
        .padding(4)
        .glass(Capsule(), interactive: true)
    }
}
