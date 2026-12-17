import SwiftUI

struct MessageRow: View {
    @EnvironmentObject private var store: ChatStore

    let message: ChatMessage
    let isLast: Bool

    var body: some View {
        if message.role == .user {
            HStack {
                Spacer(minLength: 48)
                Text(message.content)
                    .font(.body)
                    .textSelection(.enabled)
                    .padding(.horizontal, 16)
                    .padding(.vertical, 11)
                    .background {
                        RoundedRectangle(cornerRadius: 24, style: .continuous)
                            .fill(Theme.userBubble)
                            .overlay {
                                RoundedRectangle(cornerRadius: 24, style: .continuous)
                                    .strokeBorder(Theme.accent.opacity(0.14), lineWidth: 0.6)
                            }
                    }
                    .contextMenu { copyButton(message.content) }
            }
        } else {
            VStack(alignment: .leading, spacing: 6) {
                AssistantCard(message: message, stopping: store.stopping.contains(message.id))
                    .contextMenu { copyButton(copyText) }
                if isLast && !message.isActive && !copyText.isEmpty {
                    MessageActions(text: copyText)
                        .padding(.leading, 8)
                        .transition(.opacity.combined(with: .move(edge: .top)))
                }
            }
            .animation(.spring(response: 0.4, dampingFraction: 0.85), value: message.isActive)
        }
    }

    private var copyText: String {
        let c = message.content.hiddenStripped
        return c.isEmpty ? Timeline(events: message.events).allText.hiddenStripped : c
    }

    private func copyButton(_ text: String) -> some View {
        Button {
            UIPasteboard.general.string = text.hiddenStripped
        } label: { Label("复制", systemImage: "doc.on.doc") }
    }
}

/// 最后一条回复下面的复制按钮。
struct MessageActions: View {
    let text: String
    @State private var copied = false

    var body: some View {
        Button {
            UIPasteboard.general.string = text
            Haptics.soft()
            copied = true
            Task {
                try? await Task.sleep(nanoseconds: 1_400_000_000)
                copied = false
            }
        } label: {
            Image(systemName: copied ? "checkmark" : "doc.on.doc")
                .contentTransition(.symbolEffect(.replace))
                .frame(width: 34, height: 30)
                .contentShape(Rectangle())
        }
        .accessibilityLabel("复制")
        .font(.system(size: 14, weight: .medium))
        .foregroundStyle(.secondary)
        .buttonStyle(PressableStyle(scale: 0.85))
    }
}

/// 一条回复：按发生顺序显示思考、工具步骤和文字。
struct AssistantCard: View {
    let message: ChatMessage
    var stopping: Bool = false

    private var shape: RoundedRectangle { RoundedRectangle(cornerRadius: 26, style: .continuous) }

    private var noteText: String? {
        if stopping { return "正在停止…" }
        if message.status == "queued" { return "排队中，等上一条回复完成" }
        return nil
    }

    var body: some View {
        let t = Timeline(events: message.events)
        let active = message.isActive
        let running = message.status == "running"
        let content = message.content.hiddenStripped
        let shown = t.allText.hiddenStripped.squashed
        let showContent = !content.isEmpty && !(shown.contains(content.squashed))

        VStack(alignment: .leading, spacing: 12) {
            ForEach(t.items) { item in
                let last = item.id == t.items.last?.id
                switch item {
                case .text(_, let s):
                    MarkdownText(text: s.hiddenStripped)
                case .thinking(_, let s):
                    ReasoningView(text: s.trimmingCharacters(in: .whitespacesAndNewlines),
                                  thinking: running && last)
                case .steps(let id, let list):
                    StepsGroup(steps: list, running: running && last, startExpanded: Demo.isOn)
                        .id(id)
                }
            }

            if showContent {
                MarkdownText(text: content)
                    .transition(.opacity)
            }

            if active && t.items.isEmpty && content.isEmpty {
                TypingDots()
                    .padding(.vertical, 6)
                    .transition(.opacity)
            }

            if active, let note = noteText {
                Label(note, systemImage: message.status == "queued" ? "hourglass" : "stop.circle")
                    .font(.footnote)
                    .foregroundStyle(.secondary)
                    .shimmer(true)
            }

            if let err = message.errorText {
                Label(err, systemImage: "exclamationmark.triangle.fill")
                    .font(.callout)
                    .foregroundStyle(.red)
                    .textSelection(.enabled)
            } else if message.status == "stopped" {
                Label("已停止", systemImage: "stop.circle")
                    .font(.footnote)
                    .foregroundStyle(.secondary)
            }

            if !active, let meta = t.meta?.replacingOccurrences(of: "`", with: ""), !meta.isEmpty {
                Text(meta)
                    .font(.caption2)
                    .foregroundStyle(.tertiary)
                    .lineLimit(2)
            }
        }
        .animation(.easeOut(duration: 0.25), value: t.items.count)
        .padding(.horizontal, 18)
        .padding(.vertical, 15)
        .frame(maxWidth: .infinity, alignment: .leading)
        .background(Theme.assistantCard, in: shape)
        .overlay {
            if running {
                StreamingGlow(shape: shape)
                    .transition(.opacity)
            }
        }
        .animation(.easeInOut(duration: 0.5), value: running)
    }
}

