import SwiftUI

// MARK: - 项目列表与详情工作台（黑曜与象牙单色极简风，对齐 Claude Projects）

struct ProjectsScreen: View {
    @Environment(ChatStore.self) private var store
    @Environment(SettingsStore.self) private var settings
    @Environment(\.dismiss) private var dismiss

    let onStartChatInProject: (ProjectItem) -> Void
    let onSelectConversation: (String) -> Void

    @State private var navPath: [String] = []
    @State private var showCreate = false
    @State private var loading = false
    @State private var deletingProject: ProjectItem? = nil
    @State private var errorMsg: String? = nil

    var body: some View {
        NavigationStack(path: $navPath) {
            Group {
                if loading && store.projects.isEmpty {
                    ProgressView()
                        .tint(Theme.accent)
                        .frame(maxWidth: .infinity, maxHeight: .infinity)
                } else if store.projects.isEmpty {
                    VStack(spacing: 14) {
                        ZStack {
                            Circle()
                                .fill(Theme.surfaceSubtle)
                                .frame(width: 58, height: 58)
                            Image(systemName: "folder.badge.plus")
                                .font(.system(size: 24, weight: .light))
                                .foregroundStyle(Theme.ink)
                        }
                        Text("还没有项目")
                            .font(.system(size: 18, weight: .medium, design: .serif))
                            .foregroundStyle(Theme.ink)
                        Text("为长期主题创建项目，统一管理专属指令、参考资料与相关对话。")
                            .font(.system(size: 13.5))
                            .foregroundStyle(Theme.secondaryInk)
                            .multilineTextAlignment(.center)
                            .padding(.horizontal, 40)
                        Button {
                            Haptics.tap()
                            showCreate = true
                        } label: {
                            Label("新建项目", systemImage: "plus")
                                .font(.system(size: 14.5, weight: .semibold))
                                .foregroundStyle(Theme.onAccent)
                                .padding(.horizontal, 18)
                                .padding(.vertical, 10)
                                .background(Theme.accent, in: Capsule())
                        }
                        .buttonStyle(PressableStyle(scale: 0.96))
                        .padding(.top, 4)
                    }
                    .frame(maxWidth: .infinity, maxHeight: .infinity)
                } else {
                    ScrollView {
                        LazyVStack(spacing: 10) {
                            ForEach(store.projects) { project in
                                NavigationLink(value: project.id) {
                                    projectCard(project)
                                }
                                .buttonStyle(PressableStyle(scale: 0.985))
                                .contextMenu {
                                    Button {
                                        onStartChatInProject(project)
                                        dismiss()
                                    } label: {
                                        Label("在此项目中新建对话", systemImage: "square.and.pencil")
                                    }
                                    Button(role: .destructive) {
                                        deletingProject = project
                                    } label: {
                                        Label("删除项目", systemImage: "trash")
                                    }
                                }
                            }
                        }
                        .padding(.horizontal, 16)
                        .padding(.vertical, 12)
                    }
                    .refreshable {
                        await reload()
                    }
                }
            }
            .background(Theme.background.ignoresSafeArea())
            .navigationTitle("项目")
            .navigationBarTitleDisplayMode(.inline)
            .navigationDestination(for: String.self) { projectID in
                if let project = store.projects.first(where: { $0.id == projectID }) {
                    ProjectDetailView(
                        initialProject: project,
                        onStartChat: { p in
                            onStartChatInProject(p)
                            dismiss()
                        },
                        onSelectConversation: { cid in
                            onSelectConversation(cid)
                            dismiss()
                        }
                    )
                    .environment(store)
                    .environment(settings)
                }
            }
            .toolbar {
                ToolbarItem(placement: .topBarLeading) {
                    Button {
                        Haptics.tap()
                        dismiss()
                    } label: {
                        HStack(spacing: 4) {
                            Image(systemName: "chevron.left")
                                .font(.system(size: 14, weight: .semibold))
                            Text("返回")
                                .font(.system(size: 15))
                        }
                        .foregroundStyle(Theme.ink)
                    }
                }
                ToolbarItem(placement: .topBarTrailing) {
                    Button {
                        Haptics.tap()
                        showCreate = true
                    } label: {
                        Image(systemName: "plus")
                            .font(.system(size: 15, weight: .semibold))
                            .foregroundStyle(Theme.ink)
                    }
                    .accessibilityLabel("新建项目")
                }
            }
        }
        .task { await reload() }
        .sheet(isPresented: $showCreate) {
            ProjectEditorSheet(existing: nil) { saved in
                store.upsertLocalProject(saved)
                Task { @MainActor in
                    try? await Task.sleep(nanoseconds: 180_000_000)
                    navPath.append(saved.id)
                }
            }
            .environment(settings)
            .tint(Theme.accent)
        }
        .alert("删除项目？", isPresented: Binding(get: { deletingProject != nil }, set: { if !$0 { deletingProject = nil } })) {
            Button("取消", role: .cancel) {}
            Button("删除", role: .destructive) {
                guard let target = deletingProject else { return }
                deletingProject = nil
                Task { await deleteProject(target) }
            }
        } message: {
            Text("删除「\(deletingProject?.name ?? "")」会同时移除项目资料，但原有对话会被完整保留。")
        }
        .alert("操作失败", isPresented: Binding(get: { errorMsg != nil }, set: { if !$0 { errorMsg = nil } })) {
            Button("好", role: .cancel) {}
        } message: {
            Text(errorMsg ?? "")
        }
    }

