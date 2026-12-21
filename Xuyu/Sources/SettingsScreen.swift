import SwiftUI

struct SettingsScreen: View {
    @Environment(SettingsStore.self) private var settings
    @Environment(ChatStore.self) private var store
    @Environment(\.dismiss) private var dismiss

    @State private var loadingModels = false
    @State private var testing = false
    @State private var note: (ok: Bool, text: String)?
    @State private var showCode = false
    @State private var codeDraft = ""
    @State private var showPasswordSheet = false
    @State private var confirmSignOut = false

    @State private var notif = NotificationSettings.empty
    @State private var notifLoaded = false
    @State private var notifSaving = false
    @State private var notifTesting = false
    @State private var notifNote: (ok: Bool, text: String)?

    var body: some View {
        @Bindable var settings = settings
        NavigationStack {
            Form {
                // 账号分区
                Section {
                    if let user = settings.currentUser {
                        HStack(spacing: 12) {
                            ZStack {
                                Circle()
                                    .fill(Theme.accentSoft)
                                    .frame(width: 44, height: 44)
                                Text(user.avatarLetter)
                                    .font(.system(size: 18, weight: .semibold, design: .serif))
                                    .foregroundStyle(Theme.accent)
                            }
                            VStack(alignment: .leading, spacing: 3) {
                                HStack(spacing: 6) {
                                    Text(user.displayName)
                                        .font(.system(size: 16, weight: .semibold))
                                        .foregroundStyle(Theme.ink)
                                    Text("@\(user.handle)")
                                        .font(.system(size: 13))
                                        .foregroundStyle(Theme.secondaryInk)
                                }
                                Text(user.badgeText)
                                    .font(.system(size: 11.5, weight: .medium))
                                    .foregroundStyle(user.isFullTools ? Theme.accent : Theme.secondaryInk)
                                    .padding(.horizontal, 8)
                                    .padding(.vertical, 2)
                                    .background(
                                        user.isFullTools ? Theme.accentSoft : Theme.surfaceSubtle,
                                        in: Capsule()
                                    )
                            }
                            Spacer()
                        }
                        .padding(.vertical, 2)
                        .listRowBackground(Theme.surface)

                        Button {
                            showPasswordSheet = true
                        } label: {
                            Label(
                                user.passwordConfigured ? "修改登录密码" : "设置登录密码",
                                systemImage: "key"
                            )
                        }
                        .listRowBackground(Theme.surface)
                    }

                    Button(role: .destructive) {
                        confirmSignOut = true
                    } label: {
                        Label("退出登录 / 切换账号", systemImage: "rectangle.portrait.and.arrow.right")
                    }
                    .listRowBackground(Theme.surface)
                } header: {
                    Text("账号")
                } footer: {
                    if let user = settings.currentUser, !user.passwordConfigured {
                        Text("当前账号尚未设置登录密码，建议现在设置密码，以后可直接用「\(user.handle) + 密码」登录。")
                    } else {
                        Text("每个账号拥有完全隔离的对话记录、文件工作区与长期记忆。切换账号会自动清理本机缓存。")
                    }
                }

                // 模型分区
                Section("模型") {
                    if settings.knownModels.isEmpty {
                        Text(settings.config.hasAccessCode ? "还没读到模型列表" : "登录后自动读取")
                            .foregroundStyle(Theme.secondaryInk)
                            .listRowBackground(Theme.surface)
                    } else {
                        Picker("当前模型", selection: $settings.model) {
                            if !settings.knownModels.contains(settings.model) {
                                Text(settings.model.isEmpty ? "未选择" : settings.label(settings.model)).tag(settings.model)
                            }
                            ForEach(settings.modelGroups, id: \.0) { group, items in
                                Section(group) {
                                    ForEach(items) { m in Text(m.label).tag(m.id) }
                                }
                            }
                        }
                        .pickerStyle(.navigationLink)
                        .listRowBackground(Theme.surface)
                    }
                    Button {
                        Task { await loadModels() }
                    } label: {
                        HStack {
                            Text("刷新模型列表")
                            Spacer()
                            if loadingModels { ProgressView().tint(Theme.accent) }
                        }
                    }
                    .disabled(loadingModels || !settings.config.hasAccessCode)
                    .listRowBackground(Theme.surface)

                    Button {
                        Task { await test() }
                    } label: {
                        HStack {
                            Text("测试连接")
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

                // 对话与外观偏好
                Section {
                    Picker("外观模式", selection: $settings.appearance) {
                        ForEach(AppearanceMode.allCases) { mode in
                            Text(mode.label).tag(mode.rawValue)
                        }
                    }
                    .listRowBackground(Theme.surface)

                    Picker("默认思考强度", selection: $settings.effort) {
                        ForEach(ThinkingEffort.allCases) { level in
                            Text(level.label).tag(level.rawValue)
                        }
                    }
                    .listRowBackground(Theme.surface)

                    TextField("系统提示词（可留空）", text: $settings.systemPrompt, axis: .vertical)
                        .lineLimit(2...6)
                        .listRowBackground(Theme.surface)
                    VStack(alignment: .leading) {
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
                    Text("对话")
                } footer: {
                    Text("温度越低回答越稳定，越高越发散。")
                }

                // Bark 后台完成通知
                Section {
                    Toggle(isOn: $notif.barkEnabled) {
                        Label("任务完成推送（Bark）", systemImage: "bell.badge")
                    }
                    .tint(Theme.accent)
                    .disabled(notifSaving)
                    .onChange(of: notif.barkEnabled) { _, enabled in
                        guard notifLoaded else { return }
                        if !enabled {
                            Task { await saveNotifications(silent: true) }
                        } else if !notif.barkURL.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty {
                            Task { await saveNotifications(silent: false) }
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

                    HStack(spacing: 12) {
                        Button {
                            Task { await saveNotifications(silent: false) }
                        } label: {
                            HStack(spacing: 6) {
                                if notifSaving { ProgressView().controlSize(.small).tint(Theme.accent) }
                                Text("保存通知配置")
                            }
                            .frame(maxWidth: .infinity)
                        }
                        .disabled(notifSaving || !settings.config.hasAccessCode)

                        Divider().frame(height: 18)

                        Button {
                            Task { await sendTestBark() }
                        } label: {
                            HStack(spacing: 6) {
                                if notifTesting { ProgressView().controlSize(.small).tint(Theme.accent) }
                                Text("发测试推送")
                            }
                            .frame(maxWidth: .infinity)
                        }
                        .disabled(notifTesting || notif.barkURL.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty || !settings.config.hasAccessCode)
                    }
                    .buttonStyle(.borderless)
                    .listRowBackground(Theme.surface)

                    if let notifNote {
                        Label(notifNote.text, systemImage: notifNote.ok ? "checkmark.circle.fill" : "exclamationmark.triangle.fill")
                            .font(.footnote)
                            .foregroundStyle(notifNote.ok ? .green : .red)
                            .listRowBackground(Theme.surface)
                    }
                } header: {
                    Text("消息通知")
                } footer: {
                    Text("每个账号独立配置。后台跑深度任务完成后自动经 Bark 推送提醒，点通知可直接跳回对应对话。")
                }

                // 高级与版本
                Section {
                    DisclosureGroup("高级") {
                        TextField("后端地址", text: $settings.baseURL)
                            .keyboardType(.URL)
                            .textInputAutocapitalization(.never)
                            .autocorrectionDisabled()
                            .font(.footnote)
                        if settings.baseURL != SettingsStore.defaultServer {
                            Button("恢复默认地址") { settings.baseURL = SettingsStore.defaultServer }
                        }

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

                        if codeDraft != settings.apiKey {
                            Button("更新访问令牌并重连") { Task { await saveCode() } }
                                .disabled(codeDraft.trimmingCharacters(in: .whitespaces).isEmpty)
                        }
                    }
                    .listRowBackground(Theme.surface)

                    LabeledContent("版本", value: appVersion)
                        .listRowBackground(Theme.surface)
                } footer: {
                    Text("絮语 · 对话同步保存在你的服务器上。")
                }
            }
            .scrollContentBackground(.hidden)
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
            .scrollDismissesKeyboard(.interactively)
            .onAppear {
                codeDraft = settings.apiKey
                Task {
                    _ = try? await settings.refreshProfile()
                    await loadNotifications()
                }
            }
            .sheet(isPresented: $showPasswordSheet) {
                ChangePasswordSheet()
                    .environment(settings)
                    .tint(Theme.accent)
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
                Text("你的对话仍安全保存在服务器上，下次登录会自动恢复。")
            }
        }
    }

    private var appVersion: String {
        let info = Bundle.main.infoDictionary
        let v = info?["CFBundleShortVersionString"] as? String ?? "?"
        let b = info?["CFBundleVersion"] as? String ?? "?"
        return "\(v)（\(b)）"
    }

    private func saveCode() async {
        let next = codeDraft.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !next.isEmpty else { return }
        store.clearLocalSessionData()
        settings.apiKey = next
        codeDraft = next
        do {
            _ = try await settings.refreshProfile()
            await loadModels()
            store.connect(settings.config)
        } catch {
            note = (false, "令牌无效：\(error.localizedDescription)")
        }
    }

    private func loadModels() async {
        loadingModels = true
        defer { loadingModels = false }
        do {
            let list = try await settings.refreshModels()
            note = (true, "已连接，找到 \(list.count) 个模型")
        } catch {
            note = (false, "连接失败：\(error.localizedDescription)")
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
            note = (true, String(format: "已连接（%.1f 秒）· 账号「%@」，共 %d 个模型", secs, user.displayName, list.count))
        } catch {
            note = (false, "连接失败：\(error.localizedDescription)")
        }
    }

    private func loadNotifications() async {
        guard !Demo.isOn, settings.config.hasAccessCode else { return }
        if let res = try? await BackendAPI.getNotifications(config: settings.config) {
            notif = res
            notifLoaded = true
        }
    }

    private func saveNotifications(silent: Bool) async {
        guard !Demo.isOn, settings.config.hasAccessCode else { return }
        notifSaving = true
        defer { notifSaving = false }
        do {
            let saved = try await BackendAPI.updateNotifications(notif, config: settings.config)
            notif = saved
            notifLoaded = true
            if !silent {
                Haptics.success()
                notifNote = (true, saved.barkEnabled ? "已保存并开启 Bark 推送" : "已保存（当前已关闭推送）")
            }
        } catch {
            notifNote = (false, error.localizedDescription)
        }
    }

    private func sendTestBark() async {
        guard !Demo.isOn, settings.config.hasAccessCode else { return }
        notifTesting = true
        defer { notifTesting = false }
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
            notifNote = (true, "测试推送已发出，请查看手机通知栏")
        } catch {
            notifNote = (false, error.localizedDescription)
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
