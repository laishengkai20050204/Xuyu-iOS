import SwiftUI
import UIKit

/// App 内置极简云浏览器（Obsidian & Ivory Monochrome + 原生液态玻璃）。
/// 直连后端 CDP 桥接，与 Codex / Claude MCP 及桌面版 KasmVNC 共享同一个登录态浏览器实例。
struct CloudBrowserView: View {
    @Environment(SettingsStore.self) private var settings
    @Environment(\.dismiss) private var dismiss
    @Environment(\.openURL) private var openURL

    @State private var image: UIImage?
    @State private var frameSeq: Int = 0
    @State private var frameWidth: Int = 1280
    @State private var frameHeight: Int = 720
    @State private var activeTabID: String?
    @State private var tabs: [BrowserTabItem] = []
    @State private var pageURL: String = ""
    @State private var pageTitle: String = ""

    @State private var isEditingURL = false
    @State private var urlDraft = ""
    @FocusState private var urlFieldFocused: Bool

    @State private var inputText = ""
    @FocusState private var inputFieldFocused: Bool

    @State private var showTabsSheet = false
    @State private var isLoading = true
    @State private var isActing = false
    @State private var errorMessage: String?
    @State private var retryNonce = 0

    @State private var tapIndicator: CGPoint?
    @State private var tapPulse = false
    @State private var lastScrollTranslation: CGSize = .zero
    @State private var pendingScrollDX: CGFloat = 0
    @State private var pendingScrollDY: CGFloat = 0
    @State private var lastScrollSentAt: Date = .distantPast
    @State private var dragStartTime: Date?
    @State private var isDraggingScroll = false

    private var desktopBrowserURL: URL {
        if let raw = URL(string: settings.baseURL),
           let scheme = raw.scheme,
           let host = raw.host {
            let portPart = raw.port.map { ":\($0)" } ?? ""
            if let derived = URL(string: "\(scheme)://\(host)\(portPart)/browser/") {
                return derived
            }
        }
        return URL(string: "https://xuyu.laiapi.cn:8443/browser/")!
    }

    private var displayHost: String {
        let trimmed = pageURL.trimmingCharacters(in: .whitespacesAndNewlines)
        if trimmed.isEmpty || trimmed == "about:blank" { return "新标签页" }
        if trimmed.hasPrefix("chrome://newtab") { return "新标签页" }
        if let u = URL(string: trimmed), let host = u.host, !host.isEmpty {
            return host.hasPrefix("www.") ? String(host.dropFirst(4)) : host
        }
        return pageTitle.isEmpty ? trimmed : pageTitle
    }

    private var isSecurePage: Bool {
        pageURL.lowercased().hasPrefix("https://")
    }

    var body: some View {
        ZStack {
            Theme.background.ignoresSafeArea()

            VStack(spacing: 0) {
                topBar
                    .padding(.horizontal, 12)
                    .padding(.top, 8)
                    .padding(.bottom, 10)

                viewportArea
                    .padding(.horizontal, 12)

                bottomBar
                    .padding(.horizontal, 12)
                    .padding(.top, 10)
                    .padding(.bottom, 10)
            }
        }
        .sheet(isPresented: $showTabsSheet) {
            tabsSheet
                .presentationDetents([.medium, .large])
                .presentationDragIndicator(.visible)
                .preferredColorScheme(settings.appearanceMode.colorScheme)
        }
        .task(id: retryNonce) {
            await runStreamLoop()
        }
    }

    // MARK: - 顶栏（极简液态玻璃，平级无嵌套）

