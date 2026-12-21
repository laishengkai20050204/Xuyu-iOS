import SwiftUI

struct RootView: View {
    @Environment(ChatStore.self) private var store
    @Environment(SettingsStore.self) private var settings
    @Environment(\.scenePhase) private var scenePhase

    @State private var drawerOpen = false
    @State private var showSettings = false
    @State private var showAccountArtifacts = false
    @State private var dragTranslation: CGFloat = 0
    @State private var crossedThreshold = false
    @State private var drafts: [String: String] = [:]
    @FocusState private var inputFocused: Bool

    private var activeDraftKey: String { store.currentID ?? "__new__" }

    private var activeDraft: Binding<String> {
        Binding(
            get: { drafts[activeDraftKey] ?? "" },
            set: { newValue in
                if newValue.isEmpty {
                    drafts.removeValue(forKey: activeDraftKey)
                } else {
                    drafts[activeDraftKey] = newValue
                }
            }
        )
    }

    var body: some View {
        Group {
            if !Demo.isOn && !settings.isSignedIn {
                AuthScreen()
                    .transition(.opacity)
            } else {
                mainWorkspace
                    .transition(.opacity)
            }
        }
        .animation(.easeInOut(duration: 0.25), value: settings.isSignedIn)
    }

    private var mainWorkspace: some View {
        GeometryReader { geo in
            let drawerWidth = min(geo.size.width * 0.82, 316)
            let rawOffset = (drawerOpen ? drawerWidth : 0) + dragTranslation
            let clampedOffset = min(max(rawOffset, 0), drawerWidth)
            let progress = drawerWidth > 0 ? clampedOffset / drawerWidth : 0

            ZStack(alignment: .leading) {
                // 左侧滑出历史抽屉（与主对话画布 1:1 联滑）
                HistoryDrawer(
                    onSelect: { id in
                        store.select(id)
                        setDrawer(false)
                    },
                    onNewChat: {
                        startFreshChat()
                        setDrawer(false)
                    },
                    onOpenAccountArtifacts: {
                        setDrawer(false)
                        showAccountArtifacts = true
                    },
                    onOpenSettings: {
                        setDrawer(false)
                        showSettings = true
                    }
                )
                .frame(width: drawerWidth)
                .offset(x: clampedOffset - drawerWidth)
                .allowsHitTesting(progress > 0.01)

                // 主对话界面：向右滑动时整个会话栏 1:1 跟着一起右滑
                ChatScreen(
                    draft: activeDraft,
                    inputFocused: $inputFocused,
                    openDrawer: { setDrawer(true) },
                    openSettings: { openSettingsSheet() },
                    onNewChat: { startFreshChat() }
                )
                .offset(x: clampedOffset)
                .shadow(color: .black.opacity(0.14 * progress), radius: 16, x: -4)
                .allowsHitTesting(!drawerOpen)

                // 抽屉展开时覆盖在右移对话上的轻暗遮罩（随会话一起右移，轻点即收回）
                if progress > 0.001 {
                    Color.black
                        .opacity(0.24 * progress)
                        .ignoresSafeArea()
                        .offset(x: clampedOffset)
                        .onTapGesture { setDrawer(false) }
                }
            }
            .simultaneousGesture(drawerGesture(drawerWidth: drawerWidth, screenHeight: geo.size.height))
        }
        .sheet(isPresented: $showSettings) {
            SettingsScreen()
                .environment(settings)
                .environment(store)
                .tint(Theme.accent)
                .preferredColorScheme(settings.appearanceMode.colorScheme)
        }
        .sheet(isPresented: $showAccountArtifacts) {
            AccountArtifactsScreen { artifact in
                store.attachReferencedArtifact(artifact)
                Task { @MainActor in
                    try? await Task.sleep(nanoseconds: 240_000_000)
                    inputFocused = true
                }
            }
            .environment(settings)
            .environment(store)
            .tint(Theme.accent)
            .preferredColorScheme(settings.appearanceMode.colorScheme)
        }
        .task(id: settings.baseURL + "|" + settings.apiKey) {
            if Demo.isOn {
                await runDemo()
                return
            }
            guard settings.isSignedIn else { return }
            do {
                _ = try await settings.refreshProfile()
                try? await settings.refreshModels()
                store.connect(settings.config)
            } catch APIError.http(401, _) {
                showSettings = false
                drawerOpen = false
                store.clearLocalSessionData()
                settings.signOut(notice: "登录已失效或账号已停用，请重新登录。")
            } catch {
                store.connect(settings.config)
            }
        }
        .onChange(of: scenePhase) { _, phase in
            guard !Demo.isOn, settings.isSignedIn else { return }
            if phase == .active {
                store.setActive(true)
            } else if phase == .background {
                store.setActive(false)
            }
        }
        .onOpenURL { url in
            handleDeepLink(url)
        }
    }

