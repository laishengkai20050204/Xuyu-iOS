import SwiftUI
import UIKit

/// 按需技能库管理页（Obsidian & Ivory Monochrome）。
/// 支持查看内置/全局/自定义技能、一键启停、预览 SKILL.md 规范、新建编辑与删除自定义技能。
struct SkillsSettingsView: View {
    @Environment(SettingsStore.self) private var settings

    @Binding var skillCount: Int
    @Binding var enabledSkillCount: Int

    @State private var skills: [SkillItem] = []
    @State private var filterSource: String = "all"
    @State private var query: String = ""
    @State private var loading = false
    @State private var loadedOnce = false
    @State private var openRowID: String?
    @State private var togglingNames: Set<String> = []

    @State private var viewingDetail: SkillDetailItem?
    @State private var loadingDetailName: String?
    @State private var showCreateSheet = false
    @State private var editingDetail: SkillDetailItem?
    @State private var errorTip: String?

    @State private var pendingDeleteItem: SkillItem?
    @State private var pendingDeleteTask: Task<Void, Never>?

    private var visibleSkills: [SkillItem] {
        let base = skills.filter { $0.name != pendingDeleteItem?.name }
        let bySrc: [SkillItem]
        switch filterSource {
        case "builtin":
            bySrc = base.filter { $0.source != "user" }
        case "user":
            bySrc = base.filter { $0.source == "user" }
        default:
            bySrc = base
        }
        let q = query.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !q.isEmpty else { return bySrc }
        return bySrc.filter {
            $0.name.localizedCaseInsensitiveContains(q) ||
            $0.description.localizedCaseInsensitiveContains(q) ||
            $0.aliases.contains(where: { $0.localizedCaseInsensitiveContains(q) })
        }
    }

    var body: some View {
        ZStack {
            Theme.background.ignoresSafeArea()

            ScrollView {
                VStack(alignment: .leading, spacing: 14) {
                    introBanner
                    filterBar

                    if loading && !loadedOnce {
                        HStack {
                            Spacer()
                            ProgressView().tint(Theme.secondaryInk)
                            Spacer()
                        }
                        .padding(.vertical, 36)
                    } else if visibleSkills.isEmpty {
                        emptyCard
                    } else {
                        LazyVStack(spacing: 10) {
                            ForEach(visibleSkills) { item in
                                skillRowContainer(item)
                            }
                        }
                    }
                }
                .padding(.horizontal, 16)
                .padding(.top, 10)
                .padding(.bottom, pendingDeleteItem == nil ? 24 : 84)
            }
            .refreshable {
                openRowID = nil
                await loadSkills()
            }
            .onChange(of: query) { _, _ in openRowID = nil }
            .onChange(of: filterSource) { _, _ in openRowID = nil }
        }
        .navigationTitle("技能库")
        .navigationBarTitleDisplayMode(.inline)
        .searchable(text: $query, prompt: "搜索技能名称或用途")
        .toolbar {
            ToolbarItem(placement: .topBarTrailing) {
                Button {
                    Haptics.tap()
                    showCreateSheet = true
                } label: {
                    Image(systemName: "plus")
                        .font(.system(size: 16, weight: .semibold))
                        .foregroundStyle(Theme.ink)
                }
                .accessibilityLabel("新建自定义技能")
            }
        }
        .overlay(alignment: .bottom) {
            undoDeleteToast
        }
        .animation(.snappy(duration: 0.24), value: pendingDeleteItem?.name)
        .task {
            await loadSkills()
        }
        .onDisappear {
            commitPendingDelete()
        }
        .sheet(item: $viewingDetail) { detail in
            SkillDetailSheet(
                detail: detail,
                onEdit: detail.editable ? {
                    viewingDetail = nil
                    editingDetail = detail
                } : nil
            )
            .preferredColorScheme(settings.appearanceMode.colorScheme)
        }
        .sheet(isPresented: $showCreateSheet) {
            SkillEditorSheet(initial: nil) { name, desc, aliases, reqFull, content in
                await saveCustomSkill(
                    name: name,
                    description: desc,
                    aliases: aliases,
                    requiresFull: reqFull,
                    content: content
                )
            }
            .preferredColorScheme(settings.appearanceMode.colorScheme)
        }
        .sheet(item: $editingDetail) { detail in
            SkillEditorSheet(initial: detail) { name, desc, aliases, reqFull, content in
                await saveCustomSkill(
                    name: name,
                    description: desc,
                    aliases: aliases,
                    requiresFull: reqFull,
                    content: content
                )
            }
            .preferredColorScheme(settings.appearanceMode.colorScheme)
        }
        .alert("操作失败", isPresented: Binding(get: { errorTip != nil }, set: { if !$0 { errorTip = nil } })) {
            Button("好", role: .cancel) {}
        } message: {
            Text(errorTip ?? "")
        }
    }

