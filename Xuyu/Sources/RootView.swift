import SwiftUI

struct RootView: View {
    private enum SidePanel: Equatable {
        case none
        case leftHistory
        case rightSide
    }

    @Environment(ChatStore.self) private var store
    @Environment(SettingsStore.self) private var settings
    @Environment(\.scenePhase) private var scenePhase

    @State private var sideStore = SideChatStore()
    @State private var panel: SidePanel = .none
    @State private var rightPanelTab: RightPanelTab = .chat
    @State private var jumpToMessageID: String? = nil
    @State private var showSettings = false
    @State private var showAccountArtifacts = false
    @State private var showCloudBrowser = false
    @State private var dragTranslation: CGFloat = 0
    @State private var crossedThreshold = false
    @State private var drafts: [String: String] = [:]
    @State private var quotes: [String: String] = [:]
    @FocusState private var inputFocused: Bool
    @FocusState private var sideInputFocused: Bool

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
        GeometryReader { geo in
            let leftWidth = min(geo.size.width * 0.82, 316)
            let rightWidth = min(geo.size.width * 0.88, 360)
            let baseOffset: CGFloat = {
                switch panel {
                case .none: return 0
                case .leftHistory: return leftWidth
                case .rightSide: return -rightWidth
                }
            }()
            let rawOffset = baseOffset + dragTranslation
            let clampedOffset: CGFloat = {
                switch panel {
                case .leftHistory: return min(max(rawOffset, 0), leftWidth)
                case .rightSide: return min(max(rawOffset, -rightWidth), 0)
                case .none: return min(max(rawOffset, -rightWidth), leftWidth)
                }
            }()
            let leftProgress = leftWidth > 0 ? max(0, clampedOffset) / leftWidth : 0
            let rightProgress = rightWidth > 0 ? max(0, -clampedOffset) / rightWidth : 0
            let anyProgress = max(leftProgress, rightProgress)

            ZStack(alignment: .leading) {
                // 左侧滑出历史抽屉（与主对话画布 1:1 联滑）
                HistoryDrawer(
                    isOpen: panel == .leftHistory,
                    onSelect: { id in
                        store.select(id)
                        setPanel(.none)
                    },
                    onNewChat: {
                        startFreshChat()
                        setPanel(.none)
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
                .frame(width: leftWidth)
                .offset(x: clampedOffset - leftWidth)
                .allowsHitTesting(leftProgress > 0.01)

                // 右侧滑出临时对话 / 本对话目录抽屉（与主对话画布对称 1:1 联滑）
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
                .frame(width: rightWidth)
                .offset(x: geo.size.width + clampedOffset)
                .allowsHitTesting(rightProgress > 0.01)
                .opacity(rightProgress > 0.001 ? 1 : 0)

                // 主对话界面：左右滑动时整个会话栏 1:1 跟着联滑
                ChatScreen(
                    draft: activeDraft,
                    quotedText: activeQuote,
                    jumpTargetID: $jumpToMessageID,
                    inputFocused: $inputFocused,
                    hasSideChatActivity: sideStore.hasActivity(for: activeDraftKey),
                    isSideChatRunning: sideStore.isBusy(for: activeDraftKey),
                    openDrawer: { setPanel(.leftHistory) },
                    openSideChat: { snippet in openSideChat(with: snippet) },
                    openSettings: { openSettingsSheet() },
                    onNewChat: { startFreshChat() }
                )
                .offset(x: clampedOffset)
                .shadow(color: .black.opacity(0.14 * anyProgress), radius: 16, x: clampedOffset >= 0 ? -4 : 4)
                .allowsHitTesting(panel == .none)

                // 任意侧边抽屉展开时覆盖在主对话上的轻暗遮罩（随会话联滑，轻点即收回）
                if anyProgress > 0.001 {
                    Color.black
                        .opacity(0.24 * anyProgress)
                        .ignoresSafeArea()
                        .offset(x: clampedOffset)
                        .onTapGesture { setPanel(.none) }
                }
            }
            .simultaneousGesture(
                drawerGesture(
                    leftWidth: leftWidth,
                    rightWidth: rightWidth,
                    screenWidth: geo.size.width,
                    screenHeight: geo.size.height
                )
            )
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
                showSettings = false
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
                panel = .none
                showCloudBrowser = false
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

    private func setPanel(_ target: SidePanel) {
        if target != .none {
            inputFocused = false
        }
        if target != .rightSide {
            sideInputFocused = false
        }
        if target == .leftHistory {
            Task {
                await store.refreshList()
                await store.refreshAccountArtifacts()
            }
        }
        crossedThreshold = false
        withAnimation(.spring(response: 0.34, dampingFraction: 0.88)) {
            panel = target
            dragTranslation = 0
        }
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

    private func drawerGesture(
        leftWidth: CGFloat,
        rightWidth: CGFloat,
        screenWidth: CGFloat,
        screenHeight: CGFloat
    ) -> some Gesture {
        DragGesture(minimumDistance: 16, coordinateSpace: .global)
            .onChanged { value in
                let dx = value.translation.width
                let dy = value.translation.height
                guard abs(dx) > abs(dy) * 1.45 else { return }

                switch panel {
                case .none:
                    guard value.startLocation.y < screenHeight - 115 else { return }
                    if value.startLocation.x < 36, dx > 0 {
                        // 左边缘向右滑：1:1 拖出历史抽屉
                        if inputFocused { inputFocused = false }
                        dragTranslation = dx
                        if dx > leftWidth * 0.26 && !crossedThreshold {
                            crossedThreshold = true
                            Haptics.selection()
                        }
                    } else if value.startLocation.x > screenWidth - 36, dx < 0 {
                        // 右边缘向左滑：1:1 拖出右侧临时对话抽屉
                        if inputFocused { inputFocused = false }
                        dragTranslation = dx
                        if -dx > rightWidth * 0.24 && !crossedThreshold {
                            crossedThreshold = true
                            Haptics.selection()
                        }
                    }

                case .leftHistory:
                    // 展开时只在右侧露出的会话区响应左滑收回，把抽屉内左滑留给列表行删除/重命名
                    guard dx < 0, value.startLocation.x >= leftWidth - 24 else { return }
                    dragTranslation = dx
                    if dx < -leftWidth * 0.24 && !crossedThreshold {
                        crossedThreshold = true
                        Haptics.selection()
                    }

                case .rightSide:
                    // 展开时只在左侧露出的会话边缘响应右滑收回，不干扰右侧抽屉内的划词与滚动
                    let peekRight = screenWidth - rightWidth + 24
                    guard dx > 0, value.startLocation.x <= peekRight else { return }
                    if sideInputFocused { sideInputFocused = false }
                    dragTranslation = dx
                    if dx > rightWidth * 0.24 && !crossedThreshold {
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

                switch panel {
                case .none:
                    let inVerticalZone = value.startLocation.y < screenHeight - 115
                    if horizontal && inVerticalZone && value.startLocation.x < 36 && (dx > leftWidth * 0.26 || velocity > 220) {
                        setPanel(.leftHistory)
                    } else if horizontal && inVerticalZone && value.startLocation.x > screenWidth - 36 && (dx < -rightWidth * 0.24 || velocity < -220) {
                        setPanel(.rightSide)
                    } else {
                        setPanel(.none)
                    }

                case .leftHistory:
                    let onChatPeek = value.startLocation.x >= leftWidth - 24
                    if horizontal && onChatPeek && (dx < -leftWidth * 0.24 || velocity < -220) {
                        setPanel(.none)
                    } else {
                        setPanel(.leftHistory)
                    }

                case .rightSide:
                    let peekRight = screenWidth - rightWidth + 24
                    let onChatPeek = value.startLocation.x <= peekRight
                    if horizontal && onChatPeek && (dx > rightWidth * 0.24 || velocity > 220) {
                        setPanel(.none)
                    } else {
                        setPanel(.rightSide)
                    }
                }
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
