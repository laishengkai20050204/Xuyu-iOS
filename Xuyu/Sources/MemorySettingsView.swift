import SwiftUI

/// 账号长期记忆管理页（Obsidian & Ivory Monochrome）。
/// 支持开关控制、分类筛选、搜索、手动增删改、置顶及左滑 3.5s 撤销删除。
struct MemorySettingsView: View {
    @Environment(SettingsStore.self) private var settings

    @Binding var memoryCount: Int
    @Binding var memoryEnabled: Bool

    @State private var memories: [MemoryItem] = []
    @State private var memSettings = MemorySettings.defaultValue
    @State private var selectedCategory: String = "all"
    @State private var query: String = ""
    @State private var loading = false
    @State private var loadedOnce = false
    @State private var openRowID: String?

    @State private var editingItem: MemoryItem?
    @State private var showAddSheet = false
    @State private var confirmClearAll = false
    @State private var errorTip: String?

    @State private var pendingDeleteItem: MemoryItem?
    @State private var pendingDeleteTask: Task<Void, Never>?

    private var filtered: [MemoryItem] {
        let base = memories.filter { $0.id != pendingDeleteItem?.id }
        let byCat = selectedCategory == "all" ? base : base.filter { $0.category == selectedCategory }
        let q = query.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !q.isEmpty else { return byCat }
        return byCat.filter {
            $0.content.localizedCaseInsensitiveContains(q) ||
            $0.categoryEnum.label.localizedCaseInsensitiveContains(q)
        }
    }