    private var topBar: some View {
        AdaptiveGlassContainer(spacing: 8) {
            HStack(spacing: 8) {
                Button {
                    Haptics.tap()
                    dismiss()
                } label: {
                    Image(systemName: "xmark")
                        .font(.system(size: 14, weight: .semibold))
                        .foregroundStyle(Theme.ink)
                        .frame(width: 24, height: 24)
                }
                .liquidGlassButton(circle: true)
                .accessibilityLabel("关闭云浏览器")

                addressBar

                if !isEditingURL {
                    Button {
                        Haptics.selection()
                        Task { await refreshStateOnly() }
                        showTabsSheet = true
                    } label: {
                        Text("\(max(tabs.count, 1))")
                            .font(.system(size: 12, weight: .semibold, design: .rounded))
                            .foregroundStyle(Theme.ink)
                            .frame(width: 24, height: 24)
                            .overlay {
                                RoundedRectangle(cornerRadius: 6, style: .continuous)
                                    .strokeBorder(Theme.ink.opacity(0.65), lineWidth: 1.3)
                                    .padding(2)
                            }
                    }
                    .liquidGlassButton(circle: true)
                    .accessibilityLabel("标签页")

                    Menu {
                        Button {
                            sendAction(["action": .string("forward")])
                        } label: {
                            Label("前进", systemImage: "arrow.right")
                        }
                        Button {
                            sendAction(["action": .string("reload")])
                        } label: {
                            Label("刷新页面", systemImage: "arrow.clockwise")
                        }
                        Divider()
                        Button {
                            openURL(desktopBrowserURL)
                        } label: {
                            Label("在桌面版打开", systemImage: "macwindow")
                        }
                    } label: {
                        Image(systemName: "ellipsis")
                            .font(.system(size: 15, weight: .semibold))
                            .foregroundStyle(Theme.ink)
                            .frame(width: 24, height: 24)
                    }
                    .liquidGlassButton(circle: true)
                    .accessibilityLabel("更多选项")
                }
            }
        }
    }

    private var addressBar: some View {
        HStack(spacing: 6) {
            if isEditingURL {
                TextField("输入网址或搜索内容", text: $urlDraft)
                    .font(.system(size: 14.5))
                    .foregroundStyle(Theme.ink)
                    .tint(Theme.accent)
                    .textInputAutocapitalization(.never)
                    .autocorrectionDisabled()
                    .keyboardType(.URL)
                    .submitLabel(.go)
                    .focused($urlFieldFocused)
                    .onSubmit {
                        submitURL()
                    }
                if !urlDraft.isEmpty {
                    Button {
                        urlDraft = ""
                    } label: {
                        Image(systemName: "xmark.circle.fill")
                            .font(.system(size: 14))
                            .foregroundStyle(Theme.tertiaryInk)
                    }
                    .buttonStyle(.plain)
                }
                Button("取消") {
                    urlFieldFocused = false
                    withAnimation(.snappy(duration: 0.2)) {
                        isEditingURL = false
                    }
                }
                .font(.system(size: 13.5, weight: .medium))
                .foregroundStyle(Theme.secondaryInk)
                .buttonStyle(.plain)
            } else {
                Button {
                    Haptics.selection()
                    urlDraft = pageURL.hasPrefix("chrome://newtab") || pageURL == "about:blank" ? "" : pageURL
                    withAnimation(.snappy(duration: 0.2)) {
                        isEditingURL = true
                    }
                    Task { @MainActor in
                        try? await Task.sleep(nanoseconds: 60_000_000)
                        urlFieldFocused = true
                    }
                } label: {
                    HStack(spacing: 6) {
                        Image(systemName: isSecurePage ? "lock.fill" : "globe")
                            .font(.system(size: 11.5, weight: .medium))
                            .foregroundStyle(Theme.secondaryInk)
                        Text(displayHost)
                            .font(.system(size: 14.5, weight: .medium))
                            .foregroundStyle(Theme.ink)
                            .lineLimit(1)
                        Spacer(minLength: 0)
                        if isActing {
                            ProgressView()
                                .controlSize(.mini)
                                .tint(Theme.secondaryInk)
                        }
                    }
                    .contentShape(Rectangle())
                }
                .buttonStyle(.plain)
            }
        }
        .padding(.horizontal, 14)
        .frame(height: 40)
        .liquidGlassCapsuleSurface()
    }

    // MARK: - 中央实时画面视口

