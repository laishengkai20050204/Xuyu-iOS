import SwiftUI

// MARK: - 二级页 1：模型与对话偏好

struct ModelAndChatSettingsView: View {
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
                        .foregroundStyle(statusNote.ok ? Theme.success : Theme.destructive)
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
                .preferredColorScheme(settings.appearanceMode.colorScheme)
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

struct NotificationSettingsView: View {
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
                        .foregroundStyle(note.ok ? Theme.success : Theme.destructive)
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

struct ConnectionAdvancedView: View {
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
                        .foregroundStyle(note.ok ? Theme.success : Theme.destructive)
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

struct ChangePasswordSheet: View {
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
                            .foregroundStyle(Theme.destructive)
                            .listRowBackground(Theme.surface)
                    }
                } header: {
                    Text("新密码")
                }

                Section {
                    Toggle("同时让其他已登录设备下线", isOn: $rotateToken)
                        .tint(Theme.accent)
                        .listRowBackground(Theme.surface)
                }

                if let errorMsg {
                    Section {
                        Label(errorMsg, systemImage: "exclamationmark.triangle.fill")
                            .font(.footnote)
                            .foregroundStyle(Theme.destructive)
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
