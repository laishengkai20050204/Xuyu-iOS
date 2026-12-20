import SwiftUI

struct RootView: View {
    @Environment(ChatStore.self) private var store
    @Environment(SettingsStore.self) private var settings
    @Environment(\.scenePhase) private var scenePhase

    @State private var drawerOpen = false
    @State private var showSettings = false
    @State private var dragTranslation: CGFloat = 0
    @State private var crossedThreshold = false
    @State private var draft = ""
    @FocusState private var inputFocused: Bool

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
                // 主对话界面（内含原生 NavigationStack、液态玻璃顶栏与底部输入栏）
                ChatScreen(
                    draft: $draft,
                    inputFocused: $inputFocused,
                    openDrawer: { setDrawer(true) },
                    openSettings: { openSettingsSheet() },
                    onNewChat: { startFreshChat() }
                )
                .offset(x: clampedOffset * 0.28)
                .allowsHitTesting(!drawerOpen)

                // 抽屉展开时的暗色遮罩
                if progress > 0.001 {
                    Color.black
                        .opacity(0.32 * progress)
                        .ignoresSafeArea()
                        .onTapGesture { setDrawer(false) }
                }

                // 左侧滑出历史抽屉
                HistoryDrawer(
                    onSelect: { id in
                        store.select(id)
                        setDrawer(false)
                    },
                    onNewChat: {
                        startFreshChat()
                        setDrawer(false)
                    },
                    onOpenSettings: {
                        setDrawer(false)
                        showSettings = true
                    }
                )
                .frame(width: drawerWidth)
                .offset(x: clampedOffset - drawerWidth)
                .shadow(color: .black.opacity(0.16 * progress), radius: 18, x: 4)
                .allowsHitTesting(progress > 0.01)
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
    }

    private func setDrawer(_ open: Bool) {
        if open {
            inputFocused = false
            Task { await store.refreshList() }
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
            draft = ""
        }
    }

    private func drawerGesture(drawerWidth: CGFloat, screenHeight: CGFloat) -> some Gesture {
        DragGesture(minimumDistance: 18, coordinateSpace: .global)
            .onChanged { value in
                let dx = value.translation.width
                let dy = value.translation.height
                guard abs(dx) > abs(dy) * 1.25 else { return }
                if !drawerOpen {
                    guard value.startLocation.x < 28, value.startLocation.y < screenHeight - 130, dx > 0 else { return }
                    if inputFocused { inputFocused = false }
                    dragTranslation = dx
                    if dx > drawerWidth * 0.28 && !crossedThreshold {
                        crossedThreshold = true
                        Haptics.selection()
                    }
                } else if dx < 0 {
                    dragTranslation = dx
                    if dx < -drawerWidth * 0.25 && !crossedThreshold {
                        crossedThreshold = true
                        Haptics.selection()
                    }
                }
            }
            .onEnded { value in
                let dx = value.translation.width
                let velocity = value.predictedEndTranslation.width
                if !drawerOpen {
                    if value.startLocation.x < 28 && value.startLocation.y < screenHeight - 130 && (dx > drawerWidth * 0.28 || velocity > 220) {
                        setDrawer(true)
                    } else {
                        setDrawer(false)
                    }
                } else {
                    if dx < -drawerWidth * 0.25 || velocity < -220 {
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
            draft.append(ch)
            await wait(0.07)
        }
        await wait(0.8)
        store.send(draft, config: settings.config)
        draft = ""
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