    private var viewportArea: some View {
        GeometryReader { geo in
            ZStack {
                RoundedRectangle(cornerRadius: 16, style: .continuous)
                    .fill(Theme.surface)
                    .overlay {
                        RoundedRectangle(cornerRadius: 16, style: .continuous)
                            .strokeBorder(Theme.hairline, lineWidth: 0.8)
                    }

                if let img = image {
                    let rect = aspectFitRect(imageSize: img.size, in: geo.size)
                    ZStack(alignment: .topLeading) {
                        Image(uiImage: img)
                            .resizable()
                            .interpolation(.high)
                            .frame(width: rect.width, height: rect.height)
                            .position(x: rect.midX, y: rect.midY)

                        if let pt = tapIndicator {
                            Circle()
                                .stroke(Theme.ink.opacity(tapPulse ? 0.0 : 0.72), lineWidth: 1.8)
                                .background(
                                    Circle().fill(Theme.ink.opacity(tapPulse ? 0.0 : 0.12))
                                )
                                .frame(width: 34, height: 34)
                                .scaleEffect(tapPulse ? 1.55 : 0.65)
                                .position(pt)
                                .allowsHitTesting(false)
                        }
                    }
                    .frame(width: geo.size.width, height: geo.size.height)
                    .clipShape(RoundedRectangle(cornerRadius: 16, style: .continuous))
                    .contentShape(Rectangle())
                    .gesture(
                        DragGesture(minimumDistance: 0)
                            .onChanged { value in
                                if isEditingURL || inputFieldFocused { return }
                                if dragStartTime == nil {
                                    dragStartTime = Date()
                                    lastScrollTranslation = .zero
                                    isDraggingScroll = false
                                }
                                let dist = hypot(value.translation.width, value.translation.height)
                                if dist >= 10 {
                                    isDraggingScroll = true
                                    let stepX = value.translation.width - lastScrollTranslation.width
                                    let stepY = value.translation.height - lastScrollTranslation.height
                                    lastScrollTranslation = value.translation
                                    let scaleX = rect.width > 0 ? CGFloat(max(frameWidth, 1)) / rect.width : 1
                                    let scaleY = rect.height > 0 ? CGFloat(max(frameHeight, 1)) / rect.height : 1
                                    pendingScrollDX += -stepX * scaleX
                                    pendingScrollDY += -stepY * scaleY
                                    flushScrollIfNeeded(at: value.location, in: rect)
                                }
                            }
                            .onEnded { value in
                                defer {
                                    dragStartTime = nil
                                    isDraggingScroll = false
                                    lastScrollTranslation = .zero
                                }
                                if isEditingURL {
                                    urlFieldFocused = false
                                    withAnimation(.snappy(duration: 0.2)) { isEditingURL = false }
                                    return
                                }
                                if inputFieldFocused {
                                    inputFieldFocused = false
                                    return
                                }
                                if isDraggingScroll {
                                    flushScrollIfNeeded(at: value.location, in: rect, force: true)
                                    return
                                }
                                guard rect.contains(value.location) else { return }
                                let u = max(0, min(1, (value.location.x - rect.minX) / max(rect.width, 1)))
                                let v = max(0, min(1, (value.location.y - rect.minY) / max(rect.height, 1)))
                                showTapRipple(at: value.location)
                                Haptics.soft()
                                sendAction([
                                    "action": .string("tap"),
                                    "u": .number(Double(u)),
                                    "v": .number(Double(v))
                                ])
                            }
                    )
                } else if let err = errorMessage {
                    VStack(spacing: 12) {
                        Image(systemName: "globe")
                            .font(.system(size: 32, weight: .light))
                            .foregroundStyle(Theme.tertiaryInk)
                        Text(err)
                            .font(.system(size: 14))
                            .foregroundStyle(Theme.secondaryInk)
                            .multilineTextAlignment(.center)
                            .padding(.horizontal, 28)
                        Button {
                            Haptics.tap()
                            errorMessage = nil
                            isLoading = true
                            retryNonce += 1
                        } label: {
                            Text("重试连接")
                                .font(.system(size: 13.5, weight: .medium))
                                .foregroundStyle(Theme.onAccent)
                                .padding(.horizontal, 18)
                                .padding(.vertical, 8)
                        }
                        .liquidGlassButton(prominent: true)
                    }
                } else {
                    VStack(spacing: 12) {
                        ProgressView()
                            .tint(Theme.secondaryInk)
                        Text(isLoading ? "正在连接云浏览器…" : "正在等待画面…")
                            .font(.system(size: 13.5))
                            .foregroundStyle(Theme.secondaryInk)
                    }
                }

                if let err = errorMessage, image != nil {
                    VStack {
                        HStack(spacing: 6) {
                            Image(systemName: "wifi.exclamationmark")
                                .font(.system(size: 11.5))
                            Text(err)
                                .font(.system(size: 12))
                                .lineLimit(1)
                        }
                        .foregroundStyle(Theme.secondaryInk)
                        .padding(.horizontal, 12)
                        .padding(.vertical, 6)
                        .background(Theme.surface.opacity(0.92), in: Capsule())
                        .overlay { Capsule().strokeBorder(Theme.hairline, lineWidth: 0.7) }
                        .padding(.top, 10)
                        Spacer()
                    }
                    .allowsHitTesting(false)
                }
            }
            .frame(width: geo.size.width, height: geo.size.height)
        }
    }