    // MARK: - 顶部说明条与筛选

    private var introBanner: some View {
        HStack(alignment: .top, spacing: 11) {
            Image(systemName: "sparkles.rectangle.stack")
                .font(.system(size: 16, weight: .medium))
                .foregroundStyle(Theme.accent)
                .padding(.top, 2)
            VStack(alignment: .leading, spacing: 3) {
                Text("渐进式按需加载（零日常额度浪费）")
                    .font(.system(size: 13.5, weight: .semibold))
                    .foregroundStyle(Theme.ink)
                Text("闲聊时仅给 AI 极简目录，只有匹配到专业任务时才读取对应 SKILL.md；也可在对话中让 AI 自动沉淀新技能。")
                    .font(.system(size: 12))
                    .foregroundStyle(Theme.secondaryInk)
                    .lineSpacing(2.5)
            }
        }
        .padding(13)
        .frame(maxWidth: .infinity, alignment: .leading)
        .background(Theme.surface, in: RoundedRectangle(cornerRadius: 15, style: .continuous))
        .overlay {
            RoundedRectangle(cornerRadius: 15, style: .continuous)
                .strokeBorder(Theme.hairline, lineWidth: 0.8)
        }
    }

    private var filterBar: some View {
        let base = skills.filter { $0.name != pendingDeleteItem?.name }
        let builtinCount = base.filter { $0.source != "user" }.count
        let userCount = base.filter { $0.source == "user" }.count
        return HStack(spacing: 8) {
            filterPill(id: "all", label: "全部", count: base.count)
            filterPill(id: "builtin", label: "内置/全局", count: builtinCount)
            filterPill(id: "user", label: "自定义", count: userCount)
            Spacer(minLength: 0)
        }
    }

    private func filterPill(id: String, label: String, count: Int) -> some View {
        let active = filterSource == id
        return Button {
            Haptics.selection()
            withAnimation(.snappy(duration: 0.2)) {
                filterSource = id
            }
        } label: {
            HStack(spacing: 5) {
                Text(label)
                    .font(.system(size: 13, weight: active ? .semibold : .medium))
                if count > 0 {
                    Text("\(count)")
                        .font(.system(size: 11, weight: .semibold, design: .rounded))
                        .opacity(active ? 0.85 : 0.65)
                }
            }
            .foregroundStyle(active ? Theme.onAccent : Theme.secondaryInk)
            .padding(.horizontal, 12)
            .padding(.vertical, 7)
            .background(active ? Theme.accent : Theme.surface, in: Capsule())
            .overlay {
                if !active {
                    Capsule().strokeBorder(Theme.hairline, lineWidth: 0.7)
                }
            }
            .contentShape(Capsule())
        }
        .buttonStyle(.plain)
    }

    // MARK: - 列表行

