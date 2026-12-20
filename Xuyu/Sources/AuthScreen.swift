import SwiftUI

/// 暖纸陶土橘星芒风格账号登录与邀请码注册页：
/// 默认普通账号密码登录，支持切换邀请码注册，底部折叠保留备用访问码与服务器地址设置。
struct AuthScreen: View {
    enum Mode: String, CaseIterable, Identifiable {
        case login = "登录"
        case register = "邀请码注册"
        var id: String { rawValue }
    }

    @Environment(SettingsStore.self) private var settings
    @Environment(ChatStore.self) private var store

    @State private var mode: Mode = .login
    @State private var username = ""
    @State private var password = ""
    @State private var confirmPassword = ""
    @State private var displayName = ""
    @State private var inviteCode = ""
    @State private var showPassword = false

    @State private var showMoreOptions = false
    @State private var useAccessCode = false
    @State private var accessCodeDraft = ""

    @State private var busy = false
    @State private var errorMessage: String?

    @FocusState private var focusedField: Field?
    private enum Field { case username, password, confirm, name, invite, token }

    private var canSubmit: Bool {
        guard !busy else { return false }
        if useAccessCode {
            return !accessCodeDraft.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty
        }
        let u = username.trimmingCharacters(in: .whitespacesAndNewlines)
        switch mode {
        case .login:
            return !u.isEmpty && !password.isEmpty
        case .register:
            return u.count >= 2 && password.count >= 6 && password == confirmPassword && !inviteCode.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty
        }
    }