    // MARK: - 底部悬浮输入栏（原生中文输入直通当前页面焦点）

    private var bottomBar: some View {
        AdaptiveGlassContainer(spacing: 8) {
            HStack(spacing: 8) {
                Button {
                    Haptics.selection()
                    sendAction(["action": .string("back")])
                } label: {
                    Image(systemName: "chevron.left")
                        .font(.system(size: 15, weight: .medium))
                        .foregroundStyle(Theme.ink)
                        .frame(width: 24, height: 24)
                }
                .liquidGlassButton(circle: true)
                .accessibilityLabel("后退")

                Button {
                    Haptics.selection()
                    sendAction(["action": .string("reload")])
                } label: {
                    Image(systemName: "arrow.clockwise")
                        .font(.system(size: 14, weight: .medium))
                        .foregroundStyle(Theme.ink)
                        .frame(width: 24, height: 24)
                }
                .liquidGlassButton(circle: true)
                .accessibilityLabel("刷新")

                HStack(spacing: 6) {
                    TextField("输入文字到页面焦点", text: $inputText)
                        .font(.system(size: 14.5))
                        .foregroundStyle(Theme.ink)
                        .tint(Theme.accent)
                        .submitLabel(.send)
                        .focused($inputFieldFocused)
                        .onSubmit {
                            sendInputText(submit: true)
                        }
                    if !inputText.isEmpty {
                        Button {
                            inputText = ""
                        } label: {
                            Image(systemName: "xmark.circle.fill")
                                .font(.system(size: 14))
                                .foregroundStyle(Theme.tertiaryInk)
                        }
                        .buttonStyle(.plain)
                    }
                }
                .padding(.horizontal, 14)
                .frame(height: 40)
                .liquidGlassCapsuleSurface()

                if !inputText.trimmingCharacters(in: .newlines).isEmpty {
                    Button {
                        sendInputText(submit: false)
                    } label: {
                        Image(systemName: "arrow.up")
                            .font(.system(size: 15, weight: .semibold))
                            .foregroundStyle(Theme.onAccent)
                            .frame(width: 24, height: 24)
                    }
                    .liquidGlassButton(prominent: true, circle: true)
                    .accessibilityLabel("发送文字")
                } else {
                    Button {
                        Haptics.soft()
                        sendAction(["action": .string("key"), "key": .string("Backspace")])
                    } label: {
                        Image(systemName: "delete.left")
                            .font(.system(size: 14, weight: .medium))
                            .foregroundStyle(Theme.ink)
                            .frame(width: 24, height: 24)
                    }
                    .liquidGlassButton(circle: true)
                    .accessibilityLabel("退格")

                    Button {
                        Haptics.soft()
                        sendAction(["action": .string("key"), "key": .string("Enter")])
                    } label: {
                        Image(systemName: "return")
                            .font(.system(size: 14, weight: .medium))
                            .foregroundStyle(Theme.ink)
                            .frame(width: 24, height: 24)
                    }
                    .liquidGlassButton(circle: true)
                    .accessibilityLabel("回车")
                }
            }
        }
    }

    // MARK: - 标签页列表抽屉

