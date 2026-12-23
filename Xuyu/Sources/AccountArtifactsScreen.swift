import QuickLook
import SwiftUI

private struct AccountWebPreviewItem: Identifiable {
    var id: String { "\(artifact.id)-\(url.path)" }
    let artifact: AccountArtifact
    let file: FileAttachment
    let url: URL
}

/// 账号常驻工件工作台（脱离单条会话独立存在，删对话不丢，支持随时打开交互、原地升级与带入对话）
struct AccountArtifactsScreen: View {
    @Environment(ChatStore.self) private var store
    @Environment(SettingsStore.self) private var settings
    @Environment(\.dismiss) private var dismiss

    let onChatWithArtifact: (AccountArtifact) -> Void

    @State private var query = ""
    @State private var openRowID: String?
    @State private var loadingID: String?
    @State private var webPreview: AccountWebPreviewItem?
    @State private var cardPreview: AccountArtifact?
    @State private var quickLookURL: URL?
    @State private var renaming: AccountArtifact?
    @State private var renameDraft = ""
    @State private var descDraft = ""
    @State private var errorTip: String?
    @State private var pendingDeleteItem: AccountArtifact?
    @State private var pendingDeleteTask: Task<Void, Never>?

    private var filtered: [AccountArtifact] {
        let base = store.accountArtifacts.filter { $0.id != pendingDeleteItem?.id }
        let q = query.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !q.isEmpty else { return base }
        return base.filter {
            $0.title.localizedCaseInsensitiveContains(q) ||
            $0.description.localizedCaseInsensitiveContains(q) ||
            $0.kindLabel.localizedCaseInsensitiveContains(q)
        }
    }