    @ViewBuilder
    private func skillRowContainer(_ item: SkillItem) -> some View {
        if item.editable {
            SwipeActionRow(
                rowID: item.name,
                openID: $openRowID,
                cornerRadius: 15,
                actionWidth: 58,
                actions: [
                    SwipeRowAction(
                        id: "edit-\(item.name)",
                        title: "编辑",
                        icon: "pencil",
                        tint: Theme.secondaryInk
                    ) {
                        openSkillDetail(item.name, forEditing: true)
                    },
                    SwipeRowAction(
                        id: "del-\(item.name)",
                        title: "删除",
                        icon: "trash",
                        tint: Theme.destructive,
                        role: .destructive
                    ) {
                        scheduleDelete(item)
                    },
                ]
            ) {
                skillRow(item)
            }
        } else {
            skillRow(item)
        }
    }

    private func skillRow(_ item: SkillItem) -> some View {
        HStack(alignment: .center, spacing: 10) {
            Button {
                Haptics.tap()
                openSkillDetail(item.name, forEditing: false)
            } label: {
                HStack(alignment: .top, spacing: 11) {
                    ZStack {
                        RoundedRectangle(cornerRadius: 10, style: .continuous)
                            .fill(item.enabled ? Theme.accentSoft : Theme.surfaceSubtle)
                            .frame(width: 36, height: 36)
                        if loadingDetailName == item.name {
                            ProgressView().controlSize(.mini).tint(Theme.accent)
                        } else {
                            Image(systemName: item.iconName)
                                .font(.system(size: 15, weight: .medium))
                                .foregroundStyle(item.enabled ? Theme.accent : Theme.tertiaryInk)
                        }
                    }

                    VStack(alignment: .leading, spacing: 4) {
                        HStack(spacing: 6) {
                            Text(item.name)
                                .font(.system(size: 14.5, weight: .semibold, design: .monospaced))
                                .foregroundStyle(item.enabled ? Theme.ink : Theme.secondaryInk)
                                .lineLimit(1)
                            Text(item.sourceLabel)
                                .font(.system(size: 10.5, weight: .semibold))
                                .foregroundStyle(item.editable ? Theme.accent : Theme.secondaryInk)
                                .padding(.horizontal, 6)
                                .padding(.vertical, 2)
                                .background(
                                    item.editable ? Theme.accentSoft : Theme.surfaceSubtle,
                                    in: Capsule()
                                )
                            if !item.resources.isEmpty {
                                Text("\(item.resources.count) 附件")
                                    .font(.system(size: 10.5))
                                    .foregroundStyle(Theme.tertiaryInk)
                            }
                        }

                        Text(item.description)
                            .font(.system(size: 12.5))
                            .foregroundStyle(Theme.secondaryInk)
                            .lineLimit(2)
                            .multilineTextAlignment(.leading)
                    }

                    Spacer(minLength: 4)
                }
                .contentShape(Rectangle())
            }
            .buttonStyle(.plain)

            Toggle("", isOn: Binding(
                get: { item.enabled },
                set: { newVal in
                    toggleSkill(item, enabled: newVal)
                }
            ))
            .labelsHidden()
            .tint(Theme.accent)
            .disabled(togglingNames.contains(item.name))
        }
        .padding(12)
        .background(Theme.surface, in: RoundedRectangle(cornerRadius: 15, style: .continuous))
        .overlay {
            RoundedRectangle(cornerRadius: 15, style: .continuous)
                .strokeBorder(Theme.hairline, lineWidth: 0.8)
        }
        .opacity(item.enabled ? 1.0 : 0.72)
    }