// MARK: - 工具步骤

enum ToolStyle {
    static func icon(_ name: String) -> String {
        let n = name.lowercased()
        if n.hasPrefix("mcp__xuyu") { return "list.bullet.rectangle" }
        switch n {
        case "bash", "bashoutput", "killshell", "shell": return "terminal"
        case "read", "notebookread": return "doc.text"
        case "write", "edit", "multiedit", "notebookedit": return "pencil"
        case "websearch": return "globe"
        case "webfetch": return "link"
        case "grep", "glob", "toolsearch": return "magnifyingglass"
        case "todowrite": return "checklist"
        case "task", "agent": return "person.2"
        default: return "wrench.and.screwdriver"
        }
    }

    /// 步骤名称：常见工具换成中文，MCP 工具去掉前缀。
    static func label(_ name: String) -> String {
        switch name.lowercased() {
        case "bash": return "终端"
        case "read": return "读文件"
        case "write": return "写文件"
        case "edit", "multiedit": return "改文件"
        case "websearch": return "搜索网页"
        case "webfetch": return "打开网页"
        case "grep", "glob": return "查找"
        case "todowrite": return "待办清单"
        case "task", "agent": return "子任务"
        case "toolsearch": return "找工具"
        case "mcp__xuyu__list_tasks": return "查看任务"
        case "mcp__xuyu__task_detail": return "任务详情"
        default:
            if name.hasPrefix("mcp__") {
                return name.components(separatedBy: "__").last ?? name
            }
            return name
        }
    }
}

/// 一组连续的工具步骤。收起时只显示一行：正在做什么，或一共用了几个工具。
struct StepsGroup: View {
    let steps: [ToolStep]
    let running: Bool
    @State private var expanded: Bool

    init(steps: [ToolStep], running: Bool, startExpanded: Bool = false) {
        self.steps = steps
        self.running = running
        _expanded = State(initialValue: startExpanded)
    }

    private var current: ToolStep? { running ? steps.last(where: { !$0.done }) ?? steps.last : nil }

    private var title: String {
        if let c = current {
            let d = c.detail.isEmpty ? "" : " · " + c.detail
            return ToolStyle.label(c.name) + d
        }
        let failed = steps.filter(\.failed).count
        return "用了 \(steps.count) 个工具" + (failed > 0 ? "，\(failed) 个出错" : "")
    }

    var body: some View {
        VStack(alignment: .leading, spacing: 4) {
            Button {
                Haptics.tap()
                withAnimation(.spring(response: 0.35, dampingFraction: 0.85)) { expanded.toggle() }
            } label: {
                HStack(spacing: 8) {
                    Image(systemName: current.map { ToolStyle.icon($0.name) } ?? "square.stack.3d.up")
                        .font(.system(size: 13, weight: .medium))
                        .frame(width: 18)
                        .symbolEffect(.pulse, isActive: running)
                        .contentTransition(.symbolEffect(.replace))
                    Text(title)
                        .lineLimit(1)
                        .truncationMode(.middle)
                        .shimmer(running)
                        .contentTransition(.opacity)
                    Spacer(minLength: 4)
                    Image(systemName: "chevron.right")
                        .font(.system(size: 11, weight: .semibold))
                        .rotationEffect(.degrees(expanded ? 90 : 0))
                }
                .font(.footnote.weight(.medium))
                .foregroundStyle(.secondary)
                .padding(.horizontal, 12)
                .padding(.vertical, 9)
                .background(Color.primary.opacity(0.045), in: RoundedRectangle(cornerRadius: 14, style: .continuous))
                .contentShape(Rectangle())
            }
            .buttonStyle(.plain)
            .animation(.smooth, value: title)

            if expanded {
                VStack(alignment: .leading, spacing: 2) {
                    ForEach(steps) { step in
                        StepRow(step: step, running: running && !step.done)
                    }
                }
                .padding(.leading, 6)
                .transition(.opacity.combined(with: .move(edge: .top)))
            }
        }
    }
}