    private func projectCard(_ p: ProjectItem) -> some View {
        HStack(spacing: 12) {
            ZStack {
                RoundedRectangle(cornerRadius: 12, style: .continuous)
                    .fill(Theme.surfaceSubtle)
                    .frame(width: 44, height: 44)
                Image(systemName: p.safeIcon)
                    .font(.system(size: 18, weight: .medium))
                    .foregroundStyle(Theme.ink)
            }

            VStack(alignment: .leading, spacing: 4) {
                HStack(spacing: 6) {
                    Text(p.name)
                        .font(.system(size: 15.5, weight: .semibold))
                        .foregroundStyle(Theme.ink)
                        .lineLimit(1)
                    if p.pinned {
                        Image(systemName: "pin.fill")
                            .font(.system(size: 9.5))
                            .foregroundStyle(Theme.tertiaryInk)
                    }
                }
                if !p.description.isEmpty {
                    Text(p.description)
                        .font(.system(size: 12.5))
                        .foregroundStyle(Theme.secondaryInk)
                        .lineLimit(1)
                }
                Text("\(p.convCount) 个对话 · \(p.fileCount) 份资料 · \(p.memoryCount) 条记忆")
                    .font(.system(size: 11.5))
                    .foregroundStyle(Theme.tertiaryInk)
                    .monospacedDigit()
            }

            Spacer(minLength: 4)

            Image(systemName: "chevron.right")
                .font(.system(size: 11.5, weight: .semibold))
                .foregroundStyle(Theme.tertiaryInk)
        }
        .padding(14)
        .background(Theme.surface, in: RoundedRectangle(cornerRadius: 16, style: .continuous))
        .overlay {
            RoundedRectangle(cornerRadius: 16, style: .continuous)
                .strokeBorder(Theme.hairline, lineWidth: 0.8)
        }
    }

    private func reload() async {
        loading = true
        defer { loading = false }
        await store.refreshProjects(force: true)
    }

    private func deleteProject(_ p: ProjectItem) async {
        do {
            try await BackendAPI.deleteProject(id: p.id, config: settings.config)
            store.removeLocalProject(p.id)
            Haptics.soft()
        } catch {
            errorMsg = error.localizedDescription
        }
    }
}

// MARK: - 项目详情页（主界面聚焦对话；指令、知识库与记忆收进右上角「项目设定」）

struct ProjectDetailView: View {
    @Environment(ChatStore.self) private var store
    @Environment(SettingsStore.self) private var settings

    let initialProject: ProjectItem
    let onStartChat: (ProjectItem) -> Void
    let onSelectConversation: (String) -> Void

    @State private var project: ProjectItem
    @State private var files: [ProjectKnowledgeFile] = []
    @State private var memories: [ProjectMemoryItem] = []
    @State private var loading = false
    @State private var showProjectSettings = false
    @State private var showAssignConv = false
    @State private var errorMsg: String? = nil

    init(
        initialProject: ProjectItem,
        onStartChat: @escaping (ProjectItem) -> Void,
        onSelectConversation: @escaping (String) -> Void
    ) {
        self.initialProject = initialProject
        self.onStartChat = onStartChat
        self.onSelectConversation = onSelectConversation
        self._project = State(initialValue: initialProject)
    }

