import SwiftUI

// MARK: - 重构后的分层卡片式设置首页

struct SettingsScreen: View {
    @Environment(SettingsStore.self) private var settings
    @Environment(ChatStore.self) private var store
    @Environment(\.dismiss) private var dismiss

    @State private var showPasswordSheet = false
    @State private var confirmSignOut = false

    @State private var notif = NotificationSettings.empty
    @State private var notifLoaded = false
    @State private var mcpServers: [MCPServerItem] = []
    @State private var mcpAllowStdio = false

    private var enabledMCPCount: Int {
        mcpServers.filter { $0.enabled && $0.allowed }.count
    }

    private var currentModelSummary: String {
        let m = settings.model.isEmpty
            ? "未选择"
            : ModelNameFormatter.compactPillName(for: settings.model, fallbackLabel: settings.label(settings.model))
        return "\(m) · \(settings.thinkingEffort.label)"
    }

    var body: some View {
        NavigationStack {
            ScrollView {
                VStack(alignment: .leading, spacing: 18) {
                    // 1. 顶部账号名片卡
                    accountProfileCard

                    // 2. 外观模式快捷三段胶囊
                    appearanceSection

                    // 3. 分层功能分组卡片（下钻二级页面）
                    VStack(alignment: .leading, spacing: 8) {
                        sectionHeader("工作台与扩展")

                        VStack(spacing: 0) {
                            NavigationLink {
                                ModelAndChatSettingsView()
                                    .environment(settings)
                            } label: {
                                navRow(
                                    icon: "sparkles",
                                    tint: Theme.accent,
                                    title: "模型与对话",
                                    subtitle: currentModelSummary
                                )
                            }
                            .buttonStyle(.plain)

                            rowDivider

                            NavigationLink {
                                MCPSettingsView(servers: $mcpServers, allowStdio: $mcpAllowStdio)
                                    .environment(settings)
                            } label: {
                                navRow(
                                    icon: "puzzlepiece.extension.fill",
                                    tint: .indigo,
                                    title: "自定义 MCP",
                                    subtitle: enabledMCPCount > 0 ? "已启用 \(enabledMCPCount) 个" : (mcpServers.isEmpty ? "未配置" : "共 \(mcpServers.count) 个")
                                )
                            }
                            .buttonStyle(.plain)

                            rowDivider

                            NavigationLink {
                                NotificationSettingsView(notif: $notif, notifLoaded: $notifLoaded)
                                    .environment(settings)
                            } label: {
                                navRow(
                                    icon: "bell.badge.fill",
                                    tint: .orange,
                                    title: "消息通知（Bark）",
                                    subtitle: notif.barkEnabled ? "已开启" : "未开启"
                                )
                            }
                            .buttonStyle(.plain)
                        }
                        .background(Theme.surface, in: RoundedRectangle(cornerRadius: 18, style: .continuous))
                        .overlay {
                            RoundedRectangle(cornerRadius: 18, style: .continuous)
                                .strokeBorder(Theme.hairline, lineWidth: 0.8)
                        }
                    }

                    // 4. 服务器连接与高级
                    VStack(alignment: .leading, spacing: 8) {
                        sectionHeader("连接与安全")

                        VStack(spacing: 0) {
                            NavigationLink {
                                ConnectionAdvancedView()
                                    .environment(settings)
                                    .environment(store)
                            } label: {
                                navRow(
                                    icon: "network",
                                    tint: .teal,
                                    title: "服务器与高级",
                                    subtitle: settings.isConfigured ? "已连接" : "待配置"
                                )
                            }
                            .buttonStyle(.plain)
                        }
                        .background(Theme.surface, in: RoundedRectangle(cornerRadius: 18, style: .continuous))
                        .overlay {
                            RoundedRectangle(cornerRadius: 18, style: .continuous)
                                .strokeBorder(Theme.hairline, lineWidth: 0.8)
                        }
                    }

                    // 5. 柔和退出按钮 + 居中极简版本号
                    Button {
                        Haptics.tap()
                        confirmSignOut = true
                    } label: {
                        HStack(spacing: 8) {
                            Image(systemName: "rectangle.portrait.and.arrow.right")
                                .font(.system(size: 14.5, weight: .medium))
                            Text("退出登录 / 切换账号")
                                .font(.system(size: 15, weight: .medium))
                        }
                        .foregroundStyle(.red)
                        .frame(maxWidth: .infinity)
                        .padding(.vertical, 13)
                        .background(Theme.surface, in: RoundedRectangle(cornerRadius: 16, style: .continuous))
                        .overlay {
                            RoundedRectangle(cornerRadius: 16, style: .continuous)
                                .strokeBorder(Theme.hairline, lineWidth: 0.8)
                        }
                    }
                    .buttonStyle(PressableStyle(scale: 0.985))

                    VStack(spacing: 4) {
                        Text("絮语 \(appVersion)")
                            .font(.system(size: 12, weight: .medium))
                            .foregroundStyle(Theme.tertiaryInk)
                        Text("数据与工作区同步保存在你的个人服务器上")
                            .font(.system(size: 11))
                            .foregroundStyle(Theme.tertiaryInk.opacity(0.8))
                    }
                    .frame(maxWidth: .infinity)
                    .padding(.top, 4)
                    .padding(.bottom, 12)
                }
                .padding(.horizontal, 16)
                .padding(.top, 12)
            }
            .background(Theme.background)
            .navigationTitle("设置")
            .navigationBarTitleDisplayMode(.inline)
            .toolbar {
                ToolbarItem(placement: .confirmationAction) {
                    Button("完成") {
                        Haptics.soft()
                        dismiss()
                    }
                }
            }
            .onAppear {
                Task { await preloadSummaries() }
            }
            .sheet(isPresented: $showPasswordSheet) {
                ChangePasswordSheet()
                    .environment(settings)
                    .tint(Theme.accent)
                    .preferredColorScheme(settings.appearanceMode.colorScheme)
            }
            .confirmationDialog("确定要退出当前账号吗？", isPresented: $confirmSignOut, titleVisibility: .visible) {
                Button("退出并清理本机缓存", role: .destructive) {
                    Haptics.tap()
                    store.clearLocalSessionData()
                    settings.signOut()
                    dismiss()
                }
                Button("取消", role: .cancel) {}
            } message: {
                Text("你的对话、记忆与账号工件仍安全保存在服务器上，下次登录自动恢复。")
            }
        }
    }

