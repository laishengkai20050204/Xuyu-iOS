import SwiftUI

/// Claude 风格 + 原生 List 的左侧滑出抽屉：
/// 原生高频复用滚动、左滑删除/重命名、液态玻璃悬浮搜索与设置胶囊。
struct HistoryDrawer: View {
    @Environment(ChatStore.self) private var store
    @Environment(SettingsStore.self) private var settings

    let onSelect: (String) -> Void
    let onNewChat: () -> Void
    let onOpenAccountArtifacts: () -> Void
    let onOpenSettings: () -> Void

    @State private var query = ""
    @State private var renamingConv: Conversation?
    @State private var renameDraft = ""

    private var filtered: [Conversation] {
        let q = query.trimmingCharacters(in: .whitespaces)
        guard !q.isEmpty else { return store.sorted }
        return store.sorted.filter { c in
            c.title.localizedCaseInsensitiveContains(q) ||
            c.preview.localizedCaseInsensitiveContains(q) ||
            c.messages.contains { $0.content.localizedCaseInsensitiveContains(q) }
        }
    }

    private var sections: [(String, [Conversation])] {
        let cal = Calendar.current
        var today: [Conversation] = [], week: [Conversation] = [], older: [Conversation] = []
        for c in filtered {
            if cal.isDateInToday(c.updatedAt) { today.append(c) }
            else if let d = cal.dateComponents([.day], from: c.updatedAt, to: Date()).day, d < 7 { week.append(c) }
            else { older.append(c) }
        }
        return [("今天", today), ("最近 7 天", week), ("更早", older)].filter { !$0.1.isEmpty }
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

            // 常驻账号工件工作台入口（单行极简液态玻璃入口）
            Button {
                Haptics.tap()
                onOpenAccountArtifacts()
            } label: {
                HStack(spacing: 10) {
                    Image(systemName: "square.stack.3d.up.fill")
                        .font(.system(size: 14, weight: .medium))
                        .foregroundStyle(Theme.accent)
                    Text("我的工件")
                        .font(.system(size: 14.5, weight: .medium))
                        .foregroundStyle(Theme.ink)
                    Spacer()
                    if !store.accountArtifacts.isEmpty {
                        Text("\(store.accountArtifacts.count)")
                            .font(.system(size: 12, weight: .semibold, design: .rounded))
                            .foregroundStyle(Theme.accent)
                            .padding(.horizontal, 7)
                            .padding(.vertical, 2)
                            .background(Theme.accentSoft, in: Capsule())
                    }
                    Image(systemName: "chevron.right")
                        .font(.system(size: 11, weight: .semibold))
                        .foregroundStyle(Theme.tertiaryInk)
                }
                .padding(.horizontal, 14)
                .padding(.vertical, 10)
                .liquidGlassCard(cornerRadius: 15)
                .contentShape(RoundedRectangle(cornerRadius: 15, style: .continuous))
            }
            .buttonStyle(PressableStyle(scale: 0.98))
            .padding(.horizontal, 14)
            .padding(.bottom, 6)

            // 原生 List 历史对话列表
            if store.conversations.isEmpty {
                Spacer()
                VStack(spacing: 10) {
                    Image(systemName: "bubble.left.and.bubble.right")
                        .font(.system(size: 28))
                        .foregroundStyle(Theme.tertiaryInk)
                    Text("还没有对话")
                        .font(.subheadline.weight(.medium))
                        .foregroundStyle(Theme.secondaryInk)
                    Text("发出第一条消息后，对话会出现在这里。")
                        .font(.caption)
                        .foregroundStyle(Theme.tertiaryInk)
                        .multilineTextAlignment(.center)
                }
                .frame(maxWidth: .infinity)
                .padding(.horizontal, 24)
                Spacer()
            } else if sections.isEmpty {
                Spacer()
                Text("没有找到相关对话")
                    .font(.subheadline)
                    .foregroundStyle(Theme.tertiaryInk)
                Spacer()
            } else {
                List {
                    ForEach(sections, id: \.0) { title, items in
                        Section {
                            ForEach(items) { c in
                                drawerRow(c)
                                    .listRowInsets(EdgeInsets(top: 2, leading: 10, bottom: 2, trailing: 10))
                                    .listRowBackground(Color.clear)
                                    .listRowSeparator(.hidden)
                                    .swipeActions(edge: .trailing, allowsFullSwipe: true) {
                                        Button(role: .destructive) {
                                            Haptics.tap()
                                            store.delete(c.id)
                                        } label: {
                                            Label("删除", systemImage: "trash")
                                        }
                                        Button {
                                            Haptics.tap()
                                            renameDraft = c.title
                                            renamingConv = c
                                        } label: {
                                            Label("重命名", systemImage: "pencil")
                                        }
                                        .tint(Theme.accent)
                                    }
                            }
                        } header: {
                            Text(title)
                                .font(.system(size: 12, weight: .semibold))
                                .foregroundStyle(Theme.tertiaryInk)
                                .textCase(nil)
                                .padding(.leading, 4)
                                .padding(.top, 4)
                        }
                        .listSectionSeparator(.hidden)
                    }
                }
                .listStyle(.plain)
                .scrollContentBackground(.hidden)
                .softScrollEdge([.top, .bottom])
                .scrollDismissesKeyboard(.interactively)
                .refreshable {
                    await store.refreshList()
                    await store.refreshAccountArtifacts()
                }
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
    }

    private var drawerSubtitle: String {
        let modelText = settings.model.isEmpty ? "设置与模型" : settings.label(settings.model)
        if let u = settings.currentUser {
            return "\(u.isFullTools ? "完整权限" : "安全模式") · \(modelText)"
        }
        return modelText
    }

    private func drawerRow(_ c: Conversation) -> some View {
        let selected = c.id == store.currentID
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
            }
            .padding(.horizontal, 12)
            .padding(.vertical, 10)
            .frame(maxWidth: .infinity, alignment: .leading)
            .background(
                selected ? Theme.sidebarActive : Color.clear,
                in: RoundedRectangle(cornerRadius: 11, style: .continuous)
            )
            .contentShape(RoundedRectangle(cornerRadius: 11, style: .continuous))
        }
        .buttonStyle(.plain)
        .contextMenu {
            Button {
                renameDraft = c.title
                renamingConv = c
            } label: { Label("重命名", systemImage: "pencil") }
            Button(role: .destructive) {
                store.delete(c.id)
            } label: { Label("删除", systemImage: "trash") }
        }
    }
}