    private var projectConversations: [Conversation] {
        store.sorted.filter { ($0.projectID ?? "") == project.id }
    }

    var body: some View {
        ScrollView {
            VStack(alignment: .leading, spacing: 20) {
                projectHeader
                conversationsSection
            }
            .padding(.horizontal, 16)
            .padding(.top, 10)
            .padding(.bottom, 24)
        }
        .background(Theme.background.ignoresSafeArea())
        .navigationTitle(project.name)
        .navigationBarTitleDisplayMode(.inline)
        .toolbar {
            ToolbarItem(placement: .topBarTrailing) {
                Button {
                    Haptics.tap()
                    showProjectSettings = true
                } label: {
                    Image(systemName: "slider.horizontal.3")
                        .font(.system(size: 15, weight: .medium))
                        .foregroundStyle(Theme.ink)
                }
                .accessibilityLabel("项目设定")
            }
        }
        .navigationDestination(isPresented: $showProjectSettings) {
            ProjectSettingsView(
                project: $project,
                files: $files,
                memories: $memories,
                onReload: { await loadDetail() }
            )
            .environment(store)
            .environment(settings)
        }
        .refreshable {
            await loadDetail()
        }
        .task {
            await loadDetail()
        }
        .sheet(isPresented: $showAssignConv) {
            AssignConversationSheet(project: project)
                .environment(store)
                .environment(settings)
                .tint(Theme.accent)
        }
        .alert("操作失败", isPresented: Binding(get: { errorMsg != nil }, set: { if !$0 { errorMsg = nil } })) {
            Button("好", role: .cancel) {}
        } message: {
            Text(errorMsg ?? "")
        }
    }

    private var projectHeader: some View {
        VStack(alignment: .leading, spacing: 14) {
            HStack(alignment: .center, spacing: 12) {
                ZStack {
                    RoundedRectangle(cornerRadius: 12, style: .continuous)
                        .fill(Theme.surfaceSubtle)
                        .frame(width: 42, height: 42)
                    Image(systemName: project.safeIcon)
                        .font(.system(size: 18, weight: .medium))
                        .foregroundStyle(Theme.ink)
                }
                VStack(alignment: .leading, spacing: 3) {
                    Text(project.name)
                        .font(.system(size: 21, weight: .semibold))
                        .foregroundStyle(Theme.ink)
                    if !project.description.isEmpty {
                        Text(project.description)
                            .font(.system(size: 13))
                            .foregroundStyle(Theme.secondaryInk)
                    } else {
                        Text("\(projectConversations.count) 个对话 · \(files.count) 份资料 · \(memories.count) 条记忆")
                            .font(.system(size: 12.5))
                            .foregroundStyle(Theme.tertiaryInk)
                            .monospacedDigit()
                    }
                }
                Spacer(minLength: 4)
            }

            Button {
                Haptics.tap()
                onStartChat(project)
            } label: {
                Label("在此项目中新建对话", systemImage: "square.and.pencil")
                    .font(.system(size: 15, weight: .semibold))
                    .foregroundStyle(Theme.onAccent)
                    .frame(maxWidth: .infinity)
                    .padding(.vertical, 12.5)
                    .background(Theme.accent, in: RoundedRectangle(cornerRadius: 14, style: .continuous))
            }
            .buttonStyle(PressableStyle(scale: 0.98))
        }
    }