    var body: some View {
        @Bindable var settings = settings
        ZStack {
            AmbientBackground()

            ScrollView {
                VStack(spacing: 22) {
                    // 品牌头图
                    VStack(spacing: 12) {
                        Mascot(size: 56)
                            .appearIn(delay: 0.0, offset: 6)
                        Text("絮语")
                            .font(.system(size: 32, weight: .regular, design: .serif))
                            .foregroundStyle(Theme.ink)
                        Text(useAccessCode ? "使用访问码直连你的服务器" : (mode == .login ? "登录你的专属智能体空间" : "凭邀请码创建独立隔离账号"))
                            .font(.subheadline)
                            .foregroundStyle(Theme.secondaryInk)
                    }
                    .padding(.top, 38)

                    // 登录失效 / 切换提示
                    if let notice = settings.authNotice, !notice.isEmpty {
                        HStack(spacing: 8) {
                            Image(systemName: "info.circle.fill")
                                .foregroundStyle(Theme.accent)
                            Text(notice)
                                .font(.footnote)
                                .foregroundStyle(Theme.ink)
                            Spacer()
                        }
                        .padding(.horizontal, 14)
                        .padding(.vertical, 10)
                        .background(Theme.accentSoft, in: RoundedRectangle(cornerRadius: 13, style: .continuous))
                    }

                    // 登录卡片
                    VStack(spacing: 16) {
                        if !useAccessCode {
                            Picker("模式", selection: $mode) {
                                ForEach(Mode.allCases) { m in
                                    Text(m.rawValue).tag(m)
                                }
                            }
                            .pickerStyle(.segmented)
                            .onChange(of: mode) { _, _ in
                                Haptics.selection()
                                errorMessage = nil
                            }
                        }

                        if useAccessCode {
                            VStack(spacing: 12) {
                                inputField(
                                    icon: "key.fill",
                                    placeholder: "输入访问码（如 jrw5-…）",
                                    text: $accessCodeDraft,
                                    isSecure: !showPassword,
                                    field: .token,
                                    showEye: true
                                )
                            }
                        } else if mode == .login {
                            VStack(spacing: 12) {
                                inputField(
                                    icon: "person",
                                    placeholder: "账号 / 用户名（如 admin）",
                                    text: $username,
                                    field: .username
                                )
                                inputField(
                                    icon: "lock",
                                    placeholder: "登录密码",
                                    text: $password,
                                    isSecure: !showPassword,
                                    field: .password,
                                    showEye: true
                                )
                            }
                        } else {
                            VStack(spacing: 12) {
                                inputField(
                                    icon: "ticket",
                                    placeholder: "邀请码（向管理员获取）",
                                    text: $inviteCode,
                                    field: .invite
                                )
                                inputField(
                                    icon: "person",
                                    placeholder: "设置账号（2-32位字母/数字）",
                                    text: $username,
                                    field: .username
                                )
                                inputField(
                                    icon: "face.smiling",
                                    placeholder: "显示昵称（选填）",
                                    text: $displayName,
                                    field: .name,
                                    autocap: true
                                )
                                inputField(
                                    icon: "lock",
                                    placeholder: "设置密码（至少 6 位）",
                                    text: $password,
                                    isSecure: !showPassword,
                                    field: .password,
                                    showEye: true
                                )
                                inputField(
                                    icon: "lock.rotation",
                                    placeholder: "再次输入密码",
                                    text: $confirmPassword,
                                    isSecure: !showPassword,
                                    field: .confirm
                                )
                                if !confirmPassword.isEmpty && confirmPassword != password {
                                    Text("两次输入的密码不一致")
                                        .font(.caption)
                                        .foregroundStyle(.red)
                                        .frame(maxWidth: .infinity, alignment: .leading)
                                        .padding(.leading, 4)
                                }
                            }
                        }

                        if let errorMessage {
                            HStack(alignment: .top, spacing: 7) {
                                Image(systemName: "exclamationmark.triangle.fill")
                                    .font(.footnote)
                                    .foregroundStyle(.red)
                                    .padding(.top, 1)
                                Text(errorMessage)
                                    .font(.footnote)
                                    .foregroundStyle(.red)
                                    .multilineTextAlignment(.leading)
                                Spacer(minLength: 0)
                            }
                            .padding(.horizontal, 12)
                            .padding(.vertical, 9)
                            .background(Color.red.opacity(0.08), in: RoundedRectangle(cornerRadius: 11, style: .continuous))
                        }

                        Button {
                            Task { await submit() }
                        } label: {
                            HStack(spacing: 8) {
                                if busy {
                                    ProgressView().controlSize(.small).tint(.white)
                                }
                                Text(primaryButtonTitle)
                                    .font(.system(size: 16, weight: .semibold))
                                    .foregroundStyle(.white)
                            }
                            .frame(maxWidth: .infinity)
                            .padding(.vertical, 13)
                            .background(
                                canSubmit ? Theme.accent : Theme.tertiaryInk.opacity(0.42),
                                in: RoundedRectangle(cornerRadius: 14, style: .continuous)
                            )
                        }
                        .buttonStyle(PressableStyle(scale: 0.98))
                        .disabled(!canSubmit)
                    }
                    .padding(18)
                    .liquidGlassCard(cornerRadius: 24)

                    // 底部辅助切换与服务器地址
                    VStack(spacing: 12) {
                        Button {
                            Haptics.selection()
                            withAnimation(.snappy(duration: 0.22)) {
                                useAccessCode.toggle()
                                errorMessage = nil
                            }
                        } label: {
                            Text(useAccessCode ? "改用账号密码登录" : "有访问码？改用访问码直连")
                                .font(.footnote.weight(.medium))
                                .foregroundStyle(Theme.secondaryInk)
                        }
                        .buttonStyle(.plain)

                        DisclosureGroup("服务器地址", isExpanded: $showMoreOptions) {
                            VStack(alignment: .leading, spacing: 8) {
                                TextField("后端地址", text: $settings.baseURL)
                                    .keyboardType(.URL)
                                    .textInputAutocapitalization(.never)
                                    .autocorrectionDisabled()
                                    .font(.footnote)
                                    .padding(.horizontal, 12)
                                    .padding(.vertical, 9)
                                    .background(Theme.surface, in: RoundedRectangle(cornerRadius: 11, style: .continuous))
                                    .overlay {
                                        RoundedRectangle(cornerRadius: 11, style: .continuous)
                                            .strokeBorder(Theme.hairline, lineWidth: 0.8)
                                    }
                                if settings.baseURL != SettingsStore.defaultServer {
                                    Button("恢复默认服务器地址") {
                                        settings.baseURL = SettingsStore.defaultServer
                                    }
                                    .font(.caption.weight(.medium))
                                    .foregroundStyle(Theme.accent)
                                }
                            }
                            .padding(.top, 8)
                        }
                        .font(.footnote)
                        .foregroundStyle(Theme.tertiaryInk)
                        .tint(Theme.accent)
                        .padding(.horizontal, 6)
                    }

                    Spacer(minLength: 30)
                }
                .padding(.horizontal, 22)
            }
            .scrollDismissesKeyboard(.interactively)
        }
    }

