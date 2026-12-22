import SwiftUI

// MARK: - 新建/编辑项目弹窗

struct ProjectEditorSheet: View {
    @Environment(SettingsStore.self) private var settings
    @Environment(\.dismiss) private var dismiss

    let existing: ProjectItem?
    let onSaved: (ProjectItem) -> Void

    private static let icons = [
        "folder", "sparkles", "chart.line.uptrend.xyaxis", "chevron.left.forwardslash.chevron.right",
        "book", "briefcase", "hammer", "brain", "globe", "note.text", "flask", "cpu",
    ]

    @State private var name: String
    @State private var description: String
    @State private var instructions: String
    @State private var icon: String
    @State private var saving = false
    @State private var errorMsg: String? = nil

    init(existing: ProjectItem?, onSaved: @escaping (ProjectItem) -> Void) {
        self.existing = existing
        self.onSaved = onSaved
        self._name = State(initialValue: existing?.name ?? "")
        self._description = State(initialValue: existing?.description ?? "")
        self._instructions = State(initialValue: existing?.instructions ?? "")
        self._icon = State(initialValue: existing?.icon ?? "folder")
    }

    var body: some View {
        NavigationStack {
            Form {
                Section("基本信息") {
                    TextField("项目名称", text: $name)
                    TextField("一句话简介（可选）", text: $description)
                }

                Section("图标") {
                    LazyVGrid(columns: Array(repeating: GridItem(.flexible()), count: 6), spacing: 10) {
                        ForEach(Self.icons, id: \.self) { sym in
                            let selected = icon == sym
                            Button {
                                Haptics.selection()
                                icon = sym
                            } label: {
                                Image(systemName: sym)
                                    .font(.system(size: 16, weight: .medium))
                                    .foregroundStyle(selected ? Theme.onAccent : Theme.ink)
                                    .frame(width: 40, height: 40)
                                    .background(
                                        selected ? Theme.accent : Theme.surfaceSubtle,
                                        in: RoundedRectangle(cornerRadius: 10, style: .continuous)
                                    )
                            }
                            .buttonStyle(.plain)
                        }
                    }
                    .padding(.vertical, 4)
                }

                Section("专属指令（本项目所有对话自动生效）") {
                    TextEditor(text: $instructions)
                        .frame(minHeight: 140)
                        .font(.system(size: 14.5))
                }
            }
            .scrollContentBackground(.hidden)
            .background(Theme.background)
            .navigationTitle(existing == nil ? "新建项目" : "编辑项目")
            .navigationBarTitleDisplayMode(.inline)
            .toolbar {
                ToolbarItem(placement: .topBarLeading) {
                    Button("取消") { dismiss() }
                }
                ToolbarItem(placement: .topBarTrailing) {
                    Button(saving ? "保存中…" : "保存") {
                        Task { await save() }
                    }
                    .font(.system(size: 15, weight: .semibold))
                    .disabled(saving || name.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty)
                }
            }
        }
        .alert("保存失败", isPresented: Binding(get: { errorMsg != nil }, set: { if !$0 { errorMsg = nil } })) {
            Button("好", role: .cancel) {}
        } message: {
            Text(errorMsg ?? "")
        }
    }

    private func save() async {
        let trimmedName = name.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmedName.isEmpty else { return }
        saving = true
        defer { saving = false }
        do {
            let saved: ProjectItem
            if let existing {
                saved = try await BackendAPI.updateProject(
                    id: existing.id,
                    name: trimmedName,
                    description: description.trimmingCharacters(in: .whitespacesAndNewlines),
                    instructions: instructions.trimmingCharacters(in: .whitespacesAndNewlines),
                    icon: icon,
                    config: settings.config
                )
            } else {
                saved = try await BackendAPI.createProject(
                    name: trimmedName,
                    description: description.trimmingCharacters(in: .whitespacesAndNewlines),
                    instructions: instructions.trimmingCharacters(in: .whitespacesAndNewlines),
                    icon: icon,
                    config: settings.config
                )
            }
            onSaved(saved)
            Haptics.success()
            dismiss()
        } catch {
            errorMsg = error.localizedDescription
        }
    }
}

// MARK: - 新增项目笔记弹窗

struct AddProjectNoteSheet: View {
    @Environment(SettingsStore.self) private var settings
    @Environment(\.dismiss) private var dismiss

    let projectID: String
    let onCreated: (ProjectKnowledgeFile) -> Void

    @State private var title = ""
    @State private var content = ""
    @State private var saving = false
    @State private var errorMsg: String? = nil

    var body: some View {
        NavigationStack {
            Form {
                Section("标题") {
                    TextField("例如：接口规范、风控规则", text: $title)
                }
                Section("内容") {
                    TextEditor(text: $content)
                        .frame(minHeight: 200)
                        .font(.system(size: 14.5))
                }
            }
            .scrollContentBackground(.hidden)
            .background(Theme.background)
            .navigationTitle("添加项目资料")
            .navigationBarTitleDisplayMode(.inline)
            .toolbar {
                ToolbarItem(placement: .topBarLeading) {
                    Button("取消") { dismiss() }
                }
                ToolbarItem(placement: .topBarTrailing) {
                    Button(saving ? "保存中…" : "添加") {
                        Task { await save() }
                    }
                    .font(.system(size: 15, weight: .semibold))
                    .disabled(saving || title.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty || content.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty)
                }
            }
        }
        .alert("添加失败", isPresented: Binding(get: { errorMsg != nil }, set: { if !$0 { errorMsg = nil } })) {
            Button("好", role: .cancel) {}
        } message: {
            Text(errorMsg ?? "")
        }
    }