    private var conversationsSection: some View {
        VStack(alignment: .leading, spacing: 10) {
            HStack(spacing: 6) {
                Text("对话")
                    .font(.system(size: 13, weight: .semibold))
                    .foregroundStyle(Theme.secondaryInk)
                if !projectConversations.isEmpty {
                    Text("\(projectConversations.count)")
                        .font(.system(size: 11, weight: .semibold, design: .rounded))
                        .foregroundStyle(Theme.tertiaryInk)
                        .monospacedDigit()
                }
                Spacer()
                Button {
                    Haptics.tap()
                    showAssignConv = true
                } label: {
                    Label("移入对话", systemImage: "folder.badge.plus")
                        .font(.system(size: 12, weight: .medium))
                        .foregroundStyle(Theme.ink)
                        .padding(.horizontal, 9)
                        .padding(.vertical, 5)
                        .background(Theme.surfaceSubtle, in: Capsule())
                }
                .buttonStyle(.plain)
            }
            .padding(.horizontal, 4)

            if projectConversations.isEmpty {
                VStack(spacing: 6) {
                    Image(systemName: "bubble.left.and.bubble.right")
                        .font(.system(size: 20, weight: .light))
                        .foregroundStyle(Theme.tertiaryInk)
                    Text("还没有项目对话")
                        .font(.system(size: 13.5, weight: .medium))
                        .foregroundStyle(Theme.secondaryInk)
                    Text("点上方「新建对话」开始，或移入已有对话")
                        .font(.system(size: 12))
                        .foregroundStyle(Theme.tertiaryInk)
                }
                .frame(maxWidth: .infinity)
                .padding(.vertical, 20)
                .padding(.horizontal, 16)
                .background(Theme.surface, in: RoundedRectangle(cornerRadius: 16, style: .continuous))
                .overlay {
                    RoundedRectangle(cornerRadius: 16, style: .continuous)
                        .strokeBorder(Theme.hairline, lineWidth: 0.7)
                }
            } else {
                VStack(spacing: 0) {
                    ForEach(Array(projectConversations.enumerated()), id: \.element.id) { idx, c in
                        if idx > 0 {
                            Rectangle()
                                .fill(Theme.hairline)
                                .frame(height: 0.6)
                                .padding(.leading, 14)
                        }
                        HStack(spacing: 8) {
                            Button {
                                Haptics.selection()
                                onSelectConversation(c.id)
                            } label: {
                                VStack(alignment: .leading, spacing: 3) {
                                    HStack(spacing: 6) {
                                        if c.running {
                                            Circle()
                                                .fill(Theme.accent)
                                                .frame(width: 6, height: 6)
                                                .shimmer(true)
                                        }
                                        Text(c.title)
                                            .font(.system(size: 15, weight: .medium))
                                            .foregroundStyle(Theme.ink)
                                            .lineLimit(1)
                                    }
                                    let trimmedPreview = c.preview.trimmingCharacters(in: .whitespacesAndNewlines)
                                    if !trimmedPreview.isEmpty && trimmedPreview != c.title {
                                        Text(trimmedPreview)
                                            .font(.system(size: 12.5))
                                            .foregroundStyle(Theme.secondaryInk)
                                            .lineLimit(1)
                                    }
                                    Text(XuyuDateFormatters.relativeString(for: c.updatedAt))
                                        .font(.system(size: 11.5))
                                        .foregroundStyle(Theme.tertiaryInk)
                                }
                                .frame(maxWidth: .infinity, alignment: .leading)
                                .contentShape(Rectangle())
                            }
                            .buttonStyle(.plain)

                            Menu {
                                Button(role: .destructive) {
                                    Haptics.tap()
                                    store.moveConversation(c.id, toProject: nil, config: settings.config)
                                } label: {
                                    Label("移出项目", systemImage: "folder.badge.minus")
                                }
                            } label: {
                                Image(systemName: "ellipsis")
                                    .font(.system(size: 14, weight: .medium))
                                    .foregroundStyle(Theme.tertiaryInk)
                                    .frame(width: 28, height: 28)
                                    .contentShape(Rectangle())
                            }
                            .buttonStyle(.plain)
                            .accessibilityLabel("更多操作")
                        }
                        .padding(.horizontal, 14)
                        .padding(.vertical, 11)
                        .contextMenu {
                            Button(role: .destructive) {
                                store.moveConversation(c.id, toProject: nil, config: settings.config)
                            } label: {
                                Label("移出项目", systemImage: "folder.badge.minus")
                            }
                        }
                    }
                }
                .background(Theme.surface, in: RoundedRectangle(cornerRadius: 16, style: .continuous))
                .overlay {
                    RoundedRectangle(cornerRadius: 16, style: .continuous)
                        .strokeBorder(Theme.hairline, lineWidth: 0.7)
                }
            }
        }
    }

    private func loadDetail() async {
        loading = true
        defer { loading = false }
        do {
            let detail = try await BackendAPI.getProject(id: project.id, config: settings.config)
            project = detail.project
            files = detail.files
            memories = detail.memories ?? []
            store.upsertLocalProject(detail.project)
        } catch {
            errorMsg = error.localizedDescription
        }
    }
}

// MARK: - 项目设定页（专属指令 + 项目知识库 + 项目记忆）

private struct ProjectSettingsView: View {
    @Environment(ChatStore.self) private var store
    @Environment(SettingsStore.self) private var settings