    private var emptyCard: some View {
        VStack(spacing: 10) {
            Image(systemName: "book.pages")
                .font(.system(size: 28, weight: .light))
                .foregroundStyle(Theme.tertiaryInk)
            Text(query.isEmpty ? "暂无对应技能" : "未找到匹配的技能")
                .font(.system(size: 14.5, weight: .medium))
                .foregroundStyle(Theme.secondaryInk)
            if query.isEmpty {
                Text("点击右上角「+」新建自定义工作流，或在对话中直接让 AI 帮你沉淀技能。")
                    .font(.system(size: 12.5))
                    .foregroundStyle(Theme.tertiaryInk)
                    .multilineTextAlignment(.center)
            }
        }
        .frame(maxWidth: .infinity)
        .padding(.vertical, 40)
        .padding(.horizontal, 20)
        .background(Theme.surface, in: RoundedRectangle(cornerRadius: 16, style: .continuous))
        .overlay {
            RoundedRectangle(cornerRadius: 16, style: .continuous)
                .strokeBorder(Theme.hairline, lineWidth: 0.8)
        }
    }

    @ViewBuilder
    private var undoDeleteToast: some View {
        if let pending = pendingDeleteItem {
            HStack(spacing: 10) {
                Text("已删除技能「\(pending.name)」")
                    .font(.system(size: 13.5, weight: .medium))
                    .foregroundStyle(Theme.ink)
                    .lineLimit(1)
                Spacer(minLength: 4)
                Button {
                    Haptics.selection()
                    undoDelete()
                } label: {
                    Text("撤销")
                        .font(.system(size: 13, weight: .semibold))
                        .foregroundStyle(Theme.accent)
                        .padding(.horizontal, 10)
                        .padding(.vertical, 5)
                        .background(Theme.accentSoft, in: Capsule())
                        .contentShape(Capsule())
                }
                .buttonStyle(.plain)
            }
            .padding(.horizontal, 14)
            .padding(.vertical, 10)
            .liquidGlassCard(cornerRadius: 16)
            .padding(.horizontal, 16)
            .padding(.bottom, 14)
            .transition(.move(edge: .bottom).combined(with: .opacity))
        }
    }

    // MARK: - 网络交互

    private func syncCounters() {
        let active = skills.filter { $0.name != pendingDeleteItem?.name }
        skillCount = active.count
        enabledSkillCount = active.filter(\.enabled).count
    }

    private func loadSkills() async {
        guard !Demo.isOn, settings.config.hasAccessCode else { return }
        loading = true
        defer {
            loading = false
            loadedOnce = true
        }
        do {
            skills = try await BackendAPI.listSkills(config: settings.config)
            syncCounters()
        } catch {
            if !loadedOnce {
                errorTip = "读取技能库失败，请稍后重试。"
            }
        }
    }

    private func toggleSkill(_ item: SkillItem, enabled: Bool) {
        Haptics.selection()
        if let idx = skills.firstIndex(where: { $0.name == item.name }) {
            skills[idx].enabled = enabled
            syncCounters()
        }
        togglingNames.insert(item.name)
        Task {
            defer { togglingNames.remove(item.name) }
            do {
                let updated = try await BackendAPI.toggleSkill(name: item.name, enabled: enabled, config: settings.config)
                if let idx = skills.firstIndex(where: { $0.name == item.name }) {
                    skills[idx].enabled = updated.enabled
                    syncCounters()
                }
            } catch {
                if let idx = skills.firstIndex(where: { $0.name == item.name }) {
                    skills[idx].enabled = !enabled
                    syncCounters()
                }
                errorTip = "切换技能状态失败，请稍后重试。"
            }
        }
    }

    private func openSkillDetail(_ name: String, forEditing: Bool) {
        guard loadingDetailName == nil else { return }
        loadingDetailName = name
        Task {
            defer { loadingDetailName = nil }
            do {
                let detail = try await BackendAPI.getSkill(name: name, config: settings.config)
                if forEditing {
                    editingDetail = detail
                } else {
                    viewingDetail = detail
                }
            } catch {
                errorTip = "加载技能详情失败，请稍后重试。"
            }
        }
    }