struct StepRow: View {
    let step: ToolStep
    let running: Bool
    @State private var open = false

    var body: some View {
        VStack(alignment: .leading, spacing: 6) {
            Button {
                withAnimation(.spring(response: 0.3, dampingFraction: 0.85)) { open.toggle() }
            } label: {
                HStack(alignment: .firstTextBaseline, spacing: 8) {
                    Image(systemName: ToolStyle.icon(step.name))
                        .font(.system(size: 12, weight: .medium))
                        .frame(width: 18)
                        .foregroundStyle(step.failed ? Color.red : Color.secondary)
                    VStack(alignment: .leading, spacing: 1) {
                        Text(ToolStyle.label(step.name) + (step.sub ? "（子任务）" : ""))
                            .font(.footnote.weight(.medium))
                            .foregroundStyle(.primary)
                        if !step.detail.isEmpty {
                            Text(step.detail)
                                .font(.system(.caption, design: .monospaced))
                                .foregroundStyle(.secondary)
                                .lineLimit(open ? nil : 1)
                                .truncationMode(.middle)
                        }
                    }
                    Spacer(minLength: 4)
                    if running {
                        ProgressView().controlSize(.mini)
                    } else if step.failed {
                        Image(systemName: "xmark.circle.fill").font(.caption).foregroundStyle(.red)
                    } else if step.done {
                        Image(systemName: "checkmark").font(.caption2.weight(.bold)).foregroundStyle(.tertiary)
                    }
                }
                .padding(.vertical, 6)
                .contentShape(Rectangle())
            }
            .buttonStyle(.plain)

            if open {
                VStack(alignment: .leading, spacing: 6) {
                    if !step.input.isEmpty && step.input != step.detail {
                        detailBox(step.input, color: .secondary)
                    }
                    if let r = step.result, !r.isEmpty {
                        detailBox(r, color: step.failed ? .red : .secondary)
                    }
                }
                .padding(.leading, 26)
                .transition(.opacity)
            }
        }
    }

    private func detailBox(_ s: String, color: Color) -> some View {
        Text(s.count > 1500 ? String(s.prefix(1500)) + "…" : s)
            .font(.system(.caption2, design: .monospaced))
            .foregroundStyle(color)
            .textSelection(.enabled)
            .frame(maxWidth: .infinity, alignment: .leading)
            .padding(8)
            .background(Theme.codeBlock, in: RoundedRectangle(cornerRadius: 10, style: .continuous))
    }
}

/// 思考过程：可以展开收起，思考中时文字上有一道光扫过。
struct ReasoningView: View {
    let text: String
    let thinking: Bool
    @State private var expanded = false

    var body: some View {
        VStack(alignment: .leading, spacing: 6) {
            Button {
                Haptics.tap()
                withAnimation(.spring(response: 0.35, dampingFraction: 0.85)) { expanded.toggle() }
            } label: {
                HStack(spacing: 6) {
                    Image(systemName: "sparkles")
                        .symbolEffect(.pulse, isActive: thinking)
                    Text(thinking ? "思考中" : "思考过程")
                        .shimmer(thinking)
                    Image(systemName: "chevron.right")
                        .font(.system(size: 11, weight: .semibold))
                        .rotationEffect(.degrees(expanded ? 90 : 0))
                }
                .font(.footnote.weight(.medium))
                .foregroundStyle(.secondary)
                .contentShape(Rectangle())
            }
            .buttonStyle(.plain)

            if expanded {
                Text(text)
                    .font(.footnote)
                    .foregroundStyle(.secondary)
                    .lineSpacing(2)
                    .frame(maxWidth: .infinity, alignment: .leading)
                    .padding(.leading, 10)
                    .overlay(alignment: .leading) {
                        Capsule().fill(Color.secondary.opacity(0.3)).frame(width: 2)
                    }
                    .transition(.opacity.combined(with: .move(edge: .top)))
            }
        }
    }
}

/// 等第一个字时的三个跳动小点
struct TypingDots: View {
    var body: some View {
        TimelineView(.animation(minimumInterval: 1.0 / 30.0)) { ctx in
            let t = ctx.date.timeIntervalSinceReferenceDate
            HStack(spacing: 5) {
                ForEach(0..<3, id: \.self) { i in
                    let v = (sin(t * 6.0 - Double(i) * 0.8) + 1.0) / 2.0
                    Circle()
                        .fill(Theme.accent.opacity(0.3 + 0.7 * v))
                        .frame(width: 7, height: 7)
                        .offset(y: CGFloat(-4.0 * v))
                }
            }
        }
        .accessibilityLabel("正在回复")
    }
}