    @Binding var project: ProjectItem
    @Binding var files: [ProjectKnowledgeFile]
    @Binding var memories: [ProjectMemoryItem]
    let onReload: () async -> Void

    @State private var showEditor = false
    @State private var showAddNote = false
    @State private var showMemoryEditor = false
    @State private var editingMemory: ProjectMemoryItem? = nil
    @State private var viewingFile: SelectTextPayload? = nil
    @State private var errorMsg: String? = nil

    var body: some View {
        ScrollView {
            VStack(alignment: .leading, spacing: 20) {
                instructionsSection
                knowledgeSection
                memorySection
            }
            .padding(.horizontal, 16)
            .padding(.top, 12)
            .padding(.bottom, 24)
        }
        .background(Theme.background.ignoresSafeArea())
        .navigationTitle("项目设定")
        .navigationBarTitleDisplayMode(.inline)
        .toolbar {
            ToolbarItem(placement: .topBarTrailing) {
                Button("编辑信息") {
                    Haptics.tap()
                    showEditor = true
                }
                .font(.system(size: 14.5, weight: .medium))
            }
        }
        .refreshable {
            await onReload()
        }
        .sheet(isPresented: $showEditor) {
            ProjectEditorSheet(existing: project) { updated in
                project = updated
                store.upsertLocalProject(updated)
            }
            .environment(settings)
            .tint(Theme.accent)
        }
        .sheet(isPresented: $showAddNote) {
            AddProjectNoteSheet(projectID: project.id) { created in
                files.insert(created, at: 0)
                project.fileCount = files.count
                store.upsertLocalProject(project)
            }
            .environment(settings)
            .tint(Theme.accent)
        }
        .sheet(isPresented: $showMemoryEditor) {
            AddProjectMemorySheet(projectID: project.id, existing: editingMemory) { saved in
                if let idx = memories.firstIndex(where: { $0.id == saved.id }) {
                    memories[idx] = saved
                } else {
                    memories.insert(saved, at: 0)
                }
                memories.sort {
                    if $0.pinned != $1.pinned { return $0.pinned && !$1.pinned }
                    return $0.updatedAt > $1.updatedAt
                }
                project.memoryCount = memories.count
                store.upsertLocalProject(project)
            }
            .environment(settings)
            .tint(Theme.accent)
        }
        .sheet(item: $viewingFile) { payload in
            TextSelectionSheet(payload: payload)
                .tint(Theme.accent)
        }
        .alert("操作失败", isPresented: Binding(get: { errorMsg != nil }, set: { if !$0 { errorMsg = nil } })) {
            Button("好", role: .cancel) {}
        } message: {
            Text(errorMsg ?? "")
        }
    }

    private var instructionsSection: some View {
        VStack(alignment: .leading, spacing: 8) {
            HStack {
                Text("专属指令")
                    .font(.system(size: 13, weight: .semibold))
                    .foregroundStyle(Theme.secondaryInk)
                Spacer()
                Button {
                    Haptics.tap()
                    showEditor = true
                } label: {
                    Text(project.instructions.isEmpty ? "添加" : "编辑")
                        .font(.system(size: 12, weight: .medium))
                        .foregroundStyle(Theme.ink)
                        .padding(.horizontal, 9)
                        .padding(.vertical, 5)
                        .background(Theme.surfaceSubtle, in: Capsule())
                }
                .buttonStyle(.plain)
            }
            .padding(.horizontal, 4)

            Button {
                Haptics.tap()
                showEditor = true
            } label: {
                if project.instructions.isEmpty {
                    HStack(spacing: 8) {
                        Text("未设置专属指令，点此添加回复风格与规则")
                            .font(.system(size: 13))
                            .foregroundStyle(Theme.tertiaryInk)
                            .lineLimit(1)
                        Spacer(minLength: 4)
                        Image(systemName: "chevron.right")
                            .font(.system(size: 11, weight: .semibold))
                            .foregroundStyle(Theme.tertiaryInk)
                    }
                    .padding(.horizontal, 14)
                    .padding(.vertical, 12)
                    .frame(maxWidth: .infinity, alignment: .leading)
                    .background(Theme.surface, in: RoundedRectangle(cornerRadius: 14, style: .continuous))
                    .overlay {
                        RoundedRectangle(cornerRadius: 14, style: .continuous)
                            .strokeBorder(Theme.hairline, lineWidth: 0.7)
                    }
                } else {
                    Text(project.instructions)
                        .font(.system(size: 13))
                        .foregroundStyle(Theme.secondaryInk)
                        .lineLimit(4)
                        .lineSpacing(3)
                        .multilineTextAlignment(.leading)
                        .padding(13)
                        .frame(maxWidth: .infinity, alignment: .leading)
                        .background(Theme.surface, in: RoundedRectangle(cornerRadius: 14, style: .continuous))
                        .overlay {
                            RoundedRectangle(cornerRadius: 14, style: .continuous)
                                .strokeBorder(Theme.hairline, lineWidth: 0.7)
                        }
                }
            }
            .buttonStyle(.plain)
        }
    }

