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
    @State private var memoryCount: Int = 0
    @State private var memoryEnabled: Bool = true
    @State private var skillCount: Int = 0
    @State private var enabledSkillCount: Int = 0
    @State private var usageSummary: UsageSummaryResponse? = nil

    private var usageRowSubtitle: String {
        guard let u = usageSummary else { return "查看明细" }
        func fmt(_ v: Double) -> String {
            v < 0.01 ? String(format: "$%.4f", v) : String(format: "$%.2f", v)
        }
        if let q = u.weeklyQuota {
            if q.limitUsd > 0 {
                if q.usedUsd >= q.limitUsd {
                    return "本周已达上限 \(fmt(q.limitUsd))"
                }
                let pct = Int((q.usedRatio * 100.0).rounded())
                return "本周 \(fmt(q.usedUsd)) / \(fmt(q.limitUsd))（\(pct)%）"
            }
            return "本周 \(fmt(q.usedUsd)) · 不限"
        }
        let today = u.today.costUsd
        let total = u.allTime.costUsd
        if total <= 0 { return "暂无记录" }
        return "今日 \(fmt(today)) · 累计 \(fmt(total))"
    }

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
                                MemorySettingsView(memoryCount: $memoryCount, memoryEnabled: $memoryEnabled)
                                    .environment(settings)
                            } label: {
                                navRow(
                                    icon: "brain.head.profile",
                                    tint: Theme.accent,
                                    title: "长期记忆",
                                    subtitle: !memoryEnabled ? "已关闭" : (memoryCount > 0 ? "已记住 \(memoryCount) 条" : "暂无记忆")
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
                                    tint: Theme.accent,
                                    title: "自定义 MCP",
                                    subtitle: enabledMCPCount > 0 ? "已启用 \(enabledMCPCount) 个" : (mcpServers.isEmpty ? "未配置" : "共 \(mcpServers.count) 个")
                                )
                            }
                            .buttonStyle(.plain)

                            rowDivider

                            NavigationLink {
                                SkillsSettingsView(skillCount: $skillCount, enabledSkillCount: $enabledSkillCount)
                                    .environment(settings)
                            } label: {
                                navRow(
                                    icon: "book.pages.fill",
                                    tint: Theme.accent,
                                    title: "技能库（Skills）",
                                    subtitle: skillCount > 0 ? "已启用 \(enabledSkillCount)/\(skillCount)" : "按需加载"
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
                                    tint: Theme.accent,
                                    title: "消息通知（Bark）",
                                    subtitle: notif.barkEnabled ? "已开启" : "未开启"
                                )
                            }
                            .buttonStyle(.plain)

                            rowDivider

                            NavigationLink {
                                ScheduleSettingsView()
                                    .environment(settings)
                            } label: {
                                navRow(
                                    icon: "clock.badge.checkmark",
                                    tint: Theme.accent,
                                    title: "定时任务",
                                    subtitle: "定时执行与推送"
                                )
                            }
                            .buttonStyle(.plain)

                            rowDivider

                            NavigationLink {
                                FileDownloadCenter()
                                    .environment(settings)
                            } label: {
                                navRow(icon: "arrow.down.circle", tint: Theme.accent,
                                    title: "文件下载与缓存", subtitle: "后台下载与本地文件")
                            }
                            .buttonStyle(.plain)

                            rowDivider

                            NavigationLink {
                                UsageSettingsView(initialSummary: usageSummary) { updated in
                                    usageSummary = updated
                                }
                                .environment(settings)
                            } label: {
                                navRow(
                                    icon: "chart.bar.fill",
                                    tint: Theme.accent,
                                    title: "额度与用量",
                                    subtitle: usageRowSubtitle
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
                                    tint: Theme.accent,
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
                        .foregroundStyle(Theme.destructive)
                        .frame(maxWidth: .infinity)
                        .padding(.vertical, 13)
                        .background(Theme.surface, in: RoundedRectangle(cornerRadius: 16, style: .continuous))
                        .overlay {
                            RoundedRectangle(cornerRadius: 16, style: .continuous)
                                .strokeBorder(Theme.hairline, lineWidth: 0.8)
                        }
                    }
                    .buttonStyle(PressableStyle(scale: 0.985))

                    Text("絮语 \(appVersion)")
                        .font(.system(size: 12, weight: .medium))
                        .foregroundStyle(Theme.tertiaryInk)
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
                Text("数据保留在服务器上，下次登录可恢复。")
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

            VStack(alignment: .leading, spacing: 3) {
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
        if let mem = try? await BackendAPI.listMemories(config: settings.config) {
            memoryCount = mem.data.count
            memoryEnabled = mem.settings.enabled
        }
        if let sk = try? await BackendAPI.listSkills(config: settings.config) {
            skillCount = sk.count
            enabledSkillCount = sk.filter(\.enabled).count
        }
        if let usg = try? await BackendAPI.getUsageSummary(days: 30, config: settings.config) {
            usageSummary = usg
        }
    }
}

extension String {
    var hiddenStripped: String {
        String(String.UnicodeScalarView(unicodeScalars.filter { $0.properties.generalCategory != .format }))
    }
}