    private var primaryButtonTitle: String {
        if busy {
            return useAccessCode ? "正在连接…" : (mode == .login ? "正在登录…" : "正在创建账号…")
        }
        if useAccessCode { return "连接并进入" }
        return mode == .login ? "登录" : "注册并进入"
    }

    private func inputField(
        icon: String,
        placeholder: String,
        text: Binding<String>,
        isSecure: Bool = false,
        field: Field,
        showEye: Bool = false,
        autocap: Bool = false
    ) -> some View {
        HStack(spacing: 10) {
            Image(systemName: icon)
                .font(.system(size: 14.5))
                .foregroundStyle(Theme.tertiaryInk)
                .frame(width: 20)

            Group {
                if isSecure {
                    SecureField(placeholder, text: text)
                } else {
                    TextField(placeholder, text: text)
                }
            }
            .font(.system(size: 15.5))
            .foregroundStyle(Theme.ink)
            .tint(Theme.accent)
            .textInputAutocapitalization(autocap ? .words : .never)
            .autocorrectionDisabled()
            .focused($focusedField, equals: field)
            .submitLabel(field == .password || field == .confirm || field == .token ? .go : .next)
            .onSubmit {
                if canSubmit {
                    Task { await submit() }
                }
            }

            if showEye {
                Button {
                    showPassword.toggle()
                } label: {
                    Image(systemName: showPassword ? "eye.slash" : "eye")
                        .font(.system(size: 14))
                        .foregroundStyle(Theme.tertiaryInk)
                }
                .buttonStyle(.plain)
            }
        }
        .padding(.horizontal, 13)
        .padding(.vertical, 12)
        .background(Theme.surface, in: RoundedRectangle(cornerRadius: 13, style: .continuous))
        .overlay {
            RoundedRectangle(cornerRadius: 13, style: .continuous)
                .strokeBorder(focusedField == field ? Theme.accent.opacity(0.75) : Theme.hairline, lineWidth: 0.9)
        }
    }

    private func submit() async {
        focusedField = nil
        errorMessage = nil
        busy = true
        defer { busy = false }

        do {
            let token: String
            let user: UserProfile

            if useAccessCode {
                let rawTok = accessCodeDraft.trimmingCharacters(in: .whitespacesAndNewlines)
                var testCfg = settings.config
                testCfg.apiKey = rawTok
                user = try await BackendAPI.me(config: testCfg)
                token = rawTok
            } else if mode == .login {
                let res = try await BackendAPI.login(
                    username: username.trimmingCharacters(in: .whitespacesAndNewlines),
                    password: password,
                    config: settings.config
                )
                token = res.token
                user = res.user
            } else {
                guard password == confirmPassword else {
                    errorMessage = "两次输入的密码不一致。"
                    return
                }
                let res = try await BackendAPI.register(
                    username: username.trimmingCharacters(in: .whitespacesAndNewlines),
                    password: password,
                    name: displayName.trimmingCharacters(in: .whitespacesAndNewlines),
                    inviteCode: inviteCode.trimmingCharacters(in: .whitespacesAndNewlines),
                    config: settings.config
                )
                token = res.token
                user = res.user
            }

            Haptics.success()
            store.clearLocalSessionData()
            settings.applyLogin(token: token, user: user)
            try? await settings.refreshModels()
            store.connect(settings.config)
        } catch {
            errorMessage = error.localizedDescription
        }
    }
}