// MARK: - 简单的 Markdown：代码块单独排版，其余用系统的行内 Markdown

struct MarkdownText: View {
    let text: String

    private enum Block: Identifiable {
        case text(Int, String)
        case code(Int, String, String)
        var id: Int {
            switch self {
            case .text(let i, _), .code(let i, _, _): return i
            }
        }
    }

    private var blocks: [Block] {
        var out: [Block] = []
        var buf: [String] = []
        var code: [String] = []
        var lang = ""
        var inCode = false
        func flushText() {
            let s = buf.joined(separator: "\n").trimmingCharacters(in: .newlines)
            if !s.isEmpty { out.append(.text(out.count, s)) }
            buf = []
        }
        for line in text.components(separatedBy: "\n") {
            let t = line.trimmingCharacters(in: .whitespaces)
            if t.hasPrefix("```") {
                if inCode {
                    out.append(.code(out.count, lang, code.joined(separator: "\n")))
                    code = []
                    inCode = false
                } else {
                    flushText()
                    lang = String(t.dropFirst(3)).trimmingCharacters(in: .whitespaces)
                    inCode = true
                }
                continue
            }
            if inCode { code.append(line) } else { buf.append(line) }
        }
        if inCode { out.append(.code(out.count, lang, code.joined(separator: "\n"))) }
        flushText()
        return out
    }

    var body: some View {
        VStack(alignment: .leading, spacing: 10) {
            ForEach(blocks) { block in
                switch block {
                case .text(_, let s):
                    Text(Self.attributed(s))
                        .font(.body)
                        .lineSpacing(3)
                        .textSelection(.enabled)
                        .frame(maxWidth: .infinity, alignment: .leading)
                case .code(_, let lang, let code):
                    CodeBlock(language: lang, code: code)
                }
            }
        }
    }

    /// 把标题、列表符号换成好看的样子，再交给系统解析粗体、斜体、行内代码和链接。
    static func attributed(_ s: String) -> AttributedString {
        let lines = s.components(separatedBy: "\n").map { raw -> String in
            let line = raw
            let trimmed = line.trimmingCharacters(in: .whitespaces)
            if let r = trimmed.range(of: #"^#{1,6}\s+"#, options: .regularExpression) {
                return "**" + trimmed[r.upperBound...] + "**"
            }
            if let r = line.range(of: #"^(\s*)[-*+]\s+"#, options: .regularExpression) {
                let indent = line[line.startIndex..<r.lowerBound]
                let lead = line[r].prefix { $0 == " " }
                return String(indent) + String(lead) + "•  " + line[r.upperBound...]
            }
            if trimmed.range(of: #"^([-*_]\s*){3,}$"#, options: .regularExpression) != nil {
                return "———"
            }
            return line
        }
        let joined = lines.joined(separator: "\n")
        let opts = AttributedString.MarkdownParsingOptions(interpretedSyntax: .inlineOnlyPreservingWhitespace,
                                                           failurePolicy: .returnPartiallyParsedIfPossible)
        return (try? AttributedString(markdown: joined, options: opts)) ?? AttributedString(joined)
    }
}

struct CodeBlock: View {
    let language: String
    let code: String
    @State private var copied = false

    var body: some View {
        VStack(alignment: .leading, spacing: 0) {
            HStack {
                Text(language.isEmpty ? "代码" : language)
                    .font(.caption.weight(.medium))
                    .foregroundStyle(.secondary)
                Spacer()
                Button {
                    UIPasteboard.general.string = code.hiddenStripped
                    Haptics.soft()
                    copied = true
                    Task {
                        try? await Task.sleep(nanoseconds: 1_200_000_000)
                        copied = false
                    }
                } label: {
                    Label(copied ? "已复制" : "复制", systemImage: copied ? "checkmark" : "doc.on.doc")
                        .font(.caption.weight(.medium))
                }
                .buttonStyle(.plain)
                .foregroundStyle(Theme.accent)
            }
            .padding(.horizontal, 12)
            .padding(.top, 9)
            .padding(.bottom, 6)

            ScrollView(.horizontal, showsIndicators: false) {
                Text(code)
                    .font(.system(.footnote, design: .monospaced))
                    .textSelection(.enabled)
                    .padding(.horizontal, 12)
                    .padding(.bottom, 12)
            }
        }
        .background(Theme.codeBlock, in: RoundedRectangle(cornerRadius: 14, style: .continuous))
    }
}