    // MARK: 顶部账号名片卡

    private var accountProfileCard: some View {
        HStack(spacing: 14) {
            ZStack {
                Circle()
                    .fill(Theme.accentSoft)
                    .frame(width: 52, height: 52)
                Text(settings.currentUser?.avatarLetter ?? "絮")
                    .font(.system(size: 22, weight: .semibold, design: .serif))
                    .foregroundStyle(Theme.accent)
            }

            VStack(alignment: .leading, spacing: 4) {
                HStack(spacing: 6) {
                    Text(settings.currentUser?.displayName ?? "未登录")
                        .font(.system(size: 17, weight: .semibold))
                        .foregroundStyle(Theme.ink)
                        .lineLimit(1)
                    if let user = settings.currentUser {
                        Text("@\(user.handle)")
                            .font(.system(size: 13))
                            .foregroundStyle(Theme.secondaryInk)
                            .lineLimit(1)
                    }
                }
                if let user = settings.currentUser {
                    Text(user.badgeText)
                        .font(.system(size: 11.5, weight: .medium))
                        .foregroundStyle(user.isFullTools ? Theme.accent : Theme.secondaryInk)
                        .padding(.horizontal, 8)
                        .padding(.vertical, 2.5)
                        .background(
                            user.isFullTools ? Theme.accentSoft : Theme.surfaceSubtle,
                            in: Capsule()
                        )
                }
            }

            Spacer(minLength: 6)

            if let user = settings.currentUser {
                Button {
                    Haptics.tap()
                    showPasswordSheet = true
                } label: {
                    Label(user.passwordConfigured ? "改密码" : "设密码", systemImage: "key")
                        .font(.system(size: 12.5, weight: .medium))
                        .foregroundStyle(Theme.ink)
                        .padding(.horizontal, 11)
                        .padding(.vertical, 7)
                        .background(Theme.surfaceSubtle, in: Capsule())
                }
                .buttonStyle(PressableStyle(scale: 0.96))
            }
        }
        .padding(16)
        .background(Theme.surface, in: RoundedRectangle(cornerRadius: 20, style: .continuous))
        .overlay {
            RoundedRectangle(cornerRadius: 20, style: .continuous)
                .strokeBorder(Theme.hairline, lineWidth: 0.85)
        }
    }