    var body: some View {
        NavigationStack {
            Group {
                if store.accountArtifacts.isEmpty {
                    emptyView
                } else if filtered.isEmpty {
                    VStack(spacing: 8) {
                        Spacer()
                        Text("没有找到匹配的工件")
                            .font(.subheadline)
                            .foregroundStyle(Theme.tertiaryInk)
                        Spacer()
                    }
                    .frame(maxWidth: .infinity, maxHeight: .infinity)
                    .background(Theme.background)
                } else {
                    ScrollView {
                        LazyVStack(spacing: 12) {
                            ForEach(filtered) { item in
                                SwipeActionRow(
                                    rowID: item.id,
                                    openID: $openRowID,
                                    cornerRadius: 16,
                                    actionWidth: 58,
                                    actions: [
                                        SwipeRowAction(
                                            id: "rename-\(item.id)",
                                            title: "重命名",
                                            icon: "pencil",
                                            tint: Theme.accent
                                        ) {
                                            renameDraft = item.title
                                            descDraft = item.description
                                            renaming = item
                                        },
                                        SwipeRowAction(
                                            id: "delete-\(item.id)",
                                            title: "删除",
                                            icon: "trash",
                                            tint: Theme.destructive,
                                            role: .destructive
                                        ) {
                                            scheduleDelete(item)
                                        },
                                    ]
                                ) {
                                    artifactRow(item)
                                }
                            }
                        }
                        .padding(.horizontal, 16)
                        .padding(.vertical, 10)
                    }
                    .background(Theme.background)
                    .refreshable {
                        openRowID = nil
                        await store.refreshAccountArtifacts()
                    }
                    .onChange(of: query) { _, _ in
                        openRowID = nil
                    }
                }
            }
            .navigationTitle("我的工件")
            .navigationBarTitleDisplayMode(.inline)
            .searchable(text: $query, prompt: "搜索常驻工件")
            .toolbar {
                ToolbarItem(placement: .confirmationAction) {
                    Button("完成") { dismiss() }
                }
            }
            .task {
                await store.refreshAccountArtifacts()
            }
            .quickLookPreview($quickLookURL)
            .sheet(item: $webPreview) { item in
                HTMLPreviewSheet(
                    title: item.artifact.title,
                    fileURL: item.url,
                    isSVG: item.file.isSVG,
                    artifact: item.file.isInteractive ? item.file : nil,
                    accountArtifact: item.artifact,
                    onChatWithArtifact: { art in
                        webPreview = nil
                        dismiss()
                        onChatWithArtifact(art)
                    }
                )
                .environment(store)
                .environment(settings)
                .tint(Theme.accent)
                .preferredColorScheme(settings.appearanceMode.colorScheme)
            }
            .sheet(item: $cardPreview) { art in
                AccountCardDetailSheet(artifact: art) { selected in
                    cardPreview = nil
                    dismiss()
                    onChatWithArtifact(selected)
                }
                .environment(store)
                .environment(settings)
                .tint(Theme.accent)
                .preferredColorScheme(settings.appearanceMode.colorScheme)
            }
            .alert("编辑工件信息", isPresented: Binding(
                get: { renaming != nil },
                set: { if !$0 { renaming = nil } }
            )) {
                TextField("标题", text: $renameDraft)
                TextField("简介（选填）", text: $descDraft)
                Button("取消", role: .cancel) { renaming = nil }
                Button("保存") {
                    if let item = renaming {
                        store.renameAccountArtifact(
                            id: item.id,
                            title: renameDraft,
                            description: descDraft,
                            config: settings.config
                        )
                    }
                    renaming = nil
                }
            }
            .alert("无法打开工件", isPresented: Binding(
                get: { errorTip != nil },
                set: { if !$0 { errorTip = nil } }
            )) {
                Button("好", role: .cancel) {}
            } message: {
                Text(errorTip ?? "")
            }
            .overlay(alignment: .bottom) {
                if let pending = pendingDeleteItem {
                    HStack(spacing: 10) {
                        Text("已删除「\(pending.title)」")
                            .font(.system(size: 13.5, weight: .medium))
                            .foregroundStyle(Theme.ink)
                            .lineLimit(1)
                        Spacer(minLength: 4)
                        Button {
                            Haptics.selection()
                            undoDelete()
                        } label: {
                            Text("撤销")
                                .font(.system(size: 13.5, weight: .semibold))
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
            .onDisappear {
                commitPendingDelete()
            }
        }
        .preferredColorScheme(settings.appearanceMode.colorScheme)
    }

    private func scheduleDelete(_ item: AccountArtifact) {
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
                store.deleteAccountArtifact(id: targetID, config: settings.config)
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
            store.deleteAccountArtifact(id: prev.id, config: settings.config)
        }
    }

    private var emptyView: some View {
        VStack(spacing: 14) {
            Spacer()
            ZStack {
                Circle()
                    .fill(Theme.accentSoft)
                    .frame(width: 60, height: 60)
                Image(systemName: "square.stack.3d.up.fill")
                    .font(.system(size: 26))
                    .foregroundStyle(Theme.accent)
            }
            Text("还没有工件")
                .font(.headline)
                .foregroundStyle(Theme.ink)
            Spacer()
        }
        .frame(maxWidth: .infinity, maxHeight: .infinity)
        .background(Theme.background)
    }

    private func artifactRow(_ item: AccountArtifact) -> some View {
        HStack(spacing: 10) {
            Button {
                openArtifact(item)
            } label: {
                HStack(spacing: 12) {
                    ZStack {
                        RoundedRectangle(cornerRadius: 12, style: .continuous)
                            .fill(Theme.accentSoft)
                            .frame(width: 42, height: 42)
                        Image(systemName: item.iconName)
                            .font(.system(size: 17, weight: .medium))
                            .foregroundStyle(Theme.accent)
                    }

                    VStack(alignment: .leading, spacing: 3) {
                        HStack(spacing: 6) {
                            Text(item.title)
                                .font(.system(size: 15, weight: .semibold))
                                .foregroundStyle(Theme.ink)
                                .lineLimit(1)
                            if item.contentRev > 1 {
                                Text("v\(item.contentRev)")
                                    .font(.system(size: 10.5, weight: .semibold, design: .rounded))
                                    .foregroundStyle(Theme.accent)
                                    .padding(.horizontal, 6)
                                    .padding(.vertical, 1.5)
                                    .background(Theme.accentSoft, in: Capsule())
                            }
                        }
                        Text(item.description.isEmpty ? "\(item.kindLabel) · \(relativeTime(item.updatedAt))" : item.description)
                            .font(.system(size: 12.5))
                            .foregroundStyle(Theme.secondaryInk)
                            .lineLimit(1)
                    }

                    Spacer(minLength: 4)
                }
                .contentShape(Rectangle())
            }
            .buttonStyle(.plain)

            if loadingID == item.id {
                ProgressView()
                    .controlSize(.small)
                    .tint(Theme.accent)
                    .frame(width: 34, height: 34)
            } else {
                Button {
                    Haptics.selection()
                    dismiss()
                    onChatWithArtifact(item)
                } label: {
                    Image(systemName: "plus.bubble")
                        .font(.system(size: 14.5, weight: .medium))
                        .foregroundStyle(Theme.accent)
                        .frame(width: 34, height: 34)
                        .background(Theme.accentSoft, in: Circle())
                }
                .buttonStyle(.plain)
                .accessibilityLabel("添加到对话")
            }
        }
        .padding(12)
        .background(Theme.surface, in: RoundedRectangle(cornerRadius: 16, style: .continuous))
        .overlay {
            RoundedRectangle(cornerRadius: 16, style: .continuous)
                .strokeBorder(Theme.hairline, lineWidth: 0.8)
        }
        .contentShape(RoundedRectangle(cornerRadius: 16, style: .continuous))
        .contextMenu {
            Button {
                openArtifact(item)
            } label: { Label("打开", systemImage: "arrow.up.right.square") }
            Button {
                dismiss()
                onChatWithArtifact(item)
            } label: { Label("带入对话 / 找 AI 升级", systemImage: "plus.bubble") }
            Button {
                renameDraft = item.title
                descDraft = item.description
                renaming = item
            } label: { Label("编辑名称与简介", systemImage: "pencil") }
            Divider()
            Button(role: .destructive) {
                scheduleDelete(item)
            } label: { Label("删除账号工件", systemImage: "trash") }
        }
    }

    private func openArtifact(_ item: AccountArtifact) {
        Haptics.tap()
        loadingID = item.id
        Task {
            defer { loadingID = nil }
            let latest = await store.fetchLatestAccountArtifact(item.id, config: settings.config) ?? item
            if let file = latest.file {
                do {
                    let url = try await BackendAPI.downloadFile(file, config: settings.config)
                    if file.isWebPreviewable {
                        webPreview = AccountWebPreviewItem(artifact: latest, file: file, url: url)
                    } else {
                        quickLookURL = url
                    }
                } catch {
                    errorTip = error.localizedDescription
                }
            } else if latest.card != nil {
                cardPreview = latest
            } else {
                errorTip = "该工件暂无可预览内容。"
            }
        }
    }

    private func relativeTime(_ date: Date) -> String {
        XuyuDateFormatters.relativeString(for: date)
    }
}

/// 账号原生卡片独立预览与实时勾选页
private struct AccountCardDetailSheet: View {
    let artifact: AccountArtifact
    let onChat: (AccountArtifact) -> Void

    @Environment(ChatStore.self) private var store
    @Environment(\.dismiss) private var dismiss

    private var liveArtifact: AccountArtifact {
        store.accountArtifacts.first(where: { $0.id == artifact.id }) ?? artifact
    }

    var body: some View {
        if let card = liveArtifact.card, card.type == "doc" {
            LiveDocReaderSheet(card: card)
                .environment(store)
        } else {
            NavigationStack {
                ScrollView {
                    if let card = liveArtifact.card {
                        NativeCardView(card: card)
                            .padding(18)
                    }
                }
                .background(Theme.background)
                .navigationTitle(liveArtifact.title)
                .navigationBarTitleDisplayMode(.inline)
                .toolbar {
                    ToolbarItem(placement: .topBarLeading) {
                        Button {
                            Haptics.selection()
                            onChat(liveArtifact)
                        } label: {
                            Label("找 AI 聊", systemImage: "plus.bubble")
                        }
                    }
                    ToolbarItem(placement: .confirmationAction) {
                        Button("完成") { dismiss() }
                    }
                }
            }
        }
    }
}