    private var memorySection: some View {
        VStack(alignment: .leading, spacing: 10) {
            HStack(spacing: 8) {
                Text("项目记忆")
                    .font(.system(size: 13, weight: .semibold))
                    .foregroundStyle(Theme.secondaryInk)
                if !memories.isEmpty {
                    Text("\(memories.count)")
                        .font(.system(size: 11, weight: .semibold, design: .rounded))
                        .foregroundStyle(Theme.tertiaryInk)
                        .monospacedDigit()
                }
                Spacer()
                Button {
                    Haptics.selection()
                    Task { await toggleProjectMemory(!project.memoryEnabled) }
                } label: {
                    Text(project.memoryEnabled ? "自动记忆：开" : "自动记忆：关")
                        .font(.system(size: 11.5, weight: .medium))
                        .foregroundStyle(project.memoryEnabled ? Theme.ink : Theme.tertiaryInk)
                        .padding(.horizontal, 9)
                        .padding(.vertical, 5)
                        .background(Theme.surfaceSubtle, in: Capsule())
                }
                .buttonStyle(.plain)

                Button {
                    Haptics.tap()
                    editingMemory = nil
                    showMemoryEditor = true
                } label: {
                    Label("添加", systemImage: "plus")
                        .font(.system(size: 12, weight: .medium))
                        .foregroundStyle(Theme.ink)
                        .padding(.horizontal, 9)
                        .padding(.vertical, 5)
                        .background(Theme.surfaceSubtle, in: Capsule())
                }
                .buttonStyle(.plain)
            }
            .padding(.horizontal, 4)

            if memories.isEmpty {
                Text("暂无记忆 · 本项目对话将自动沉淀决策与规范")
                    .font(.system(size: 12.5))
                    .foregroundStyle(Theme.tertiaryInk)
                    .frame(maxWidth: .infinity, alignment: .leading)
                    .padding(.horizontal, 14)
                    .padding(.vertical, 12)
                    .background(Theme.surface, in: RoundedRectangle(cornerRadius: 14, style: .continuous))
                    .overlay {
                        RoundedRectangle(cornerRadius: 14, style: .continuous)
                            .strokeBorder(Theme.hairline, lineWidth: 0.7)
                    }
            } else {
                VStack(spacing: 0) {
                    ForEach(Array(memories.enumerated()), id: \.element.id) { idx, mem in
                        if idx > 0 {
                            Rectangle()
                                .fill(Theme.hairline)
                                .frame(height: 0.6)
                                .padding(.leading, 14)
                        }
                        HStack(alignment: .top, spacing: 8) {
                            Button {
                                Haptics.tap()
                                editingMemory = mem
                                showMemoryEditor = true
                            } label: {
                                VStack(alignment: .leading, spacing: 5) {
                                    Text(mem.content)
                                        .font(.system(size: 13.5))
                                        .foregroundStyle(Theme.ink)
                                        .lineLimit(3)
                                        .multilineTextAlignment(.leading)
                                    HStack(spacing: 6) {
                                        Text(mem.source == "ai" ? "AI 提炼" : "手动")
                                            .font(.system(size: 10.5, weight: .medium))
                                            .foregroundStyle(Theme.secondaryInk)
                                            .padding(.horizontal, 6)
                                            .padding(.vertical, 1.5)
                                            .background(Theme.surfaceSubtle, in: Capsule())
                                        if mem.pinned {
                                            Image(systemName: "pin.fill")
                                                .font(.system(size: 9.5))
                                                .foregroundStyle(Theme.tertiaryInk)
                                        }
                                    }
                                }
                                .frame(maxWidth: .infinity, alignment: .leading)
                                .contentShape(Rectangle())
                            }
                            .buttonStyle(.plain)

                            VStack(spacing: 4) {
                                Button {
                                    Haptics.selection()
                                    Task { await toggleMemoryPin(mem) }
                                } label: {
                                    Image(systemName: mem.pinned ? "pin.fill" : "pin")
                                        .font(.system(size: 12))
                                        .foregroundStyle(mem.pinned ? Theme.ink : Theme.tertiaryInk)
                                        .frame(width: 26, height: 26)
                                }
                                .buttonStyle(.plain)

                                Button(role: .destructive) {
                                    Haptics.tap()
                                    Task { await deleteMemory(mem) }
                                } label: {
                                    Image(systemName: "trash")
                                        .font(.system(size: 12))
                                        .foregroundStyle(Theme.tertiaryInk)
                                        .frame(width: 26, height: 26)
                                }
                                .buttonStyle(.plain)
                            }
                        }
                        .padding(.horizontal, 12)
                        .padding(.vertical, 10)
                    }
                }
                .background(Theme.surface, in: RoundedRectangle(cornerRadius: 16, style: .continuous))
                .overlay {
                    RoundedRectangle(cornerRadius: 16, style: .continuous)
                        .strokeBorder(Theme.hairline, lineWidth: 0.7)
                }
            }
        }
    }