    var body: some View {
        ZStack {
            Theme.background.ignoresSafeArea()

            ScrollView {
                VStack(alignment: .leading, spacing: 14) {
                    settingsCard

                    categoryFilterBar

                    if loading && !loadedOnce {
                        HStack {
                            Spacer()
                            ProgressView().tint(Theme.secondaryInk)
                            Spacer()
                        }
                        .padding(.vertical, 36)
                    } else if filtered.isEmpty {
                        emptyCard
                    } else {
                        LazyVStack(spacing: 10) {
                            ForEach(filtered) { item in
                                SwipeActionRow(
                                    rowID: item.id,
                                    openID: $openRowID,
                                    cornerRadius: 15,
                                    actionWidth: 56,
                                    actions: [
                                        SwipeRowAction(
                                            id: "pin-\(item.id)",
                                            title: item.pinned ? "取消" : "置顶",
                                            icon: item.pinned ? "pin.slash" : "pin",
                                            tint: Theme.accent
                                        ) {
                                            togglePin(item)
                                        },
                                        SwipeRowAction(
                                            id: "edit-\(item.id)",
                                            title: "编辑",
                                            icon: "pencil",
                                            tint: Theme.secondaryInk
                                        ) {
                                            editingItem = item
                                        },
                                        SwipeRowAction(
                                            id: "del-\(item.id)",
                                            title: "删除",
                                            icon: "trash",
                                            tint: Theme.destructive,
                                            role: .destructive
                                        ) {
                                            scheduleDelete(item)
                                        },
                                    ]
                                ) {
                                    memoryRow(item)
                                }
                            }
                        }
                    }

                    if !memories.isEmpty {
                        Button {
                            Haptics.tap()
                            confirmClearAll = true
                        } label: {
                            HStack(spacing: 6) {
                                Image(systemName: "trash")
                                    .font(.system(size: 13.5, weight: .medium))
                                Text("清空全部记忆")
                                    .font(.system(size: 14.5, weight: .medium))
                            }
                            .foregroundStyle(Theme.destructive)
                            .frame(maxWidth: .infinity)
                            .padding(.vertical, 12)
                            .background(Theme.surface, in: RoundedRectangle(cornerRadius: 15, style: .continuous))
                            .overlay {
                                RoundedRectangle(cornerRadius: 15, style: .continuous)
                                    .strokeBorder(Theme.hairline, lineWidth: 0.8)
                            }
                        }
                        .buttonStyle(PressableStyle(scale: 0.985))
                        .padding(.top, 4)
                    }
                }
                .padding(.horizontal, 16)
                .padding(.top, 10)
                .padding(.bottom, pendingDeleteItem == nil ? 24 : 84)
            }
            .refreshable {
                openRowID = nil
                await loadMemories()
            }
            .onChange(of: query) { _, _ in openRowID = nil }
            .onChange(of: selectedCategory) { _, _ in openRowID = nil }
        }
        .navigationTitle("长期记忆")
        .navigationBarTitleDisplayMode(.inline)
        .searchable(text: $query, prompt: "搜索记忆")
        .toolbar {
            ToolbarItem(placement: .topBarTrailing) {
                Button {
                    Haptics.tap()
                    showAddSheet = true
                } label: {
                    Image(systemName: "plus")
                        .font(.system(size: 16, weight: .semibold))
                        .foregroundStyle(Theme.ink)
                }
                .accessibilityLabel("添加记忆")
            }
        }
        .overlay(alignment: .bottom) {
            if let pending = pendingDeleteItem {
                HStack(spacing: 10) {
                    Text("已删除记忆")
                        .font(.system(size: 13.5, weight: .medium))
                        .foregroundStyle(Theme.ink)
                        .lineLimit(1)
                    Text(pending.content)
                        .font(.system(size: 12.5))
                        .foregroundStyle(Theme.secondaryInk)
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
        .animation(.snappy(duration: 0.24), value: pendingDeleteItem?.id)
        .task {
            await loadMemories()
        }
        .onDisappear {
            commitPendingDelete()
        }
        .sheet(isPresented: $showAddSheet) {
            MemoryEditorSheet(initialItem: nil) { content, category, pinned in
                await createItem(content: content, category: category, pinned: pinned)
            }
            .preferredColorScheme(settings.appearanceMode.colorScheme)
        }
        .sheet(item: $editingItem) { item in
            MemoryEditorSheet(initialItem: item) { content, category, pinned in
                await updateItem(id: item.id, content: content, category: category, pinned: pinned)
            }
            .preferredColorScheme(settings.appearanceMode.colorScheme)
        }
        .confirmationDialog("确定清空全部长期记忆吗？", isPresented: $confirmClearAll, titleVisibility: .visible) {
            Button("清空全部（\(memories.count) 条）", role: .destructive) {
                clearAll()
            }
            Button("取消", role: .cancel) {}
        } message: {
            Text("清空后 AI 将不再记得这些信息，此操作不可撤销。")
        }
        .alert("操作失败", isPresented: Binding(get: { errorTip != nil }, set: { if !$0 { errorTip = nil } })) {
            Button("好", role: .cancel) {}
        } message: {
            Text(errorTip ?? "")
        }
    }

    // MARK: - 顶部开关卡片

    private var settingsCard: some View {
        VStack(spacing: 0) {
            Toggle(isOn: Binding(
                get: { memSettings.enabled },
                set: { newVal in
                    memSettings.enabled = newVal
                    memoryEnabled = newVal
                    saveSettings()
                }
            )) {
                VStack(alignment: .leading, spacing: 2) {
                    Text("启用长期记忆")
                        .font(.system(size: 15, weight: .medium))
                        .foregroundStyle(Theme.ink)
                    Text("跨对话保留你的背景、偏好与项目约定")
                        .font(.system(size: 12.5))
                        .foregroundStyle(Theme.secondaryInk)
                }
            }
            .tint(Theme.accent)
            .padding(.horizontal, 14)
            .padding(.vertical, 12)

            if memSettings.enabled {
                Rectangle()
                    .fill(Theme.hairline)
                    .frame(height: 0.6)
                    .padding(.leading, 14)

                Toggle(isOn: Binding(
                    get: { memSettings.autoSave },
                    set: { newVal in
                        memSettings.autoSave = newVal
                        saveSettings()
                    }
                )) {
                    VStack(alignment: .leading, spacing: 2) {
                        Text("AI 主动沉淀记忆")
                            .font(.system(size: 15, weight: .medium))
                            .foregroundStyle(Theme.ink)
                        Text("对话中识别到稳定偏好时自动记录（自动过滤密钥）")
                            .font(.system(size: 12.5))
                            .foregroundStyle(Theme.secondaryInk)
                    }
                }
                .tint(Theme.accent)
                .padding(.horizontal, 14)
                .padding(.vertical, 12)
            }
        }
        .background(Theme.surface, in: RoundedRectangle(cornerRadius: 16, style: .continuous))
        .overlay {
            RoundedRectangle(cornerRadius: 16, style: .continuous)
                .strokeBorder(Theme.hairline, lineWidth: 0.8)
        }
    }

    // MARK: - 分类筛选胶囊

    private var categoryFilterBar: some View {
        ScrollView(.horizontal, showsIndicators: false) {
            HStack(spacing: 8) {
                filterPill(id: "all", label: "全部", count: memories.filter { $0.id != pendingDeleteItem?.id }.count)
                ForEach(MemoryCategory.allCases) { cat in
                    let cnt = memories.filter { $0.id != pendingDeleteItem?.id && $0.category == cat.rawValue }.count
                    filterPill(id: cat.rawValue, label: cat.label, count: cnt)
                }
            }
            .padding(.vertical, 2)
        }
    }

    private func filterPill(id: String, label: String, count: Int) -> some View {
        let active = selectedCategory == id
        return Button {
            Haptics.selection()
            withAnimation(.snappy(duration: 0.2)) {
                selectedCategory = id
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
        }
        .buttonStyle(.plain)
    }

    // MARK: - 单条记忆卡片

    private func memoryRow(_ item: MemoryItem) -> some View {
        Button {
            Haptics.tap()
            editingItem = item
        } label: {
            VStack(alignment: .leading, spacing: 8) {
                HStack(spacing: 6) {
                    Image(systemName: item.categoryEnum.icon)
                        .font(.system(size: 11, weight: .medium))
                        .foregroundStyle(Theme.secondaryInk)
                    Text(item.categoryEnum.label)
                        .font(.system(size: 11.5, weight: .semibold))
                        .foregroundStyle(Theme.secondaryInk)
                    if item.pinned {
                        Image(systemName: "pin.fill")
                            .font(.system(size: 10))
                            .foregroundStyle(Theme.accent)
                    }
                    Spacer()
                    Text("\(item.sourceLabel) · \(relativeTime(item.updatedDate))")
                        .font(.system(size: 11))
                        .foregroundStyle(Theme.tertiaryInk)
                }

                Text(item.content)
                    .font(.system(size: 14.5))
                    .foregroundStyle(Theme.ink)
                    .lineSpacing(3)
                    .multilineTextAlignment(.leading)
                    .frame(maxWidth: .infinity, alignment: .leading)
            }
            .padding(13)
            .background(Theme.surface, in: RoundedRectangle(cornerRadius: 15, style: .continuous))
            .overlay {
                RoundedRectangle(cornerRadius: 15, style: .continuous)
                    .strokeBorder(item.pinned ? Theme.accent.opacity(0.28) : Theme.hairline, lineWidth: 0.8)
            }
            .contentShape(RoundedRectangle(cornerRadius: 15, style: .continuous))
        }
        .buttonStyle(PressableStyle(scale: 0.985))
    }

    private var emptyCard: some View {
        VStack(spacing: 10) {
            Image(systemName: "brain.head.profile")
                .font(.system(size: 28, weight: .light))
                .foregroundStyle(Theme.tertiaryInk)
            Text(query.isEmpty ? "还没有相关记忆" : "没有找到匹配的记忆")
                .font(.system(size: 14.5, weight: .medium))
                .foregroundStyle(Theme.secondaryInk)
            if query.isEmpty {
                Text("点右上角「+」手动添加，或在对话中直接让 AI 记住")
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

    // MARK: - 数据同步与增删改

    private func loadMemories() async {
        guard !Demo.isOn, settings.config.hasAccessCode else { return }
        loading = true
        defer {
            loading = false
            loadedOnce = true
        }
        do {
            let res = try await BackendAPI.listMemories(config: settings.config)
            memories = res.data
            memSettings = res.settings
            memoryCount = res.data.count
            memoryEnabled = res.settings.enabled
        } catch {
            if !loadedOnce {
                errorTip = "读取长期记忆失败，请稍后重试。"
            }
        }
    }

    private func saveSettings() {
        let snapshot = memSettings
        Task {
            do {
                let updated = try await BackendAPI.updateMemorySettings(
                    enabled: snapshot.enabled,
                    autoSave: snapshot.autoSave,
                    config: settings.config
                )
                memSettings = updated
                memoryEnabled = updated.enabled
            } catch {
                errorTip = "保存设置失败，请稍后重试。"
            }
        }
    }

    private func createItem(content: String, category: String, pinned: Bool) async -> Bool {
        do {
            let created = try await BackendAPI.createMemory(
                content: content,
                category: category,
                pinned: pinned,
                config: settings.config
            )
            upsertLocal(created)
            Haptics.success()
            return true
        } catch {
            errorTip = "添加记忆失败，请检查内容后重试。"
            return false
        }
    }

    private func updateItem(id: String, content: String, category: String, pinned: Bool) async -> Bool {
        do {
            let updated = try await BackendAPI.updateMemory(
                id: id,
                content: content,
                category: category,
                pinned: pinned,
                config: settings.config
            )
            upsertLocal(updated)
            Haptics.success()
            return true
        } catch {
            errorTip = "更新记忆失败，请稍后重试。"
            return false
        }
    }

    private func togglePin(_ item: MemoryItem) {
        Haptics.selection()
        openRowID = nil
        let targetPin = !item.pinned
        Task {
            if let updated = try? await BackendAPI.updateMemory(id: item.id, pinned: targetPin, config: settings.config) {
                upsertLocal(updated)
            }
        }
    }

    private func scheduleDelete(_ item: MemoryItem) {
        commitPendingDelete()
        openRowID = nil
        withAnimation(.snappy(duration: 0.24)) {
            pendingDeleteItem = item
        }
        let targetID = item.id
        pendingDeleteTask = Task { @MainActor in
            try? await Task.sleep(nanoseconds: 3_500_000_000)
            guard !Task.isCancelled else { return }
            if pendingDeleteItem?.id == targetID {
                withAnimation(.snappy(duration: 0.2)) {
                    pendingDeleteItem = nil
                }
                pendingDeleteTask = nil
                deleteRemote(id: targetID)
            }
        }
    }

    private func undoDelete() {
        pendingDeleteTask?.cancel()
        pendingDeleteTask = nil
        withAnimation(.snappy(duration: 0.24)) {
            pendingDeleteItem = nil
        }
    }

    private func commitPendingDelete() {
        pendingDeleteTask?.cancel()
        pendingDeleteTask = nil
        if let prev = pendingDeleteItem {
            pendingDeleteItem = nil
            deleteRemote(id: prev.id)
        }
    }

    private func deleteRemote(id: String) {
        memories.removeAll { $0.id == id }
        memoryCount = memories.count
        Task {
            try? await BackendAPI.deleteMemory(id: id, config: settings.config)
        }
    }

    private func clearAll() {
        commitPendingDelete()
        Task {
            do {
                try await BackendAPI.clearMemories(config: settings.config)
                memories.removeAll()
                memoryCount = 0
                Haptics.success()
            } catch {
                errorTip = "清空失败，请稍后重试。"
            }
        }
    }

    private func upsertLocal(_ item: MemoryItem) {
        if let idx = memories.firstIndex(where: { $0.id == item.id }) {
            memories[idx] = item
        } else {
            memories.insert(item, at: 0)
        }
        memories.sort {
            if $0.pinned != $1.pinned { return $0.pinned && !$1.pinned }
            return ($0.updatedAt ?? 0) > ($1.updatedAt ?? 0)
        }
        memoryCount = memories.count
    }

    private func relativeTime(_ date: Date) -> String {
        let f = RelativeDateTimeFormatter()
        f.locale = Locale(identifier: "zh_CN")
        f.unitsStyle = .short
        return f.localizedString(for: date, relativeTo: Date())
    }
}

// MARK: - 添加 / 编辑单条记忆弹窗

private struct MemoryEditorSheet: View {
    let initialItem: MemoryItem?
    let onSave: (_ content: String, _ category: String, _ pinned: Bool) async -> Bool

    @Environment(\.dismiss) private var dismiss
    @State private var category: MemoryCategory
    @State private var content: String
    @State private var pinned: Bool
    @State private var saving = false

    init(initialItem: MemoryItem?, onSave: @escaping (String, String, Bool) async -> Bool) {
        self.initialItem = initialItem
        self.onSave = onSave
        _category = State(initialValue: initialItem?.categoryEnum ?? .preference)
        _content = State(initialValue: initialItem?.content ?? "")
        _pinned = State(initialValue: initialItem?.pinned ?? false)
    }

    private var trimmed: String {
        content.trimmingCharacters(in: .whitespacesAndNewlines)
    }

    var body: some View {
        NavigationStack {
            ScrollView {
                VStack(alignment: .leading, spacing: 16) {
                    VStack(alignment: .leading, spacing: 8) {
                        Text("分类")
                            .font(.system(size: 12.5, weight: .semibold))
                            .foregroundStyle(Theme.secondaryInk)
                            .padding(.horizontal, 4)

                        HStack(spacing: 8) {
                            ForEach(MemoryCategory.allCases) { cat in
                                let active = category == cat
                                Button {
                                    Haptics.selection()
                                    category = cat
                                } label: {
                                    Text(cat.label)
                                        .font(.system(size: 13.5, weight: active ? .semibold : .medium))
                                        .foregroundStyle(active ? Theme.onAccent : Theme.secondaryInk)
                                        .frame(maxWidth: .infinity)
                                        .padding(.vertical, 8)
                                        .background(active ? Theme.accent : Theme.surface, in: RoundedRectangle(cornerRadius: 11, style: .continuous))
                                        .overlay {
                                            if !active {
                                                RoundedRectangle(cornerRadius: 11, style: .continuous)
                                                    .strokeBorder(Theme.hairline, lineWidth: 0.7)
                                            }
                                        }
                                }
                                .buttonStyle(.plain)
                            }
                        }
                    }

                    VStack(alignment: .leading, spacing: 8) {
                        HStack {
                            Text("记忆内容")
                                .font(.system(size: 12.5, weight: .semibold))
                                .foregroundStyle(Theme.secondaryInk)
                            Spacer()
                            Text("\(trimmed.count)/500")
                                .font(.system(size: 11.5))
                                .foregroundStyle(trimmed.count > 500 ? Theme.destructive : Theme.tertiaryInk)
                                .monospacedDigit()
                        }
                        .padding(.horizontal, 4)

                        TextEditor(text: $content)
                            .font(.system(size: 15.5))
                            .foregroundStyle(Theme.ink)
                            .scrollContentBackground(.hidden)
                            .frame(minHeight: 120)
                            .padding(10)
                            .background(Theme.surface, in: RoundedRectangle(cornerRadius: 14, style: .continuous))
                            .overlay {
                                RoundedRectangle(cornerRadius: 14, style: .continuous)
                                    .strokeBorder(Theme.hairline, lineWidth: 0.8)
                            }
                    }

                    Toggle(isOn: $pinned) {
                        VStack(alignment: .leading, spacing: 2) {
                            Text("置顶为核心记忆")
                                .font(.system(size: 15, weight: .medium))
                                .foregroundStyle(Theme.ink)
                            Text("每次新对话都会优先注入给 AI")
                                .font(.system(size: 12.5))
                                .foregroundStyle(Theme.secondaryInk)
                        }
                    }
                    .tint(Theme.accent)
                    .padding(.horizontal, 14)
                    .padding(.vertical, 12)
                    .background(Theme.surface, in: RoundedRectangle(cornerRadius: 14, style: .continuous))
                    .overlay {
                        RoundedRectangle(cornerRadius: 14, style: .continuous)
                            .strokeBorder(Theme.hairline, lineWidth: 0.8)
                    }
                }
                .padding(16)
            }
            .background(Theme.background)
            .navigationTitle(initialItem == nil ? "添加记忆" : "编辑记忆")
            .navigationBarTitleDisplayMode(.inline)
            .toolbar {
                ToolbarItem(placement: .cancellationAction) {
                    Button("取消") { dismiss() }
                        .foregroundStyle(Theme.secondaryInk)
                }
                ToolbarItem(placement: .confirmationAction) {
                    Button {
                        guard !trimmed.isEmpty, trimmed.count <= 500, !saving else { return }
                        saving = true
                        Task {
                            let ok = await onSave(trimmed, category.rawValue, pinned)
                            saving = false
                            if ok { dismiss() }
                        }
                    } label: {
                        if saving {
                            ProgressView().controlSize(.mini)
                        } else {
                            Text("保存")
                                .fontWeight(.semibold)
                        }
                    }
                    .disabled(trimmed.isEmpty || trimmed.count > 500 || saving)
                    .foregroundStyle(trimmed.isEmpty || trimmed.count > 500 ? Theme.tertiaryInk : Theme.ink)
                }
            }
        }
    }
}