    private var tabsSheet: some View {
        NavigationStack {
            List {
                ForEach(tabs) { tab in
                    HStack(spacing: 12) {
                        Button {
                            Haptics.selection()
                            activeTabID = tab.id
                            showTabsSheet = false
                            sendAction([
                                "action": .string("select_tab"),
                                "target_tab_id": .string(tab.id)
                            ], resetFrame: true)
                        } label: {
                            HStack(spacing: 12) {
                                Image(systemName: tab.id == activeTabID ? "checkmark.circle.fill" : "globe")
                                    .font(.system(size: 16))
                                    .foregroundStyle(tab.id == activeTabID ? Theme.accent : Theme.tertiaryInk)
                                VStack(alignment: .leading, spacing: 2) {
                                    Text(tab.title.isEmpty ? tab.hostDisplay : tab.title)
                                        .font(.system(size: 15, weight: tab.id == activeTabID ? .semibold : .regular))
                                        .foregroundStyle(Theme.ink)
                                        .lineLimit(1)
                                    Text(tab.hostDisplay)
                                        .font(.system(size: 12))
                                        .foregroundStyle(Theme.secondaryInk)
                                        .lineLimit(1)
                                }
                                Spacer(minLength: 0)
                            }
                            .contentShape(Rectangle())
                        }
                        .buttonStyle(.plain)

                        if tabs.count > 1 {
                            Button {
                                Haptics.soft()
                                sendAction([
                                    "action": .string("close_tab"),
                                    "target_tab_id": .string(tab.id)
                                ], resetFrame: tab.id == activeTabID)
                            } label: {
                                Image(systemName: "xmark")
                                    .font(.system(size: 12, weight: .semibold))
                                    .foregroundStyle(Theme.tertiaryInk)
                                    .padding(6)
                            }
                            .buttonStyle(.plain)
                        }
                    }
                    .padding(.vertical, 2)
                    .listRowBackground(Theme.surface)
                }
            }
            .listStyle(.insetGrouped)
            .scrollContentBackground(.hidden)
            .background(Theme.background)
            .navigationTitle("标签页")
            .navigationBarTitleDisplayMode(.inline)
            .toolbar {
                ToolbarItem(placement: .topBarLeading) {
                    Button {
                        Haptics.tap()
                        showTabsSheet = false
                        sendAction(["action": .string("new_tab"), "url": .string("about:blank")], resetFrame: true)
                    } label: {
                        Label("新建", systemImage: "plus")
                            .foregroundStyle(Theme.ink)
                    }
                }
                ToolbarItem(placement: .topBarTrailing) {
                    Button("完成") {
                        showTabsSheet = false
                    }
                    .foregroundStyle(Theme.ink)
                }
            }
        }
    }

    // MARK: - 网络与交互逻辑

    private func runStreamLoop() async {
        await refreshStateOnly()
        while !Task.isCancelled {
            do {
                let res = try await BackendAPI.browserFrame(
                    tabID: activeTabID,
                    lastSeq: frameSeq,
                    config: settings.config
                )
                switch res {
                case let .updated(data, url, title, tabID, seq, w, h):
                    if let uiImage = UIImage(data: data) {
                        image = uiImage
                    }
                    frameSeq = seq
                    if w > 0 && h > 0 {
                        frameWidth = w
                        frameHeight = h
                    }
                    if let url, !url.isEmpty { pageURL = url }
                    if let title, !title.isEmpty { pageTitle = title }
                    if let tabID, !tabID.isEmpty { activeTabID = tabID }
                    errorMessage = nil
                    isLoading = false
                case let .notModified(url, title, tabID, seq, w, h):
                    if seq > 0 { frameSeq = seq }
                    if w > 0 && h > 0 {
                        frameWidth = w
                        frameHeight = h
                    }
                    if let url, !url.isEmpty { pageURL = url }
                    if let title, !title.isEmpty { pageTitle = title }
                    if let tabID, !tabID.isEmpty { activeTabID = tabID }
                    errorMessage = nil
                    isLoading = false
                }
                try? await Task.sleep(nanoseconds: 260_000_000)
            } catch {
                if Task.isCancelled { break }
                errorMessage = friendlyError(error)
                isLoading = false
                try? await Task.sleep(nanoseconds: 1_000_000_000)
            }
        }
    }