    // MARK: 外观三段式胶囊

    private var appearanceSection: some View {
        VStack(alignment: .leading, spacing: 8) {
            sectionHeader("外观模式")

            HStack(spacing: 6) {
                ForEach(AppearanceMode.allCases) { mode in
                    let selected = settings.appearanceMode == mode
                    Button {
                        Haptics.selection()
                        withAnimation(.snappy(duration: 0.22)) {
                            settings.appearanceMode = mode
                        }
                    } label: {
                        HStack(spacing: 5) {
                            Image(systemName: appearanceIcon(mode))
                                .font(.system(size: 12.5, weight: .medium))
                            Text(mode.label)
                                .font(.system(size: 13.5, weight: selected ? .semibold : .medium))
                        }
                        .foregroundStyle(selected ? Theme.accent : Theme.secondaryInk)
                        .frame(maxWidth: .infinity)
                        .padding(.vertical, 9)
                        .background(
                            selected ? Theme.accentSoft : Color.clear,
                            in: RoundedRectangle(cornerRadius: 12, style: .continuous)
                        )
                        .overlay {
                            if selected {
                                RoundedRectangle(cornerRadius: 12, style: .continuous)
                                    .strokeBorder(Theme.accent.opacity(0.35), lineWidth: 0.8)
                            }
                        }
                    }
                    .buttonStyle(.plain)
                }
            }
            .padding(5)
            .background(Theme.surface, in: RoundedRectangle(cornerRadius: 16, style: .continuous))
            .overlay {
                RoundedRectangle(cornerRadius: 16, style: .continuous)
                    .strokeBorder(Theme.hairline, lineWidth: 0.8)
            }
        }
    }

    private func appearanceIcon(_ mode: AppearanceMode) -> String {
        switch mode {
        case .system: return "circle.lefthalf.filled"
        case .light: return "sun.max"
        case .dark: return "moon.stars"
        }
    }

    private func sectionHeader(_ text: String) -> some View {
        Text(text)
            .font(.system(size: 12.5, weight: .semibold))
            .foregroundStyle(Theme.secondaryInk)
            .padding(.horizontal, 6)
    }

    private var rowDivider: some View {
        Rectangle()
            .fill(Theme.hairline)
            .frame(height: 0.6)
            .padding(.leading, 56)
    }

    private func navRow(icon: String, tint: Color, title: String, subtitle: String) -> some View {
        HStack(spacing: 12) {
            ZStack {
                RoundedRectangle(cornerRadius: 8, style: .continuous)
                    .fill(tint.opacity(0.14))
                    .frame(width: 30, height: 30)
                Image(systemName: icon)
                    .font(.system(size: 14, weight: .semibold))
                    .foregroundStyle(tint)
            }

            Text(title)
                .font(.system(size: 15, weight: .medium))
                .foregroundStyle(Theme.ink)

            Spacer(minLength: 8)

            Text(subtitle)
                .font(.system(size: 13))
                .foregroundStyle(Theme.secondaryInk)
                .lineLimit(1)

            Image(systemName: "chevron.right")
                .font(.system(size: 11.5, weight: .semibold))
                .foregroundStyle(Theme.tertiaryInk)
        }
        .padding(.horizontal, 14)
        .padding(.vertical, 12.5)
        .contentShape(Rectangle())
    }

