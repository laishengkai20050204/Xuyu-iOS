import SwiftUI

/// Claude 风格 + 原生 List 的左侧滑出抽屉：
/// 原生高频复用滚动、左滑删除/重命名、液态玻璃悬浮搜索与设置胶囊。
struct HistoryDrawer: View {
    @Environment(ChatStore.self) private var store
    @Environment(SettingsStore.self) private var settings
    @Environment(\.scenePhase) private var scenePhase

    let isOpen: Bool
    let onSelect: (String) -> Void
    var onSelectMessage: ((String, String) -> Void)? = nil
    let onNewChat: () -> Void
    let onOpenProjects: () -> Void
    let onOpenAccountArtifacts: () -> Void
    let onOpenCloudBrowser: () -> Void
    let onOpenSettings: () -> Void

    @State private var query = ""
    @State private var searchResults: [ConversationSearchResult] = []
    @State private var isSearching = false
    @State private var searchTask: Task<Void, Never>?
    @State private var openRowID: String?
    @State private var renamingConv: Conversation?
    @State private var renameDraft = ""
    @State private var pendingDeleteConv: Conversation?
    @State private var pendingDeleteTask: Task<Void, Never>?

    private var trimmedQuery: String {
        query.trimmingCharacters(in: .whitespacesAndNewlines)
    }

    private var filtered: [Conversation] {
        let base = store.sorted.filter { $0.id != pendingDeleteConv?.id }
        let q = trimmedQuery
        guard !q.isEmpty else { return base }
        return base.filter { c in
            c.title.localizedCaseInsensitiveContains(q) ||
            c.preview.localizedCaseInsensitiveContains(q) ||
            c.messages.contains { $0.content.localizedCaseInsensitiveContains(q) }
        }
    }

    private var sections: [(String, [Conversation])] {
        let cal = Calendar.current
        var pinned: [Conversation] = [], today: [Conversation] = [], week: [Conversation] = [], older: [Conversation] = []
        for c in filtered {
            if c.pinned { pinned.append(c) }
            else if cal.isDateInToday(c.updatedAt) { today.append(c) }
            else if let d = cal.dateComponents([.day], from: c.updatedAt, to: Date()).day, d < 7 { week.append(c) }
            else { older.append(c) }
        }
        return [("置顶", pinned), ("今天", today), ("最近 7 天", week), ("更早", older)].filter { !$0.1.isEmpty }
    }