    private var knowledgeSection: some View {
        VStack(alignment: .leading, spacing: 10) {
            HStack(spacing: 6) {
                Text("项目知识库")
                    .font(.system(size: 13, weight: .semibold))
                    .foregroundStyle(Theme.secondaryInk)
                if !files.isEmpty {
                    Text("\(files.count)")
                        .font(.system(size: 11, weight: .semibold, design: .rounded))
                        .foregroundStyle(Theme.tertiaryInk)
                        .monospacedDigit()
                }
                Spacer()
                Button {
                    Haptics.tap()
                    showAddNote = true
                } label: {
                    Label("笔记", systemImage: "square.and.pencil")
                        .font(.system(size: 12, weight: .medium))
                        .foregroundStyle(Theme.ink)
                        .padding(.horizontal, 9)
                        .padding(.vertical, 5)
                        .background(Theme.surfaceSubtle, in: Capsule())
                }
                .buttonStyle(.plain)

                Button {
                    Haptics.tap()
                    importTextFile()
                } label: {
                    Label("导入", systemImage: "doc.badge.plus")
                        .font(.system(size: 12, weight: .medium))
                        .foregroundStyle(Theme.ink)
                        .padding(.horizontal, 9)
                        .padding(.vertical, 5)
                        .background(Theme.surfaceSubtle, in: Capsule())
                }
                .buttonStyle(.plain)
            }
            .padding(.horizontal, 4)

            if files.isEmpty {
                Text("暂无资料 · 添加笔记或导入文档，项目内对话将自动参考")
                    .font(.system(size: 12.5))
                    .foregroundStyle(Theme.tertiaryInk)
                    .frame(maxWidth: .infinity, alignment: .leading)
                    .padding(.horizontal, 14)
                    .padding(.vertical, 12)
                    .background(Theme.surface, in: RoundedRectangle(cornerRadius: 14, style: .continuous))
                    .overlay {
                        RoundedRectangle(cornerRadius: 14, style: .continuous)
                            .strokeBorder(Theme.hairline, lineWidth: 0.7)
                    }
            } else {
                VStack(spacing: 0) {
                    ForEach(Array(files.enumerated()), id: \.element.id) { idx, file in
                        if idx > 0 {
                            Rectangle()
                                .fill(Theme.hairline)
                                .frame(height: 0.6)
                                .padding(.leading, 50)
                        }
                        HStack(spacing: 10) {
                            Button {
                                Haptics.tap()
                                viewingFile = SelectTextPayload(text: file.content)
                            } label: {
                                HStack(spacing: 10) {
                                    ZStack {
                                        RoundedRectangle(cornerRadius: 8, style: .continuous)
                                            .fill(Theme.surfaceSubtle)
                                            .frame(width: 30, height: 30)
                                        Image(systemName: "doc.text")
                                            .font(.system(size: 13.5, weight: .medium))
                                            .foregroundStyle(Theme.ink)
                                    }
                                    VStack(alignment: .leading, spacing: 2) {
                                        Text(file.title)
                                            .font(.system(size: 14, weight: .medium))
                                            .foregroundStyle(Theme.ink)
                                            .lineLimit(1)
                                        Text("\(file.content.count) 字")
                                            .font(.system(size: 11.5))
                                            .foregroundStyle(Theme.tertiaryInk)
                                            .monospacedDigit()
                                    }
                                    Spacer(minLength: 4)
                                }
                                .contentShape(Rectangle())
                            }
                            .buttonStyle(.plain)

                            Button(role: .destructive) {
                                Haptics.tap()
                                Task { await deleteFile(file) }
                            } label: {
                                Image(systemName: "trash")
                                    .font(.system(size: 13))
                                    .foregroundStyle(Theme.tertiaryInk)
                                    .frame(width: 28, height: 28)
                            }
                            .buttonStyle(.plain)
                        }
                        .padding(.horizontal, 12)
                        .padding(.vertical, 10)
                    }
                }
                .background(Theme.surface, in: RoundedRectangle(cornerRadius: 16, style: .continuous))
                .overlay {
                    RoundedRectangle(cornerRadius: 16, style: .continuous)
                        .strokeBorder(Theme.hairline, lineWidth: 0.7)
                }
            }
        }
    }