    private var appVersion: String {
        let info = Bundle.main.infoDictionary
        let v = info?["CFBundleShortVersionString"] as? String ?? "?"
        let b = info?["CFBundleVersion"] as? String ?? "?"
        return "\(v)（\(b)）"
    }

    private func preloadSummaries() async {
        guard !Demo.isOn, settings.config.hasAccessCode else { return }
        _ = try? await settings.refreshProfile()
        if let res = try? await BackendAPI.getNotifications(config: settings.config) {
            notif = res
            notifLoaded = true
        }
        if let mcp = try? await BackendAPI.listMCP(config: settings.config) {
            mcpServers = mcp.servers
            mcpAllowStdio = mcp.allowStdio
        }
    }
}

// MARK: - 二级页 1：模型与对话偏好

private struct ModelAndChatSettingsView: View {
    @Environment(SettingsStore.self) private var settings

    @State private var showModelSheet = false
    @State private var loadingModels = false
    @State private var statusNote: (ok: Bool, text: String)?

    var body: some View {
        @Bindable var settings = settings
        Form {
            Section("模型") {
                Button {
                    showModelSheet = true
                } label: {
                    HStack {
                        Text("当前模型")
                            .foregroundStyle(Theme.ink)
                        Spacer()
                        Text(settings.model.isEmpty
                             ? "未选择"
                             : ModelNameFormatter.displayName(for: settings.model, fallbackLabel: settings.label(settings.model)))
                            .foregroundStyle(Theme.secondaryInk)
                            .lineLimit(1)
                        Image(systemName: "chevron.right")
                            .font(.system(size: 12, weight: .semibold))
                            .foregroundStyle(Theme.tertiaryInk)
                    }
                }
                .listRowBackground(Theme.surface)

                Picker("默认思考强度", selection: $settings.effort) {
                    ForEach(ThinkingEffort.allCases) { level in
                        Text("\(level.label) · \(level.subtitle)").tag(level.rawValue)
                    }
                }
                .listRowBackground(Theme.surface)

                Button {
                    Task { await refreshModels() }
                } label: {
                    HStack {
                        Text("刷新模型列表")
                        Spacer()
                        if loadingModels { ProgressView().tint(Theme.accent) }
                    }
                }
                .disabled(loadingModels || !settings.config.hasAccessCode)
                .listRowBackground(Theme.surface)

                if let statusNote {
                    Label(statusNote.text, systemImage: statusNote.ok ? "checkmark.circle.fill" : "exclamationmark.triangle.fill")
                        .font(.footnote)
                        .foregroundStyle(statusNote.ok ? .green : .red)
                        .listRowBackground(Theme.surface)
                }
            }

            Section {
                TextField("系统提示词（可留空）", text: $settings.systemPrompt, axis: .vertical)
                    .lineLimit(3...8)
                    .listRowBackground(Theme.surface)

                VStack(alignment: .leading, spacing: 6) {
                    HStack {
                        Text("温度")
                        Spacer()
                        Text(settings.temperature, format: .number.precision(.fractionLength(1)))
                            .foregroundStyle(Theme.secondaryInk)
                            .monospacedDigit()
                    }
                    Slider(value: $settings.temperature, in: 0...2, step: 0.1)
                        .tint(Theme.accent)
                }
                .listRowBackground(Theme.surface)
            } header: {
                Text("生成偏好")
            } footer: {
                Text("系统提示词会追加在每次对话末尾；温度越低回答越稳定，越高越发散。")
            }
        }
        .scrollContentBackground(.hidden)
        .background(Theme.background)
        .scrollDismissesKeyboard(.interactively)
        .navigationTitle("模型与对话")
        .navigationBarTitleDisplayMode(.inline)
        .sheet(isPresented: $showModelSheet) {
            ModelAndEffortSheet()
                .environment(settings)
                .tint(Theme.accent)
                .presentationDetents([.medium, .large])
                .presentationDragIndicator(.visible)
        }
    }

    private func refreshModels() async {
        loadingModels = true
        defer { loadingModels = false }
        do {
            let list = try await settings.refreshModels()
            Haptics.success()
            statusNote = (true, "已刷新，共 \(list.count) 个可用模型")
        } catch {
            statusNote = (false, error.localizedDescription)
        }
    }
}