    private func saveCustomSkill(
        name: String,
        description: String,
        aliases: String,
        requiresFull: Bool,
        content: String
    ) async -> Bool {
        do {
            _ = try await BackendAPI.saveSkill(
                name: name,
                description: description,
                content: content,
                aliases: aliases,
                requiresFull: requiresFull,
                enabled: true,
                config: settings.config
            )
            await loadSkills()
            Haptics.success()
            return true
        } catch {
            errorTip = error.localizedDescription
            return false
        }
    }

    private func scheduleDelete(_ item: SkillItem) {
        commitPendingDelete()
        openRowID = nil
        withAnimation(.snappy(duration: 0.24)) {
            pendingDeleteItem = item
        }
        syncCounters()
        let targetName = item.name
        pendingDeleteTask = Task { @MainActor in
            try? await Task.sleep(nanoseconds: 3_500_000_000)
            guard !Task.isCancelled else { return }
            if pendingDeleteItem?.name == targetName {
                withAnimation(.snappy(duration: 0.2)) {
                    pendingDeleteItem = nil
                }
                pendingDeleteTask = nil
                deleteRemote(name: targetName)
            }
        }
    }

    private func undoDelete() {
        pendingDeleteTask?.cancel()
        pendingDeleteTask = nil
        withAnimation(.snappy(duration: 0.24)) {
            pendingDeleteItem = nil
        }
        syncCounters()
    }

    private func commitPendingDelete() {
        pendingDeleteTask?.cancel()
        pendingDeleteTask = nil
        if let prev = pendingDeleteItem {
            pendingDeleteItem = nil
            deleteRemote(name: prev.name)
        }
    }

    private func deleteRemote(name: String) {
        skills.removeAll { $0.name == name }
        syncCounters()
        Task {
            try? await BackendAPI.deleteSkill(name: name, config: settings.config)
        }
    }
}

// MARK: - 技能详情预览 Sheet

private struct SkillDetailSheet: View {
    let detail: SkillDetailItem
    let onEdit: (() -> Void)?

    @Environment(\.dismiss) private var dismiss
    @State private var copied = false

    var body: some View {
        NavigationStack {
            ScrollView {
                VStack(alignment: .leading, spacing: 14) {
                    VStack(alignment: .leading, spacing: 6) {
                        HStack(spacing: 8) {
                            Text(detail.name)
                                .font(.system(size: 18, weight: .semibold, design: .monospaced))
                                .foregroundStyle(Theme.ink)
                            Spacer()
                            Text(detail.enabled ? "已启用" : "已停用")
                                .font(.system(size: 11.5, weight: .semibold))
                                .foregroundStyle(detail.enabled ? Theme.accent : Theme.tertiaryInk)
                                .padding(.horizontal, 8)
                                .padding(.vertical, 3)
                                .background(detail.enabled ? Theme.accentSoft : Theme.surfaceSubtle, in: Capsule())
                        }
                        Text(detail.description)
                            .font(.system(size: 13.5))
                            .foregroundStyle(Theme.secondaryInk)
                            .lineSpacing(3)

                        if !detail.aliases.isEmpty {
                            Text("触发别名：\(detail.aliases.joined(separator: " / "))")
                                .font(.system(size: 12))
                                .foregroundStyle(Theme.tertiaryInk)
                        }
                        if !detail.resources.isEmpty {
                            Text("附带文件：\(detail.resources.joined(separator: "、"))")
                                .font(.system(size: 12))
                                .foregroundStyle(Theme.tertiaryInk)
                        }
                    }
                    .padding(14)
                    .frame(maxWidth: .infinity, alignment: .leading)
                    .background(Theme.surface, in: RoundedRectangle(cornerRadius: 15, style: .continuous))
                    .overlay {
                        RoundedRectangle(cornerRadius: 15, style: .continuous)
                            .strokeBorder(Theme.hairline, lineWidth: 0.8)
                    }

                    VStack(alignment: .leading, spacing: 8) {
                        HStack {
                            Text("SKILL.md 规范正文")
                                .font(.system(size: 12.5, weight: .semibold))
                                .foregroundStyle(Theme.secondaryInk)
                            Spacer()
                            Button {
                                UIPasteboard.general.string = detail.content
                                Haptics.success()
                                copied = true
                                Task { @MainActor in
                                    try? await Task.sleep(nanoseconds: 1_200_000_000)
                                    copied = false
                                }
                            } label: {
                                Label(copied ? "已复制" : "复制", systemImage: copied ? "checkmark" : "doc.on.doc")
                                    .font(.system(size: 12, weight: .medium))
                                    .foregroundStyle(Theme.secondaryInk)
                            }
                            .buttonStyle(.plain)
                        }
                        .padding(.horizontal, 4)

                        Text(detail.content)
                            .font(.system(size: 13, design: .monospaced))
                            .foregroundStyle(Theme.ink)
                            .lineSpacing(4)
                            .textSelection(.enabled)
                            .frame(maxWidth: .infinity, alignment: .leading)
                            .padding(13)
                            .background(Theme.surface, in: RoundedRectangle(cornerRadius: 14, style: .continuous))
                            .overlay {
                                RoundedRectangle(cornerRadius: 14, style: .continuous)
                                    .strokeBorder(Theme.hairline, lineWidth: 0.8)
                            }
                    }
                }
                .padding(16)
            }
            .background(Theme.background)
            .navigationTitle("技能详情")
            .navigationBarTitleDisplayMode(.inline)
            .toolbar {
                if let onEdit {
                    ToolbarItem(placement: .topBarLeading) {
                        Button("编辑") {
                            Haptics.tap()
                            onEdit()
                        }
                    }
                }
                ToolbarItem(placement: .confirmationAction) {
                    Button("完成") { dismiss() }
                }
            }
        }
    }
}

