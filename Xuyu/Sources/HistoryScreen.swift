import SwiftUI

/// Claude 风格的左侧滑出抽屉：顶部搜索 + 按时间分组的历史对话列表 + 底部固定设置入口。
struct HistoryDrawer: View {
    @EnvironmentObject private var store: ChatStore
    @EnvironmentObject private var settings: SettingsStore

    let onSelect: (String) -> Void
    let onNewChat: () -> Void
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
            // 抽屉顶栏：品牌字标 + 新建对话
            HStack(spacing: 10) {
                Mascot(size: 22)
                Text("絮语")
                    .font(.system(size: 21, weight: .medium, design: .serif))
                    .foregroundStyle(Theme.ink)
                Spacer()
                Button {
                    Haptics.tap()
                    onNewChat()
                } label: {
                    Image(systemName: "square.and.pencil")
                        .font(.system(size: 17, weight: .regular))
                        .foregroundStyle(Theme.ink)
                        .frame(width: 36, height: 36)
                        .contentShape(Circle())
                }
                .buttonStyle(PressableStyle(scale: 0.9))
                .accessibilityLabel("新建对话")
            }
            .padding(.horizontal, 16)
            .padding(.top, 12)
            .padding(.bottom, 10)

            // 搜索框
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
            .padding(.horizontal, 12)
            .padding(.vertical, 9)
            .background(Theme.surfaceSubtle, in: RoundedRectangle(cornerRadius: 12, style: .continuous))
            .padding(.horizontal, 14)
            .padding(.bottom, 10)

            // 历史对话列表
            ScrollView {
                if store.conversations.isEmpty {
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
                    .padding(.top, 64)
                    .padding(.horizontal, 24)
                } else if sections.isEmpty {
                    Text("没有找到相关对话")
                        .font(.subheadline)
                        .foregroundStyle(Theme.tertiaryInk)
                        .frame(maxWidth: .infinity)
                        .padding(.top, 48)
                } else {
                    LazyVStack(alignment: .leading, spacing: 16) {
                        ForEach(sections, id: \.0) { title, items in
                            VStack(alignment: .leading, spacing: 2) {
                                Text(title)
                                    .font(.system(size: 12, weight: .semibold))
                                    .foregroundStyle(Theme.tertiaryInk)
                                    .padding(.horizontal, 12)
                                    .padding(.bottom, 4)

                                ForEach(items) { c in
                                    drawerRow(c)
                                }
                            }
                        }
                    }
                    .padding(.horizontal, 8)
                    .padding(.vertical, 4)
                }
            }
            .scrollDismissesKeyboard(.interactively)
            .refreshable { await store.refreshList() }

            // 底部固定设置入口
            Rectangle()
                .fill(Theme.hairline)
                .frame(height: 0.7)

            Button {
                Haptics.tap()
                onOpenSettings()
            } label: {
                HStack(spacing: 12) {
                    ZStack {
                        Circle()
                            .fill(Theme.accentSoft)
                            .frame(width: 34, height: 34)
                        Image(systemName: "slider.horizontal.3")
                            .font(.system(size: 14, weight: .medium))
                            .foregroundStyle(Theme.accent)
                    }
                    VStack(alignment: .leading, spacing: 2) {
                        Text("设置与模型")
                            .font(.system(size: 15, weight: .medium))
                            .foregroundStyle(Theme.ink)
                        Text(settings.model.isEmpty ? "点击填写访问密码" : settings.label(settings.model))
                            .font(.system(size: 12))
                            .foregroundStyle(Theme.secondaryInk)
                            .lineLimit(1)
                    }
                    Spacer()
                    Image(systemName: "chevron.right")
                        .font(.system(size: 12, weight: .semibold))
                        .foregroundStyle(Theme.tertiaryInk)
                }
                .padding(.horizontal, 16)
                .padding(.vertical, 12)
                .contentShape(Rectangle())
            }
            .buttonStyle(PressableStyle(scale: 0.98))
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

    private func previewText(_ c: Conversation) -> String {
        let last = c.messages.last(where: { !$0.content.isEmpty })?.content ?? c.preview
        var t = last.hiddenStripped
        for mark in ["```", "**", "`", "#"] { t = t.replacingOccurrences(of: mark, with: "") }
        t = t.replacingOccurrences(of: #"(?m)^\s*[-*+]\s+"#, with: "", options: .regularExpression)
        return t.split(whereSeparator: \.isNewline).map { $0.trimmingCharacters(in: .whitespaces) }
            .filter { !$0.isEmpty }.joined(separator: " ")
    }

    private func drawerRow(_ c: Conversation) -> some View {
        let selected = c.id == store.currentID
        return Button {
            Haptics.tap()
            onSelect(c.id)
        } label: {
            VStack(alignment: .leading, spacing: 3) {
                HStack(spacing: 6) {
                    if c.running {
                        Circle()
                            .fill(Theme.accent)
                            .frame(width: 6, height: 6)
                    }
                    Text(c.title)
                        .font(.system(size: 14.5, weight: selected ? .semibold : .regular))
                        .foregroundStyle(Theme.ink)
                        .lineLimit(1)
                    Spacer(minLength: 4)
                }
                if c.running {
                    Text("正在回复…")
                        .font(.system(size: 12))
                        .foregroundStyle(Theme.accent)
                        .lineLimit(1)
                } else {
                    let p = previewText(c)
                    if !p.isEmpty {
                        Text(p)
                            .font(.system(size: 12.5))
                            .foregroundStyle(Theme.secondaryInk)
                            .lineLimit(1)
                    }
                }
            }
            .padding(.horizontal, 12)
            .padding(.vertical, 9)
            .frame(maxWidth: .infinity, alignment: .leading)
            .background(
                selected ? Theme.sidebarActive : Color.clear,
                in: RoundedRectangle(cornerRadius: 10, style: .continuous)
            )
            .contentShape(RoundedRectangle(cornerRadius: 10, style: .continuous))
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