    private func toggleProjectMemory(_ enabled: Bool) async {
        do {
            let updated = try await BackendAPI.updateProject(
                id: project.id,
                memoryEnabled: enabled,
                config: settings.config
            )
            project = updated
            store.upsertLocalProject(updated)
        } catch {
            errorMsg = error.localizedDescription
        }
    }

    private func toggleMemoryPin(_ mem: ProjectMemoryItem) async {
        do {
            let updated = try await BackendAPI.updateProjectMemory(
                projectID: project.id,
                memoryID: mem.id,
                pinned: !mem.pinned,
                config: settings.config
            )
            if let idx = memories.firstIndex(where: { $0.id == updated.id }) {
                memories[idx] = updated
            }
            memories.sort {
                if $0.pinned != $1.pinned { return $0.pinned && !$1.pinned }
                return $0.updatedAt > $1.updatedAt
            }
        } catch {
            errorMsg = error.localizedDescription
        }
    }

    private func deleteMemory(_ mem: ProjectMemoryItem) async {
        do {
            try await BackendAPI.deleteProjectMemory(
                projectID: project.id,
                memoryID: mem.id,
                config: settings.config
            )
            memories.removeAll { $0.id == mem.id }
            project.memoryCount = memories.count
            store.upsertLocalProject(project)
            Haptics.soft()
        } catch {
            errorMsg = error.localizedDescription
        }
    }

    private func deleteFile(_ file: ProjectKnowledgeFile) async {
        do {
            try await BackendAPI.deleteProjectFile(projectID: project.id, fileID: file.id, config: settings.config)
            files.removeAll { $0.id == file.id }
            project.fileCount = files.count
            store.upsertLocalProject(project)
            Haptics.soft()
        } catch {
            errorMsg = error.localizedDescription
        }
    }

    private func importTextFile() {
        NativeMediaPresenter.shared.presentFilePicker { urls in
            guard let url = urls.first else { return }
            Task { @MainActor in
                let scoped = url.startAccessingSecurityScopedResource()
                defer { if scoped { url.stopAccessingSecurityScopedResource() } }
                guard let data = try? Data(contentsOf: url), !data.isEmpty else {
                    errorMsg = "无法读取所选文件。"
                    return
                }
                guard let text = String(data: data.prefix(180_000), encoding: .utf8), !text.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty else {
                    errorMsg = "仅支持导入 UTF-8 文本、Markdown 或代码文件。"
                    return
                }
                do {
                    let created = try await BackendAPI.addProjectFile(
                        projectID: project.id,
                        title: url.lastPathComponent,
                        content: text,
                        mime: "text/plain",
                        config: settings.config
                    )
                    files.insert(created, at: 0)
                    project.fileCount = files.count
                    store.upsertLocalProject(project)
                    Haptics.success()
                } catch {
                    errorMsg = error.localizedDescription
                }
            }
        } onError: { msg in
            errorMsg = msg
        }
    }
}

// MARK: - 新建/编辑项目弹窗

private struct ProjectEditorSheet: View {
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

private struct AddProjectNoteSheet: View {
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

private struct AddProjectMemorySheet: View {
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

private struct AssignConversationSheet: View {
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