    private func save() async {
        saving = true
        defer { saving = false }
        do {
            let file = try await BackendAPI.addProjectFile(
                projectID: projectID,
                title: title.trimmingCharacters(in: .whitespacesAndNewlines),
                content: content,
                mime: "text/markdown",
                config: settings.config
            )
            onCreated(file)
            Haptics.success()
            dismiss()
        } catch {
            errorMsg = error.localizedDescription
        }
    }
}

// MARK: - 新增/编辑项目记忆弹窗

struct AddProjectMemorySheet: View {
    @Environment(SettingsStore.self) private var settings
    @Environment(\.dismiss) private var dismiss

    let projectID: String
    let existing: ProjectMemoryItem?
    let onSaved: (ProjectMemoryItem) -> Void

    @State private var content: String
    @State private var pinned: Bool
    @State private var saving = false
    @State private var errorMsg: String? = nil

    init(projectID: String, existing: ProjectMemoryItem?, onSaved: @escaping (ProjectMemoryItem) -> Void) {
        self.projectID = projectID
        self.existing = existing
        self.onSaved = onSaved
        self._content = State(initialValue: existing?.content ?? "")
        self._pinned = State(initialValue: existing?.pinned ?? false)
    }

    var body: some View {
        NavigationStack {
            Form {
                Section("记忆内容") {
                    TextEditor(text: $content)
                        .frame(minHeight: 160)
                        .font(.system(size: 14.5))
                }
                Section {
                    Toggle("置顶（优先注入对话上下文）", isOn: $pinned)
                        .tint(Theme.accent)
                }
            }
            .scrollContentBackground(.hidden)
            .background(Theme.background)
            .navigationTitle(existing == nil ? "添加项目记忆" : "编辑项目记忆")
            .navigationBarTitleDisplayMode(.inline)
            .toolbar {
                ToolbarItem(placement: .topBarLeading) {
                    Button("取消") { dismiss() }
                }
                ToolbarItem(placement: .topBarTrailing) {
                    Button(saving ? "保存中…" : "保存") {
                        Task { await save() }
                    }
                    .font(.system(size: 15, weight: .semibold))
                    .disabled(saving || content.trimmingCharacters(in: .whitespacesAndNewlines).count < 2)
                }
            }
        }
        .alert("保存失败", isPresented: Binding(get: { errorMsg != nil }, set: { if !$0 { errorMsg = nil } })) {
            Button("好", role: .cancel) {}
        } message: {
            Text(errorMsg ?? "")
        }
    }

    private func save() async {
        let trimmed = content.trimmingCharacters(in: .whitespacesAndNewlines)
        guard trimmed.count >= 2 else { return }
        saving = true
        defer { saving = false }
        do {
            let saved: ProjectMemoryItem
            if let existing {
                saved = try await BackendAPI.updateProjectMemory(
                    projectID: projectID,
                    memoryID: existing.id,
                    content: trimmed,
                    pinned: pinned,
                    config: settings.config
                )
            } else {
                saved = try await BackendAPI.addProjectMemory(
                    projectID: projectID,
                    content: trimmed,
                    pinned: pinned,
                    config: settings.config
                )
            }
            onSaved(saved)
            Haptics.success()
            dismiss()
        } catch {
            errorMsg = error.localizedDescription
        }
    }
}

// MARK: - 移入已有对话

struct AssignConversationSheet: View {
    @Environment(ChatStore.self) private var store
    @Environment(SettingsStore.self) private var settings
    @Environment(\.dismiss) private var dismiss

    let project: ProjectItem

    private var candidates: [Conversation] {
        store.sorted.filter { ($0.projectID ?? "") != project.id }
    }

    var body: some View {
        NavigationStack {
            List {
                if candidates.isEmpty {
                    Text("没有可移入的对话")
                        .font(.subheadline)
                        .foregroundStyle(Theme.tertiaryInk)
                        .listRowBackground(Theme.surface)
                } else {
                    ForEach(candidates) { c in
                        Button {
                            Haptics.selection()
                            store.moveConversation(c.id, toProject: project.id, config: settings.config)
                            dismiss()
                        } label: {
                            VStack(alignment: .leading, spacing: 3) {
                                Text(c.title)
                                    .font(.system(size: 14.5, weight: .medium))
                                    .foregroundStyle(Theme.ink)
                                    .lineLimit(1)
                                Text(XuyuDateFormatters.relativeString(for: c.updatedAt))
                                    .font(.system(size: 11.5))
                                    .foregroundStyle(Theme.tertiaryInk)
                            }
                        }
                        .listRowBackground(Theme.surface)
                    }
                }
            }
            .scrollContentBackground(.hidden)
            .background(Theme.background)
            .navigationTitle("移入已有对话")
            .navigationBarTitleDisplayMode(.inline)
            .toolbar {
                ToolbarItem(placement: .topBarTrailing) {
                    Button("关闭") { dismiss() }
                }
            }
        }
    }
}