    var body: some View {
        VStack(spacing: 0) {
            // 抽屉顶栏：品牌字标 + 液态玻璃新建按钮
            HStack(spacing: 10) {
                Mascot(size: 22)
                Text("絮语")
                    .font(.system(size: 21, weight: .medium, design: .serif))
                    .foregroundStyle(Theme.ink)
                Spacer()
                Button {
                    Haptics.selection()
                    onNewChat()
                } label: {
                    Image(systemName: "square.and.pencil")
                        .font(.system(size: 15, weight: .regular))
                        .foregroundStyle(Theme.ink)
                        .frame(width: 22, height: 22)
                }
                .liquidGlassButton(prominent: false, circle: true)
                .accessibilityLabel("新建对话")
            }
            .padding(.horizontal, 16)
            .padding(.top, 12)
            .padding(.bottom, 10)

            // 液态玻璃搜索胶囊
            HStack(spacing: 8) {
                Image(systemName: "magnifyingglass")
                    .font(.system(size: 14))
                    .foregroundStyle(Theme.tertiaryInk)
                TextField("搜索对话", text: $query)
                    .font(.system(size: 15))
                    .foregroundStyle(Theme.ink)
                    .tint(Theme.accent)
                if !query.isEmpty {
                    Button {
                        query = ""
                    } label: {
                        Image(systemName: "xmark.circle.fill")
                            .font(.system(size: 14))
                            .foregroundStyle(Theme.tertiaryInk)
                    }
                    .buttonStyle(.plain)
                }
            }
            .padding(.horizontal, 14)
            .padding(.vertical, 9)
            .liquidGlassCapsuleSurface()
            .padding(.horizontal, 14)
            .padding(.bottom, 8)

            // 常驻工作台入口（项目 ｜ 我的工件 ｜ 云浏览器，紧凑纵向排版零截断）
            HStack(spacing: 8) {
                quickLaunchTile(
                    icon: "folder",
                    title: "项目",
                    badge: store.projects.isEmpty ? nil : "\(store.projects.count)",
                    action: onOpenProjects
                )

                quickLaunchTile(
                    icon: "square.stack.3d.up.fill",
                    title: "我的工件",
                    badge: store.accountArtifacts.isEmpty ? nil : "\(store.accountArtifacts.count)",
                    action: onOpenAccountArtifacts
                )

                if settings.currentUser?.isFullTools == true {
                    quickLaunchTile(
                        icon: "globe",
                        title: "云浏览器",
                        badge: nil,
                        action: onOpenCloudBrowser
                    )
                }
            }
            .padding(.horizontal, 14)
            .padding(.bottom, 6)

            // 历史对话列表（ScrollView + 统一浮起圆角左滑胶囊，丝滑不抢滚动）
            if store.conversations.isEmpty {
                Spacer()
                VStack(spacing: 10) {
                    Image(systemName: "bubble.left.and.bubble.right")
                        .font(.system(size: 28))
                        .foregroundStyle(Theme.tertiaryInk)
                    Text("还没有对话")
                        .font(.subheadline.weight(.medium))
                        .foregroundStyle(Theme.secondaryInk)
                }
                .frame(maxWidth: .infinity)
                .padding(.horizontal, 24)
                Spacer()
            } else if !trimmedQuery.isEmpty {
                fullTextSearchView
            } else if sections.isEmpty {
                Spacer()
                Text("没有找到相关对话")
                    .font(.subheadline)
                    .foregroundStyle(Theme.tertiaryInk)
                Spacer()
            } else {
                ScrollView {
                    LazyVStack(alignment: .leading, spacing: 2) {
                        ForEach(sections, id: \.0) { title, items in
                            Text(title)
                                .font(.system(size: 12, weight: .semibold))
                                .foregroundStyle(Theme.tertiaryInk)
                                .padding(.horizontal, 14)
                                .padding(.top, 10)
                                .padding(.bottom, 4)

                            ForEach(items) { c in
                                SwipeActionRow(
                                    rowID: c.id,
                                    openID: $openRowID,
                                    cornerRadius: 11,
                                    actionWidth: 52,
                                    actions: [
                                        SwipeRowAction(
                                            id: "pin-\(c.id)",
                                            title: c.pinned ? "取消" : "置顶",
                                            icon: c.pinned ? "pin.slash" : "pin",
                                            tint: Theme.accent
                                        ) {
                                            openRowID = nil
                                            store.togglePin(c.id)
                                        },
                                        SwipeRowAction(
                                            id: "rename-\(c.id)",
                                            title: "重命名",
                                            icon: "pencil",
                                            tint: Theme.secondaryInk
                                        ) {
                                            renameDraft = c.title
                                            renamingConv = c
                                        },
                                        SwipeRowAction(
                                            id: "delete-\(c.id)",
                                            title: "删除",
                                            icon: "trash",
                                            tint: Theme.destructive,
                                            role: .destructive
                                        ) {
                                            scheduleDelete(c)
                                        },
                                    ]
                                ) {
                                    drawerRow(c)
                                }
                                .padding(.horizontal, 10)
                                .padding(.vertical, 1.5)
                            }
                        }
                    }
                    .padding(.bottom, 8)
                }
                .clipped()
                .softScrollEdge([.top, .bottom])
                .scrollDismissesKeyboard(.interactively)
                .refreshable {
                    openRowID = nil
                    await store.refreshList(force: true)
                    await store.refreshAccountArtifacts(force: true)
                }
                .onChange(of: query) { _, newValue in
                    openRowID = nil
                    scheduleSearch(for: newValue)
                }
                .onChange(of: store.currentID) { _, _ in
                    openRowID = nil
                }
                .onChange(of: isOpen) { _, opened in
                    if !opened {
                        openRowID = nil
                        commitPendingDelete()
                    }
                }
            }

            if let pending = pendingDeleteConv {
                HStack(spacing: 10) {
                    Text("已删除「\(pending.title)」")
                        .font(.system(size: 13, weight: .medium))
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
                            .padding(.horizontal, 8)
                            .padding(.vertical, 4)
                            .background(Theme.accentSoft, in: Capsule())
                    }
                    .buttonStyle(.plain)
                }
                .padding(.horizontal, 12)
                .padding(.vertical, 8)
                .background(Theme.surface, in: RoundedRectangle(cornerRadius: 13, style: .continuous))
                .overlay {
                    RoundedRectangle(cornerRadius: 13, style: .continuous)
                        .strokeBorder(Theme.hairline, lineWidth: 0.8)
                }
                .padding(.horizontal, 14)
                .padding(.top, 4)
                .transition(.move(edge: .bottom).combined(with: .opacity))
            }

            // 底部液态玻璃账号与设置入口卡片
            Button {
                Haptics.tap()
                onOpenSettings()
            } label: {
                HStack(spacing: 12) {
                    ZStack {
                        Circle()
                            .fill(Theme.accentSoft)
                            .frame(width: 34, height: 34)
                        if let user = settings.currentUser {
                            Text(user.avatarLetter)
                                .font(.system(size: 15, weight: .semibold, design: .serif))
                                .foregroundStyle(Theme.accent)
                        } else {
                            Image(systemName: "slider.horizontal.3")
                                .font(.system(size: 14, weight: .medium))
                                .foregroundStyle(Theme.accent)
                        }
                    }
                    VStack(alignment: .leading, spacing: 2) {
                        Text(settings.currentUser?.displayName ?? "设置与模型")
                            .font(.system(size: 15, weight: .medium))
                            .foregroundStyle(Theme.ink)
                            .lineLimit(1)
                        Text(drawerSubtitle)
                            .font(.system(size: 12))
                            .foregroundStyle(Theme.secondaryInk)
                            .lineLimit(1)
                    }
                    Spacer()
                    Image(systemName: "chevron.right")
                        .font(.system(size: 12, weight: .semibold))
                        .foregroundStyle(Theme.tertiaryInk)
                }
                .padding(.horizontal, 14)
                .padding(.vertical, 10)
                .liquidGlassCard(cornerRadius: 18)
                .contentShape(RoundedRectangle(cornerRadius: 18, style: .continuous))
            }
            .buttonStyle(PressableStyle(scale: 0.98))
            .padding(.horizontal, 14)
            .padding(.top, 6)
            .padding(.bottom, 12)
        }
        .background(Theme.sidebar.ignoresSafeArea())
        .overlay(alignment: .trailing) {
            Rectangle()
                .fill(Theme.hairline)
                .frame(width: 0.7)
                .ignoresSafeArea()
        }
        .alert("重命名对话", isPresented: Binding(
            get: { renamingConv != nil },
            set: { if !$0 { renamingConv = nil } }
        )) {
            TextField("标题", text: $renameDraft)
            Button("取消", role: .cancel) { renamingConv = nil }
            Button("保存") {
                if let c = renamingConv {
                    store.rename(c.id, to: renameDraft)
                }
                renamingConv = nil
            }
        }
        .animation(.snappy(duration: 0.24), value: pendingDeleteConv?.id)
        .onChange(of: scenePhase) { _, phase in
            if phase != .active {
                commitPendingDelete()
            }
        }
        .onDisappear {
            commitPendingDelete()
        }
    }

    private func scheduleDelete(_ conv: Conversation) {
        commitPendingDelete()
        openRowID = nil
        withAnimation(.snappy(duration: 0.24)) {
            pendingDeleteConv = conv
        }
        let targetID = conv.id
        pendingDeleteTask = Task { @MainActor in
            try? await Task.sleep(nanoseconds: 3_500_000_000)
            guard !Task.isCancelled else { return }
            if pendingDeleteConv?.id == targetID {
                withAnimation(.snappy(duration: 0.2)) {
                    pendingDeleteConv = nil
                }
                pendingDeleteTask = nil
                store.delete(targetID)
            }
        }
    }

    private func undoDelete() {
        pendingDeleteTask?.cancel()
        pendingDeleteTask = nil
        withAnimation(.snappy(duration: 0.24)) {
            pendingDeleteConv = nil
        }
    }

    private func commitPendingDelete() {
        pendingDeleteTask?.cancel()
        pendingDeleteTask = nil
        if let prev = pendingDeleteConv {
            pendingDeleteConv = nil
            store.delete(prev.id)
        }
    }

    private var drawerSubtitle: String {
        guard !settings.model.isEmpty else { return "设置与模型" }
        return ModelNameFormatter.displayName(for: settings.model, fallbackLabel: settings.label(settings.model))
    }

    private func quickLaunchTile(icon: String, title: String, badge: String?, action: @escaping () -> Void) -> some View {
        Button {
            Haptics.tap()
            action()
        } label: {
            VStack(spacing: 5) {
                ZStack(alignment: .topTrailing) {
                    Image(systemName: icon)
                        .font(.system(size: 14.5, weight: .medium))
                        .foregroundStyle(Theme.accent)
                        .frame(width: 24, height: 20)
                    if let badge {
                        Text(badge)
                            .font(.system(size: 9.5, weight: .bold, design: .rounded))
                            .foregroundStyle(Theme.onAccent)
                            .padding(.horizontal, 4)
                            .padding(.vertical, 1)
                            .background(Theme.accent, in: Capsule())
                            .offset(x: 11, y: -5)
                    }
                }
                Text(title)
                    .font(.system(size: 11.5, weight: .medium))
                    .foregroundStyle(Theme.ink)
                    .lineLimit(1)
            }
            .frame(maxWidth: .infinity)
            .padding(.vertical, 9)
            .liquidGlassCard(cornerRadius: 14)
            .contentShape(RoundedRectangle(cornerRadius: 14, style: .continuous))
        }
        .buttonStyle(PressableStyle(scale: 0.97))
    }

    private func drawerRow(_ c: Conversation) -> some View {
        let selected = c.id == store.currentID
        let proj = store.project(for: c.projectID)
        return Button {
            Haptics.selection()
            onSelect(c.id)
        } label: {
            HStack(spacing: 8) {
                if c.running {
                    Circle()
                        .fill(Theme.accent)
                        .frame(width: 6, height: 6)
                        .shimmer(true)
                }
                Text(c.title)
                    .font(.system(size: 14.5, weight: selected ? .semibold : .regular))
                    .foregroundStyle(Theme.ink)
                    .lineLimit(1)
                Spacer(minLength: 4)
                if let proj {
                    Image(systemName: proj.safeIcon)
                        .font(.system(size: 10))
                        .foregroundStyle(Theme.tertiaryInk)
                }
                if c.pinned {
                    Image(systemName: "pin.fill")
                        .font(.system(size: 10))
                        .foregroundStyle(Theme.tertiaryInk)
                }
            }
            .padding(.horizontal, 12)
            .padding(.vertical, 10.5)
            .frame(maxWidth: .infinity, alignment: .leading)
            .background(
                selected ? Theme.sidebarActive : Theme.sidebar,
                in: RoundedRectangle(cornerRadius: 11, style: .continuous)
            )
            .contentShape(RoundedRectangle(cornerRadius: 11, style: .continuous))
        }
        .buttonStyle(.plain)
        .contextMenu {
            Button {
                Haptics.selection()
                store.togglePin(c.id)
            } label: {
                Label(c.pinned ? "取消置顶" : "置顶", systemImage: c.pinned ? "pin.slash" : "pin")
            }
            Button {
                renameDraft = c.title
                renamingConv = c
            } label: {
                Label("重命名", systemImage: "pencil")
            }
            if !store.projects.isEmpty || c.projectID != nil {
                Menu {
                    if c.projectID != nil {
                        Button {
                            store.moveConversation(c.id, toProject: nil, config: settings.config)
                        } label: {
                            Label("移出项目", systemImage: "folder.badge.minus")
                        }
                        if !store.projects.isEmpty {
                            Divider()
                        }
                    }
                    ForEach(store.projects) { p in
                        Button {
                            store.moveConversation(c.id, toProject: p.id, config: settings.config)
                        } label: {
                            if c.projectID == p.id {
                                Label(p.name, systemImage: "checkmark")
                            } else {
                                Label(p.name, systemImage: p.safeIcon)
                            }
                        }
                    }
                } label: {
                    Label("移入项目", systemImage: "folder")
                }
            }
            Divider()
            Button(role: .destructive) {
                scheduleDelete(c)
            } label: {
                Label("删除", systemImage: "trash")
            }
        }
    }

    // MARK: - 跨对话全文检索视图

    private var fullTextSearchView: some View {
        ScrollView {
            LazyVStack(alignment: .leading, spacing: 8) {
                if isSearching && searchResults.isEmpty {
                    HStack(spacing: 8) {
                        ProgressView()
                            .controlSize(.small)
                            .tint(Theme.accent)
                        Text("正在检索全部历史消息…")
                            .font(.system(size: 13))
                            .foregroundStyle(Theme.tertiaryInk)
                    }
                    .frame(maxWidth: .infinity)
                    .padding(.top, 28)
                } else if !searchResults.isEmpty {
                    ForEach(searchResults) { res in
                        VStack(alignment: .leading, spacing: 6) {
                            Button {
                                Haptics.selection()
                                onSelect(res.convID)
                            } label: {
                                HStack(spacing: 6) {
                                    if res.pinned {
                                        Image(systemName: "pin.fill")
                                            .font(.system(size: 10))
                                            .foregroundStyle(Theme.tertiaryInk)
                                    }
                                    Text(res.title)
                                        .font(.system(size: 14.5, weight: .semibold))
                                        .foregroundStyle(Theme.ink)
                                        .lineLimit(1)
                                    Spacer()
                                    if isSearching {
                                        ProgressView().controlSize(.mini).tint(Theme.tertiaryInk)
                                    }
                                }
                                .contentShape(Rectangle())
                            }
                            .buttonStyle(.plain)

                            if res.hits.isEmpty {
                                Text("标题命中")
                                    .font(.system(size: 12))
                                    .foregroundStyle(Theme.tertiaryInk)
                            } else {
                                ForEach(res.hits) { hit in
                                    Button {
                                        Haptics.selection()
                                        if let onSelectMessage {
                                            onSelectMessage(res.convID, hit.messageID)
                                        } else {
                                            onSelect(res.convID)
                                        }
                                    } label: {
                                        HStack(alignment: .top, spacing: 6) {
                                            Text(hit.roleLabel)
                                                .font(.system(size: 10.5, weight: .semibold))
                                                .foregroundStyle(Theme.accent)
                                                .padding(.horizontal, 5)
                                                .padding(.vertical, 1.5)
                                                .background(Theme.accentSoft, in: Capsule())
                                            Text(hit.snippet)
                                                .font(.system(size: 12.5))
                                                .foregroundStyle(Theme.secondaryInk)
                                                .lineLimit(2)
                                                .multilineTextAlignment(.leading)
                                                .frame(maxWidth: .infinity, alignment: .leading)
                                        }
                                        .padding(.vertical, 3)
                                        .contentShape(Rectangle())
                                    }
                                    .buttonStyle(.plain)
                                }
                            }
                        }
                        .padding(11)
                        .background(Theme.surface, in: RoundedRectangle(cornerRadius: 13, style: .continuous))
                        .overlay {
                            RoundedRectangle(cornerRadius: 13, style: .continuous)
                                .strokeBorder(Theme.hairline, lineWidth: 0.7)
                        }
                    }
                } else if !filtered.isEmpty {
                    ForEach(filtered) { c in
                        drawerRow(c)
                    }
                } else {
                    Text("没有找到相关对话或消息")
                        .font(.subheadline)
                        .foregroundStyle(Theme.tertiaryInk)
                        .frame(maxWidth: .infinity)
                        .padding(.top, 36)
                }
            }
            .padding(.horizontal, 12)
            .padding(.vertical, 8)
        }
        .clipped()
        .scrollDismissesKeyboard(.interactively)
    }

    private func scheduleSearch(for raw: String) {
        searchTask?.cancel()
        let q = raw.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !q.isEmpty else {
            searchResults = []
            isSearching = false
            return
        }
        isSearching = true
        searchTask = Task { @MainActor in
            try? await Task.sleep(nanoseconds: 260_000_000)
            guard !Task.isCancelled else { return }
            do {
                let res = try await BackendAPI.searchConversations(query: q, limit: 20, config: settings.config)
                guard !Task.isCancelled else { return }
                searchResults = res
            } catch {
                guard !Task.isCancelled else { return }
                searchResults = []
            }
            isSearching = false
        }
    }
}
