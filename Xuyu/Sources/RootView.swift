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
            // 每次启动从后端刷新模型列表，后端加了新模型这里就能看到。
            if settings.config.hasAccessCode {
                try? await settings.refreshModels()
            }
        }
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