    private func refreshStateOnly() async {
        do {
            let state = try await BackendAPI.browserState(tabID: activeTabID, config: settings.config)
            applyState(state)
        } catch {
            if image == nil {
                errorMessage = friendlyError(error)
                isLoading = false
            }
        }
    }

    private func applyState(_ state: BrowserStateDTO) {
        if !state.available {
            errorMessage = state.error ?? "云浏览器暂不可用"
            isLoading = false
            return
        }
        errorMessage = nil
        if let list = state.tabs { tabs = list }
        if let tid = state.activeTabID, !tid.isEmpty { activeTabID = tid }
        if let u = state.url { pageURL = u }
        if let t = state.title { pageTitle = t }
        if let w = state.width, w > 0 { frameWidth = w }
        if let h = state.height, h > 0 { frameHeight = h }
    }

    private func submitURL() {
        let raw = urlDraft.trimmingCharacters(in: .whitespacesAndNewlines)
        urlFieldFocused = false
        withAnimation(.snappy(duration: 0.2)) { isEditingURL = false }
        guard !raw.isEmpty else { return }
        Haptics.tap()
        sendAction(["action": .string("navigate"), "url": .string(raw)])
    }

    private func sendInputText(submit: Bool) {
        let text = inputText
        guard !text.isEmpty || submit else { return }
        inputText = ""
        Haptics.send()
        sendAction([
            "action": .string("text"),
            "text": .string(text),
            "submit": .bool(submit)
        ])
    }

    private func sendAction(_ rawPayload: [String: JSONValue], resetFrame: Bool = false) {
        var payload = rawPayload
        if let tid = activeTabID, !tid.isEmpty, payload["tab_id"] == nil {
            payload["tab_id"] = .string(tid)
        }
        if resetFrame {
            frameSeq = 0
        }
        Task { @MainActor in
            isActing = true
            defer { isActing = false }
            do {
                let state = try await BackendAPI.browserAction(payload, config: settings.config)
                applyState(state)
                if resetFrame {
                    frameSeq = 0
                }
            } catch {
                errorMessage = friendlyError(error)
            }
        }
    }

    private func flushScrollIfNeeded(at point: CGPoint, in rect: CGRect, force: Bool = false) {
        let now = Date()
        guard force || now.timeIntervalSince(lastScrollSentAt) >= 0.09 else { return }
        let dx = pendingScrollDX
        let dy = pendingScrollDY
        guard abs(dx) >= 1.5 || abs(dy) >= 1.5 else { return }
        pendingScrollDX = 0
        pendingScrollDY = 0
        lastScrollSentAt = now
        let u = max(0, min(1, (point.x - rect.minX) / max(rect.width, 1)))
        let v = max(0, min(1, (point.y - rect.minY) / max(rect.height, 1)))
        sendAction([
            "action": .string("scroll"),
            "u": .number(Double(u)),
            "v": .number(Double(v)),
            "delta_x": .number(Double(dx)),
            "delta_y": .number(Double(dy))
        ])
    }

    private func showTapRipple(at point: CGPoint) {
        tapPulse = false
        tapIndicator = point
        withAnimation(.easeOut(duration: 0.34)) {
            tapPulse = true
        }
        Task { @MainActor in
            try? await Task.sleep(nanoseconds: 360_000_000)
            if tapPulse {
                tapIndicator = nil
            }
        }
    }

    private func aspectFitRect(imageSize: CGSize, in bounds: CGSize) -> CGRect {
        guard imageSize.width > 0, imageSize.height > 0, bounds.width > 0, bounds.height > 0 else {
            return CGRect(origin: .zero, size: bounds)
        }
        let scale = min(bounds.width / imageSize.width, bounds.height / imageSize.height)
        let w = imageSize.width * scale
        let h = imageSize.height * scale
        return CGRect(x: (bounds.width - w) / 2, y: (bounds.height - h) / 2, width: w, height: h)
    }

    private func friendlyError(_ error: Error) -> String {
        switch error {
        case APIError.http(403, _):
            return "仅完整权限账号可使用云浏览器"
        case APIError.http(503, _):
            return "云浏览器服务暂未就绪"
        case APIError.notConfigured:
            return "请先登录账号"
        default:
            return "连接云浏览器失败，请稍后重试"
        }
    }
}
