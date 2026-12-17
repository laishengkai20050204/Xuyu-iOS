import SwiftUI

struct HistoryScreen: View {
    @EnvironmentObject private var store: ChatStore
    @Binding var tab: AppTab
    @State private var query = ""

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
        NavigationStack {
            Group {
                if store.conversations.isEmpty {
                    ContentUnavailableView("还没有对话", systemImage: "bubble.left.and.bubble.right",
                                           description: Text("发出第一条消息后，对话会出现在这里。"))
                } else {
                    List {
                        ForEach(sections, id: \.0) { title, items in
                            Section(title) {
                                ForEach(items) { c in
                                    Button {
                                        Haptics.tap()
                                        store.select(c.id)
                                        tab = .chat
                                    } label: {
                                        row(c)
                                    }
                                    .buttonStyle(.plain)
                                    .listRowBackground(c.id == store.currentID ? Theme.userBubble.opacity(0.6) : Theme.assistantCard.opacity(0.5))
                                    .swipeActions {
                                        Button(role: .destructive) { store.delete(c.id) } label: {
                                            Label("删除", systemImage: "trash")
                                        }
                                    }
                                }
                            }
                        }
                    }
                    .scrollContentBackground(.hidden)
                }
            }
            .refreshable { await store.refreshList() }
            .task { await store.refreshList() }
            .background(AmbientBackground())
            .navigationTitle("历史对话")
            .searchable(text: $query, prompt: "搜索标题或内容")
        }
    }

    private func previewText(_ c: Conversation) -> String {
        let last = c.messages.last(where: { !$0.content.isEmpty })?.content ?? c.preview
        // 列表里只看大意：去掉 Markdown 符号，换行变空格
        var t = last.hiddenStripped
        for mark in ["```", "**", "`", "#"] { t = t.replacingOccurrences(of: mark, with: "") }
        t = t.replacingOccurrences(of: #"(?m)^\s*[-*+]\s+"#, with: "", options: .regularExpression)
        return t.split(whereSeparator: \.isNewline).map { $0.trimmingCharacters(in: .whitespaces) }
            .filter { !$0.isEmpty }.joined(separator: " ")
    }

    private func row(_ c: Conversation) -> some View {
        VStack(alignment: .leading, spacing: 4) {
            HStack {
                if c.running {
                    Circle()
                        .fill(Theme.accent)
                        .frame(width: 7, height: 7)
                }
                Text(c.title).font(.body.weight(.medium)).lineLimit(1)
                Spacer()
                Text(c.updatedAt, format: .dateTime.month().day().hour().minute())
                    .font(.caption).foregroundStyle(.secondary)
            }
            if c.running {
                Text("正在回复…")
                    .font(.subheadline).foregroundStyle(Theme.accent).lineLimit(1)
            } else if !previewText(c).isEmpty {
                Text(previewText(c))
                    .font(.subheadline).foregroundStyle(.secondary).lineLimit(2)
            }
        }
        .padding(.vertical, 4)
        .contentShape(Rectangle())
    }
}
