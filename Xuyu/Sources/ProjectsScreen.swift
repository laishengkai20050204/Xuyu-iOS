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
            .preferredColorScheme(settings.appearanceMode.colorScheme)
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
                .preferredColorScheme(settings.appearanceMode.colorScheme)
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
