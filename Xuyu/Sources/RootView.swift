import SwiftUI

struct RootView: View {
    @Environment(ChatStore.self) private var store
    @Environment(SettingsStore.self) private var settings
    @Environment(\.scenePhase) private var scenePhase

    @State private var sideStore = SideChatStore()
    @State private var panel: RootSidePanel = .none
    @State private var rightPanelTab: RightPanelTab = .chat
    @State private var jumpToMessageID: String? = nil
    @State private var showSettings = false
    @State private var showProjects = false
    @State private var showAccountArtifacts = false
    @State private var showCloudBrowser = false
    @State private var leftRefreshTask: Task<Void, Never>? = nil
    @State private var drafts: [String: String] = [:]
    @State private var quotes: [String: String] = [:]
    @State private var inputFocused = false
    @State private var sideInputFocused = false

    private var activeDraftKey: String { store.currentID ?? "__new__" }

    private var hasRunningSubagent: Bool {
        SubagentRecord.hasRunning(in: store.current?.messages ?? [])
    }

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

    private var activeQuote: Binding<String?> {
        Binding(
            get: { quotes[activeDraftKey] },
            set: { newValue in
                let trimmed = newValue?.trimmingCharacters(in: .whitespacesAndNewlines) ?? ""
                if trimmed.isEmpty {
                    quotes.removeValue(forKey: activeDraftKey)
                } else {
                    quotes[activeDraftKey] = trimmed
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
        DrawerStageView(
            panel: $panel,
            onPanelCommitted: { target in
                handlePanelCommitted(target)
            },
            onBeginDrag: {
                dismissFocusedInputsForDrag()
            },
            left: {
                HistoryDrawer(
                    isOpen: panel == .leftHistory,
                    onSelect: { id in
                        store.select(id)
                        setPanel(.none)
                    },
                    onSelectMessage: { convID, msgID in
                        store.select(convID)
                        setPanel(.none)
                        jumpToMessageID = msgID
                        Task {
                            await store.reload(convID)
                        }
                    },
                    onNewChat: {
                        startFreshChat()
                        setPanel(.none)
                    },
                    onOpenProjects: {
                        setPanel(.none)
                        showProjects = true
                    },
                    onOpenAccountArtifacts: {
                        setPanel(.none)
                        showAccountArtifacts = true
                    },
                    onOpenCloudBrowser: {
                        setPanel(.none)
                        showCloudBrowser = true
                    },
                    onOpenSettings: {
                        setPanel(.none)
                        showSettings = true
                    }
                )
            },
            center: {
                ChatScreen(
                    draft: activeDraft,
                    quotedText: activeQuote,
                    jumpTargetID: $jumpToMessageID,
                    inputFocused: $inputFocused,
                    hasSideChatActivity: sideStore.hasActivity(for: activeDraftKey),
                    isSideChatRunning: sideStore.isBusy(for: activeDraftKey) || hasRunningSubagent,
                    openDrawer: { setPanel(.leftHistory) },
                    openSideChat: { snippet in openSideChat(with: snippet) },
                    onOpenRightTab: { tab in
                        inputFocused = false
                        rightPanelTab = tab
                        setPanel(.rightSide)
                    },
                    openSettings: { openSettingsSheet() },
                    onNewChat: { startFreshChat() }
                )
            },
            right: {
                SideChatDrawer(
                    sideStore: sideStore,
                    sessionKey: activeDraftKey,
                    conversationID: store.currentID,
                    mainMessages: store.current?.messages ?? [],
                    selectedTab: $rightPanelTab,
                    inputFocused: $sideInputFocused,
                    onClose: { setPanel(.none) },
                    onSendToMainQuote: { text in
                        quotes[activeDraftKey] = text
                        setPanel(.none)
                        Task { @MainActor in
                            try? await Task.sleep(nanoseconds: 240_000_000)
                            inputFocused = true
                        }
                    },
                    onJumpToMainMessage: { stableID in
                        setPanel(.none)
                        Task { @MainActor in
                            try? await Task.sleep(nanoseconds: 220_000_000)
                            jumpToMessageID = stableID
                        }
                    }
                )
            }
        )
        .onChange(of: panel) { _, newPanel in
            sideStore.setRightDrawerOpen(newPanel == .rightSide, activeKey: activeDraftKey)
        }
        .onChange(of: activeDraftKey) { _, newKey in
            sideStore.setRightDrawerOpen(panel == .rightSide, activeKey: newKey)
        }
        .sheet(isPresented: $showSettings) {
            SettingsScreen()
                .environment(settings)
                .environment(store)
                .tint(Theme.accent)
                .preferredColorScheme(settings.appearanceMode.colorScheme)
        }
        .fullScreenCover(isPresented: $showProjects) {
            ProjectsScreen(
                onStartChatInProject: { project in
                    store.startNewConversation(inProject: project.id)
                    Task { @MainActor in
                        try? await Task.sleep(nanoseconds: 240_000_000)
                        inputFocused = true
                    }
                },
                onSelectConversation: { convID in
                    store.select(convID)
                }
            )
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
        .fullScreenCover(isPresented: $showCloudBrowser) {
            CloudBrowserView()
                .environment(settings)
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
                _ = try? await settings.refreshModels()
                store.connect(settings.config)
            } catch APIError.http(401, _) {
                leftRefreshTask?.cancel()
                leftRefreshTask = nil
                showSettings = false
                showProjects = false
                showAccountArtifacts = false
                showCloudBrowser = false
                panel = .none
                sideStore.clearAll(config: nil)
                quotes.removeAll()
                store.clearLocalSessionData()
                settings.signOut(notice: "登录已失效或账号已停用，请重新登录。")
            } catch {
                store.connect(settings.config)
            }
        }
        .onChange(of: settings.isSignedIn) { _, signedIn in
            if !signedIn {
                PhoneMediaPlayer.shared.setSyncActive(false, config: nil)
                leftRefreshTask?.cancel()
                leftRefreshTask = nil
                panel = .none
                showCloudBrowser = false
                showProjects = false
                showAccountArtifacts = false
                sideStore.clearAll(config: nil)
                quotes.removeAll()
                drafts.removeAll()
            }
        }
        .onChange(of: scenePhase) { _, phase in
            guard !Demo.isOn, settings.isSignedIn else { return }
            if phase == .active {
                store.setActive(true)
                PhoneMediaPlayer.shared.setSyncActive(true, config: settings.config)
            } else if phase == .background {
                store.setActive(false)
                PhoneMediaPlayer.shared.setSyncActive(false, config: settings.config)
            }
        }
        .onAppear {
            if !Demo.isOn && settings.isSignedIn {
                PhoneMediaPlayer.shared.setSyncActive(true, config: settings.config)
            }
        }
        .onOpenURL { url in
            handleDeepLink(url)
        }
        .onReceive(NotificationCenter.default.publisher(for: XuyuIntentBridge.notification)) { note in
            if let url = note.object as? URL {
                _ = XuyuIntentBridge.consumePendingURL()
                handleDeepLink(url)
            }
        }
        .onAppear {
            if let url = XuyuIntentBridge.consumePendingURL() {
                handleDeepLink(url)
            }
        }
    }

    private func handleDeepLink(_ url: URL) {
        guard url.scheme?.lowercased() == "xuyu" else { return }
        let host = (url.host ?? "").lowercased()
        let parts = url.pathComponents.filter { $0 != "/" && !$0.isEmpty }
        if host == "chat", let convID = parts.first, !convID.isEmpty {
            showSettings = false
            showAccountArtifacts = false
            setPanel(.none)
            store.select(convID)
            Task {
                await store.refreshList()
                await store.reload(convID)
            }
        } else if host == "artifacts" {
            showSettings = false
            showCloudBrowser = false
            setPanel(.none)
            showAccountArtifacts = true
        } else if host == "browser" {
            showSettings = false
            showAccountArtifacts = false
            setPanel(.none)
            if settings.currentUser?.isFullTools == true {
                showCloudBrowser = true
            }
        } else if host == "mcp-oauth" {
            // 由 ASWebAuthenticationSession 直接捕获回调；若外部浏览器打开则安全回到当前界面
            return
        } else if host == "ask" {
            // 供 iOS 快捷指令 / 系统分享菜单调用：xuyu://ask?text=...(&side=1)
            let comps = URLComponents(url: url, resolvingAgainstBaseURL: false)
            let text = (comps?.queryItems?.first(where: { $0.name == "text" })?.value ?? "")
                .trimmingCharacters(in: .whitespacesAndNewlines)
            let openSide = comps?.queryItems?.first(where: { $0.name == "side" })?.value == "1"
            showSettings = false
            showAccountArtifacts = false
            if openSide {
                rightPanelTab = .chat
                if !text.isEmpty { sideStore.setDraft(text, for: activeDraftKey) }
                setPanel(.rightSide)
                Task { @MainActor in
                    try? await Task.sleep(nanoseconds: 260_000_000)
                    sideInputFocused = true
                }
            } else {
                setPanel(.none)
                if !text.isEmpty { drafts[activeDraftKey] = text }
                Task { @MainActor in
                    try? await Task.sleep(nanoseconds: 200_000_000)
                    inputFocused = true
                }
            }
        }
    }

    private func setPanel(_ target: RootSidePanel, duration: TimeInterval = 0.28) {
        handlePanelCommitted(target)
        withAnimation(.spring(duration: duration, bounce: 0.0)) {
            panel = target
        }
    }

    private func handlePanelCommitted(_ target: RootSidePanel) {
        if target != .none {
            inputFocused = false
        }
        if target != .rightSide {
            sideInputFocused = false
        }
        sideStore.setRightDrawerOpen(target == .rightSide, activeKey: activeDraftKey)
        leftRefreshTask?.cancel()
        leftRefreshTask = nil
        if target == .leftHistory {
            // 等待 280ms 展开弹簧结束后再刷新，避免动画期间触发列表重排掉帧
            leftRefreshTask = Task { @MainActor in
                try? await Task.sleep(nanoseconds: 320_000_000)
                guard !Task.isCancelled, panel == .leftHistory else { return }
                await store.refreshList()
                guard !Task.isCancelled, panel == .leftHistory else { return }
                await store.refreshProjects()
                guard !Task.isCancelled, panel == .leftHistory else { return }
                await store.refreshAccountArtifacts()
            }
        }
    }

    private func dismissFocusedInputsForDrag() {
        if inputFocused { inputFocused = false }
        if panel == .rightSide && sideInputFocused { sideInputFocused = false }
    }

    private func openSideChat(with snippet: String?) {
        inputFocused = false
        let cleaned = snippet?.trimmingCharacters(in: .whitespacesAndNewlines) ?? ""
        if !cleaned.isEmpty {
            rightPanelTab = .chat
            sideStore.setQuote(cleaned, for: activeDraftKey)
        }
        setPanel(.rightSide)
        if !cleaned.isEmpty {
            Task { @MainActor in
                try? await Task.sleep(nanoseconds: 280_000_000)
                sideInputFocused = true
            }
        }
    }

    private func openSettingsSheet() {
        inputFocused = false
        sideInputFocused = false
        showSettings = true
    }

    private func startFreshChat() {
        store.startNewConversation()
        withAnimation(.snappy(duration: 0.22)) {
            drafts.removeValue(forKey: "__new__")
            quotes.removeValue(forKey: "__new__")
            sideStore.clear(for: "__new__", config: settings.config)
        }
    }

    private func runDemo() async {
        func wait(_ s: Double) async { try? await Task.sleep(nanoseconds: UInt64(s * 1_000_000_000)) }
        panel = .none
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
            panel = .leftHistory
        }
        await wait(3)
        withAnimation(.spring(response: 0.3, dampingFraction: 0.9)) {
            panel = .none
        }
        showSettings = true
        await wait(3)
        showSettings = false
    }
}