// MARK: - 二级页 2：消息通知（Bark）

private struct NotificationSettingsView: View {
    @Environment(SettingsStore.self) private var settings
    @Binding var notif: NotificationSettings
    @Binding var notifLoaded: Bool

    @State private var saving = false
    @State private var testing = false
    @State private var note: (ok: Bool, text: String)?

    var body: some View {
        Form {
            Section {
                Toggle(isOn: $notif.barkEnabled) {
                    Label("任务完成推送（Bark）", systemImage: "bell.badge")
                }
                .tint(Theme.accent)
                .disabled(saving)
                .onChange(of: notif.barkEnabled) { _, enabled in
                    guard notifLoaded else { return }
                    if !enabled {
                        Task { await save(silent: true) }
                    } else if !notif.barkURL.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty {
                        Task { await save(silent: false) }
                    }
                }
                .listRowBackground(Theme.surface)

                TextField("Bark 地址（可粘贴整段 curl 或链接）", text: $notif.barkURL)
                    .keyboardType(.URL)
                    .textInputAutocapitalization(.never)
                    .autocorrectionDisabled()
                    .font(.footnote)
                    .listRowBackground(Theme.surface)

                HStack {
                    Text("通知分组")
                    Spacer()
                    TextField("絮语", text: $notif.barkGroup)
                        .multilineTextAlignment(.trailing)
                        .foregroundStyle(Theme.secondaryInk)
                        .frame(maxWidth: 160)
                }
                .listRowBackground(Theme.surface)

                Picker("触发时机", selection: $notif.barkMinSeconds) {
                    Text("每次回复完成都推").tag(0)
                    Text("耗时超过 5 秒").tag(5)
                    Text("耗时超过 15 秒").tag(15)
                    Text("耗时超过 30 秒").tag(30)
                    Text("耗时超过 60 秒").tag(60)
                }
                .listRowBackground(Theme.surface)
            } footer: {
                Text("后台跑深度任务完成后自动经 Bark 推送提醒，点通知直接跳回对应对话。")
            }

            Section {
                Button {
                    Task { await save(silent: false) }
                } label: {
                    HStack {
                        Label("保存通知配置", systemImage: "checkmark.circle")
                        Spacer()
                        if saving { ProgressView().controlSize(.small).tint(Theme.accent) }
                    }
                }
                .disabled(saving || !settings.config.hasAccessCode)
                .listRowBackground(Theme.surface)

                Button {
                    Task { await sendTest() }
                } label: {
                    HStack {
                        Label("发送测试推送", systemImage: "paperplane")
                        Spacer()
                        if testing { ProgressView().controlSize(.small).tint(Theme.accent) }
                    }
                }
                .disabled(testing || notif.barkURL.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty || !settings.config.hasAccessCode)
                .listRowBackground(Theme.surface)

                if let note {
                    Label(note.text, systemImage: note.ok ? "checkmark.circle.fill" : "exclamationmark.triangle.fill")
                        .font(.footnote)
                        .foregroundStyle(note.ok ? .green : .red)
                        .listRowBackground(Theme.surface)
                }
            }
        }
        .scrollContentBackground(.hidden)
        .background(Theme.background)
        .scrollDismissesKeyboard(.interactively)
        .navigationTitle("消息通知")
        .navigationBarTitleDisplayMode(.inline)
        .task {
            guard !notifLoaded, !Demo.isOn, settings.config.hasAccessCode else { return }
            if let res = try? await BackendAPI.getNotifications(config: settings.config) {
                notif = res
                notifLoaded = true
            }
        }
    }

    private func save(silent: Bool) async {
        guard !Demo.isOn, settings.config.hasAccessCode else { return }
        saving = true
        defer { saving = false }
        do {
            let saved = try await BackendAPI.updateNotifications(notif, config: settings.config)
            notif = saved
            notifLoaded = true
            if !silent {
                Haptics.success()
                note = (true, saved.barkEnabled ? "已保存并开启 Bark 推送" : "已保存（当前已关闭推送）")
            }
        } catch {
            note = (false, error.localizedDescription)
        }
    }