    private func handleDeepLink(_ url: URL) {
        guard url.scheme?.lowercased() == "xuyu" else { return }
        let host = (url.host ?? "").lowercased()
        let parts = url.pathComponents.filter { $0 != "/" && !$0.isEmpty }
        if host == "chat", let convID = parts.first, !convID.isEmpty {
            showSettings = false
            showAccountArtifacts = false
            setDrawer(false)
            store.select(convID)
            Task {
                await store.refreshList()
                await store.reload(convID)
            }
        } else if host == "artifacts" {
            showSettings = false
            setDrawer(false)
            showAccountArtifacts = true
        }
    }

    private func setDrawer(_ open: Bool) {
        if open {
            inputFocused = false
            Task {
                await store.refreshList()
                await store.refreshAccountArtifacts()
            }
        }
        crossedThreshold = false
        withAnimation(.spring(response: 0.34, dampingFraction: 0.88)) {
            drawerOpen = open
            dragTranslation = 0
        }
    }

    private func openSettingsSheet() {
        inputFocused = false
        showSettings = true
    }

    private func startFreshChat() {
        store.startNewConversation()
        withAnimation(.snappy(duration: 0.22)) {
            drafts.removeValue(forKey: "__new__")
        }
    }

    private func drawerGesture(drawerWidth: CGFloat, screenHeight: CGFloat) -> some Gesture {
        DragGesture(minimumDistance: 16, coordinateSpace: .global)
            .onChanged { value in
                let dx = value.translation.width
                let dy = value.translation.height
                guard abs(dx) > abs(dy) * 1.45 else { return }
                if !drawerOpen {
                    // 仅从屏幕左边缘 36pt（避开底部输入栏）向右滑动时 1:1 拖出抽屉，避免与内联幻灯片左右翻页、宽表格横向滚动冲突
                    guard value.startLocation.x < 36,
                          value.startLocation.y < screenHeight - 115,
                          dx > 0 else { return }
                    if inputFocused { inputFocused = false }
                    dragTranslation = dx
                    if dx > drawerWidth * 0.26 && !crossedThreshold {
                        crossedThreshold = true
                        Haptics.selection()
                    }
                } else if dx < 0 {
                    // 展开时只在右侧露出的会话区响应左滑收回，把抽屉内的左滑完全让给列表行删除/重命名
                    guard value.startLocation.x >= drawerWidth - 24 else { return }
                    dragTranslation = dx
                    if dx < -drawerWidth * 0.24 && !crossedThreshold {
                        crossedThreshold = true
                        Haptics.selection()
                    }
                }
            }
            .onEnded { value in
                let dx = value.translation.width
                let dy = value.translation.height
                let velocity = value.predictedEndTranslation.width
                let horizontal = abs(dx) > abs(dy) * 1.2
                if !drawerOpen {
                    if horizontal && value.startLocation.x < 36 && value.startLocation.y < screenHeight - 115 && (dx > drawerWidth * 0.26 || velocity > 220) {
                        setDrawer(true)
                    } else {
                        setDrawer(false)
                    }
                } else {
                    let onChatPeek = value.startLocation.x >= drawerWidth - 24
                    if horizontal && onChatPeek && (dx < -drawerWidth * 0.24 || velocity < -220) {
                        setDrawer(false)
                    } else {
                        setDrawer(true)
                    }
                }
            }
    }

    private func runDemo() async {
        func wait(_ s: Double) async { try? await Task.sleep(nanoseconds: UInt64(s * 1_000_000_000)) }
        drawerOpen = false
        showSettings = false
        await wait(4)
        for ch in Demo.question {
            drafts[activeDraftKey, default: ""].append(ch)
            await wait(0.07)
        }
        await wait(0.8)
        store.send(drafts[activeDraftKey] ?? "", config: settings.config)
        drafts.removeValue(forKey: activeDraftKey)
        await wait(12)
        withAnimation(.spring(response: 0.34, dampingFraction: 0.88)) {
            drawerOpen = true
        }
        await wait(3)
        withAnimation(.spring(response: 0.3, dampingFraction: 0.9)) {
            drawerOpen = false
        }
        showSettings = true
        await wait(3)
        showSettings = false
    }
}