// MARK: - 新建 / 编辑自定义技能 Sheet

private struct SkillEditorSheet: View {
    let initial: SkillDetailItem?
    let onSave: (_ name: String, _ desc: String, _ aliases: String, _ requiresFull: Bool, _ content: String) async -> Bool

    @Environment(\.dismiss) private var dismiss
    @State private var name: String
    @State private var desc: String
    @State private var aliases: String
    @State private var requiresFull: Bool
    @State private var content: String
    @State private var saving = false

    init(
        initial: SkillDetailItem?,
        onSave: @escaping (String, String, String, Bool, String) async -> Bool
    ) {
        self.initial = initial
        self.onSave = onSave
        _name = State(initialValue: initial?.name ?? "")
        _desc = State(initialValue: initial?.description ?? "")
        _aliases = State(initialValue: initial?.aliases.joined(separator: ", ") ?? "")
        _requiresFull = State(initialValue: initial?.requiresFull ?? false)
        _content = State(initialValue: initial?.content ?? "## 触发场景\n\n## 执行步骤\n1. \n2. \n\n## 输出要求\n- ")
    }

    private var cleanName: String {
        name.trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
    }

    private var isNameValid: Bool {
        guard !cleanName.isEmpty, cleanName.count <= 40 else { return false }
        let allowed = CharacterSet(charactersIn: "abcdefghijklmnopqrstuvwxyz0123456789-_")
        return cleanName.unicodeScalars.allSatisfy { allowed.contains($0) }
    }

    private var canSave: Bool {
        isNameValid &&
        !desc.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty &&
        !content.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty &&
        !saving
    }