    private func sendTest() async {
        guard !Demo.isOn, settings.config.hasAccessCode else { return }
        testing = true
        defer { testing = false }
        do {
            let cleanURL = try await BackendAPI.testNotification(
                barkURL: notif.barkURL,
                barkGroup: notif.barkGroup,
                config: settings.config
            )
            if let cleanURL, !cleanURL.isEmpty {
                notif.barkURL = cleanURL
            }
            Haptics.success()
            note = (true, "测试推送已发出，请查看手机通知栏")
        } catch {
            note = (false, error.localizedDescription)
        }
    }
}

// MARK: - 二级页 3：服务器连接与高级

private struct ConnectionAdvancedView: View {
    @Environment(SettingsStore.self) private var settings
    @Environment(ChatStore.self) private var store

    @State private var showCode = false
    @State private var codeDraft = ""
    @State private var testing = false
    @State private var note: (ok: Bool, text: String)?

    var body: some View {
        @Bindable var settings = settings
        Form {
            Section("服务端地址") {
                TextField("后端地址", text: $settings.baseURL)
                    .keyboardType(.URL)
                    .textInputAutocapitalization(.never)
                    .autocorrectionDisabled()
                    .font(.footnote)
                    .listRowBackground(Theme.surface)

                if settings.baseURL != SettingsStore.defaultServer {
                    Button("恢复默认地址") {
                        settings.baseURL = SettingsStore.defaultServer
                    }
                    .listRowBackground(Theme.surface)
                }
            }

            Section("访问令牌") {
                HStack {
                    Group {
                        if showCode {
                            TextField("访问令牌", text: $codeDraft)
                        } else {
                            SecureField("访问令牌", text: $codeDraft)
                        }
                    }
                    .textInputAutocapitalization(.never)
                    .autocorrectionDisabled()
                    .font(.footnote)
                    Button { showCode.toggle() } label: {
                        Image(systemName: showCode ? "eye.slash" : "eye")
                            .foregroundStyle(Theme.secondaryInk)
                    }
                    .buttonStyle(.plain)
                }
                .listRowBackground(Theme.surface)

                if codeDraft != settings.apiKey {
                    Button("更新访问令牌并重连") { Task { await saveCode() } }
                        .disabled(codeDraft.trimmingCharacters(in: .whitespaces).isEmpty)
                        .listRowBackground(Theme.surface)
                }
            }

            Section("连通性诊断") {
                Button {
                    Task { await test() }
                } label: {
                    HStack {
                        Label("测试服务器连接", systemImage: "antenna.radiowaves.left.and.right")
                        Spacer()
                        if testing { ProgressView().tint(Theme.accent) }
                    }
                }
                .disabled(testing || !settings.isConfigured)
                .listRowBackground(Theme.surface)

                if let note {
                    Label(note.text, systemImage: note.ok ? "checkmark.circle.fill" : "exclamationmark.triangle.fill")
                        .font(.footnote)
                        .foregroundStyle(note.ok ? .green : .red)
                        .textSelection(.enabled)
                        .listRowBackground(Theme.surface)
                }
            }
        }
        .scrollContentBackground(.hidden)
        .background(Theme.background)
        .scrollDismissesKeyboard(.interactively)
        .navigationTitle("服务器与高级")
        .navigationBarTitleDisplayMode(.inline)
        .onAppear { codeDraft = settings.apiKey }
    }

    private func saveCode() async {
        let next = codeDraft.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !next.isEmpty else { return }
        store.clearLocalSessionData()
        settings.apiKey = next
        codeDraft = next
        do {
            _ = try await settings.refreshProfile()
            _ = try await settings.refreshModels()
            store.connect(settings.config)
            Haptics.success()
            note = (true, "访问令牌已更新并重新连接")
        } catch {
            note = (false, "令牌无效：\(error.localizedDescription)")
        }
    }

