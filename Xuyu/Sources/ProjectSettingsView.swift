import SwiftUI
import UniformTypeIdentifiers

// MARK: - 项目设定页（专属指令 + 项目知识库 + 项目记忆）

struct ProjectSettingsView: View {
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