    var body: some View {
        NavigationStack {
            ScrollView {
                VStack(alignment: .leading, spacing: 15) {
                    fieldGroup(title: "技能标识（小写英文/数字/连字符）") {
                        TextField("例如：paper-polish", text: $name)
                            .textInputAutocapitalization(.never)
                            .autocorrectionDisabled()
                            .font(.system(size: 14.5, design: .monospaced))
                            .disabled(initial != nil)
                            .foregroundStyle(initial != nil ? Theme.secondaryInk : Theme.ink)
                    }

                    fieldGroup(title: "一句话触发描述（放入按需目录）") {
                        TextField("例如：学术论文中英文润色与逻辑检查", text: $desc)
                            .font(.system(size: 14.5))
                    }

                    fieldGroup(title: "触发别名（选填，逗号分隔）") {
                        TextField("例如：polish, 润色, 论文润色", text: $aliases)
                            .textInputAutocapitalization(.never)
                            .autocorrectionDisabled()
                            .font(.system(size: 14))
                    }

                    Toggle(isOn: $requiresFull) {
                        VStack(alignment: .leading, spacing: 2) {
                            Text("需要宿主机命令行权限")
                                .font(.system(size: 14.5, weight: .medium))
                                .foregroundStyle(Theme.ink)
                            Text("纯写作/评审类工作流保持关闭即可，全权限与受限模式均可使用")
                                .font(.system(size: 12))
                                .foregroundStyle(Theme.secondaryInk)
                        }
                    }
                    .tint(Theme.accent)
                    .padding(.horizontal, 13)
                    .padding(.vertical, 11)
                    .background(Theme.surface, in: RoundedRectangle(cornerRadius: 14, style: .continuous))
                    .overlay {
                        RoundedRectangle(cornerRadius: 14, style: .continuous)
                            .strokeBorder(Theme.hairline, lineWidth: 0.8)
                    }

                    VStack(alignment: .leading, spacing: 7) {
                        Text("SKILL.md 正文规范")
                            .font(.system(size: 12.5, weight: .semibold))
                            .foregroundStyle(Theme.secondaryInk)
                            .padding(.horizontal, 4)

                        TextEditor(text: $content)
                            .font(.system(size: 13.5, design: .monospaced))
                            .foregroundStyle(Theme.ink)
                            .scrollContentBackground(.hidden)
                            .frame(minHeight: 220)
                            .padding(10)
                            .background(Theme.surface, in: RoundedRectangle(cornerRadius: 14, style: .continuous))
                            .overlay {
                                RoundedRectangle(cornerRadius: 14, style: .continuous)
                                    .strokeBorder(Theme.hairline, lineWidth: 0.8)
                            }
                    }
                }
                .padding(16)
            }
            .background(Theme.background)
            .navigationTitle(initial == nil ? "新建自定义技能" : "编辑技能")
            .navigationBarTitleDisplayMode(.inline)
            .toolbar {
                ToolbarItem(placement: .cancellationAction) {
                    Button("取消") { dismiss() }
                        .foregroundStyle(Theme.secondaryInk)
                }
                ToolbarItem(placement: .confirmationAction) {
                    Button {
                        guard canSave else { return }
                        saving = true
                        Task {
                            let ok = await onSave(
                                cleanName,
                                desc.trimmingCharacters(in: .whitespacesAndNewlines),
                                aliases.trimmingCharacters(in: .whitespacesAndNewlines),
                                requiresFull,
                                content.trimmingCharacters(in: .whitespacesAndNewlines)
                            )
                            saving = false
                            if ok { dismiss() }
                        }
                    } label: {
                        if saving {
                            ProgressView().controlSize(.mini)
                        } else {
                            Text("保存").fontWeight(.semibold)
                        }
                    }
                    .disabled(!canSave)
                }
            }
        }
    }

    private func fieldGroup<Content: View>(title: String, @ViewBuilder content: () -> Content) -> some View {
        VStack(alignment: .leading, spacing: 7) {
            Text(title)
                .font(.system(size: 12.5, weight: .semibold))
                .foregroundStyle(Theme.secondaryInk)
                .padding(.horizontal, 4)
            content()
                .padding(.horizontal, 12)
                .padding(.vertical, 10)
                .background(Theme.surface, in: RoundedRectangle(cornerRadius: 13, style: .continuous))
                .overlay {
                    RoundedRectangle(cornerRadius: 13, style: .continuous)
                        .strokeBorder(Theme.hairline, lineWidth: 0.8)
                }
        }
    }
}