    private func test() async {
        testing = true
        defer { testing = false }
        let start = Date()
        do {
            let user = try await settings.refreshProfile()
            let list = try await BackendAPI.models(config: settings.config)
            let secs = Date().timeIntervalSince(start)
            Haptics.success()
            note = (true, String(format: "已连接（%.1f 秒）· 账号「%@」，共 %d 个模型", secs, user.displayName, list.count))
        } catch {
            note = (false, "连接失败：\(error.localizedDescription)")
        }
    }
}

// MARK: - 设置 / 修改密码弹窗

private struct ChangePasswordSheet: View {
    @Environment(SettingsStore.self) private var settings
    @Environment(\.dismiss) private var dismiss

    @State private var oldPassword = ""
    @State private var newPassword = ""
    @State private var confirmPassword = ""
    @State private var rotateToken = false
    @State private var busy = false
    @State private var errorMsg: String?

    private var hasExistingPassword: Bool {
        settings.currentUser?.passwordConfigured ?? true
    }

    private var canSave: Bool {
        guard !busy else { return false }
        if hasExistingPassword && oldPassword.isEmpty { return false }
        return newPassword.count >= 6 && newPassword == confirmPassword
    }

    var body: some View {
        NavigationStack {
            Form {
                if hasExistingPassword {
                    Section("当前密码") {
                        SecureField("输入当前登录密码", text: $oldPassword)
                            .textInputAutocapitalization(.never)
                            .autocorrectionDisabled()
                            .listRowBackground(Theme.surface)
                    }
                }

                Section {
                    SecureField("输入新密码（至少 6 位）", text: $newPassword)
                        .textInputAutocapitalization(.never)
                        .autocorrectionDisabled()
                        .listRowBackground(Theme.surface)
                    SecureField("再次输入新密码", text: $confirmPassword)
                        .textInputAutocapitalization(.never)
                        .autocorrectionDisabled()
                        .listRowBackground(Theme.surface)
                    if !confirmPassword.isEmpty && confirmPassword != newPassword {
                        Text("两次输入的新密码不一致")
                            .font(.caption)
                            .foregroundStyle(.red)
                            .listRowBackground(Theme.surface)
                    }
                } header: {
                    Text("新密码")
                }

                Section {
                    Toggle("同时让其他已登录设备下线", isOn: $rotateToken)
                        .tint(Theme.accent)
                        .listRowBackground(Theme.surface)
                } footer: {
                    Text("开启后会刷新服务端访问令牌，当前手机会自动无缝更新，其他设备需用新密码重新登录。")
                }

                if let errorMsg {
                    Section {
                        Label(errorMsg, systemImage: "exclamationmark.triangle.fill")
                            .font(.footnote)
                            .foregroundStyle(.red)
                            .listRowBackground(Theme.surface)
                    }
                }
            }
            .scrollContentBackground(.hidden)
            .background(Theme.background)
            .navigationTitle(hasExistingPassword ? "修改密码" : "设置登录密码")
            .navigationBarTitleDisplayMode(.inline)
            .toolbar {
                ToolbarItem(placement: .cancellationAction) {
                    Button("取消") { dismiss() }
                }
                ToolbarItem(placement: .confirmationAction) {
                    Button {
                        Task { await save() }
                    } label: {
                        if busy {
                            ProgressView().controlSize(.small)
                        } else {
                            Text("保存")
                        }
                    }
                    .disabled(!canSave)
                }
            }
        }
    }

    private func save() async {
        busy = true
        errorMsg = nil
        defer { busy = false }
        do {
            let res = try await BackendAPI.changePassword(
                oldPassword: hasExistingPassword ? oldPassword : "",
                newPassword: newPassword,
                rotateToken: rotateToken,
                config: settings.config
            )
            settings.applyLogin(token: res.token, user: res.user)
            Haptics.success()
            dismiss()
        } catch {
            errorMsg = error.localizedDescription
        }
    }
}

extension String {
    var hiddenStripped: String {
        String(String.UnicodeScalarView(unicodeScalars.filter { $0.properties.generalCategory != .format }))
    }
}
