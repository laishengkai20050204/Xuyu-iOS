import SwiftUI

struct MessageRow: View, Equatable {
    let message: ChatMessage
    let isLast: Bool
    let isStopping: Bool

    static func == (lhs: MessageRow, rhs: MessageRow) -> Bool {
        lhs.message == rhs.message &&
        lhs.isLast == rhs.isLast &&
        lhs.isStopping == rhs.isStopping
    }

    var body: some View {
        if message.role == .user {
            HStack {
                Spacer(minLength: 48)
                Text(message.content)
                    .font(.system(size: 16))
                    .foregroundStyle(Theme.ink)
                    .lineSpacing(3)
                    .textSelection(.enabled)
                    .padding(.horizontal, 15)
                    .padding(.vertical, 10)
                    .background(Theme.userBubble, in: RoundedRectangle(cornerRadius: 20, style: .continuous))
                    .contextMenu { copyButton(message.content) }
            }
            .padding(.top, 4)
        } else {
            VStack(alignment: .leading, spacing: 8) {
                AssistantBody(message: message, stopping: isStopping)
                    .contextMenu { copyButton(copyText) }

                if !message.isActive && !copyText.isEmpty {
                    let meta = message.timeline.meta?
                        .replacingOccurrences(of: "`", with: "")
                        .trimmingCharacters(in: .whitespacesAndNewlines)
                    MessageActions(text: copyText, meta: isLast ? meta : nil)
                        .transition(.opacity)
                }
            }
            .frame(maxWidth: .infinity, alignment: .leading)
            .animation(.easeOut(duration: 0.22), value: message.isActive)
        }
    }

    private var copyText: String {
        let c = message.content.hiddenStripped
        return c.isEmpty ? message.timeline.allText.hiddenStripped : c
    }

    private func copyButton(_ text: String) -> some View {
        Button {
            UIPasteboard.general.string = text.hiddenStripped
            Haptics.success()
        } label: { Label("复制", systemImage: "doc.on.doc") }
    }
}

/// 回复下方的克制操作行：复制按钮 + 可选元信息
struct MessageActions: View {
    let text: String
    var meta: String? = nil
    @State private var copied = false

    var body: some View {
        HStack(spacing: 10) {
            Button {
                UIPasteboard.general.string = text
                Haptics.success()
                copied = true
                Task {
                    try? await Task.sleep(nanoseconds: 1_400_000_000)
                    copied = false
                }
            } label: {
                HStack(spacing: 4) {
                    Image(systemName: copied ? "checkmark" : "doc.on.doc")
                        .font(.system(size: 13, weight: .medium))
                        .contentTransition(.symbolEffect(.replace))
                    if copied {
                        Text("已复制")
                            .font(.caption2.weight(.medium))
                    }
                }
                .foregroundStyle(copied ? Theme.accent : Theme.tertiaryInk)
                .padding(.vertical, 4)
                .padding(.trailing, 6)
                .contentShape(Rectangle())
            }
            .accessibilityLabel("复制")
            .buttonStyle(PressableStyle(scale: 0.9))

            if let meta, !meta.isEmpty {
                Text(meta)
                    .font(.caption2)
                    .foregroundStyle(Theme.tertiaryInk)
                    .lineLimit(1)
                    .truncationMode(.tail)
            }

            Spacer(minLength: 0)
        }
        .padding(.top, 2)
    }
}

/// 去卡片化的 Claude 风格回复正文：直接读取增量 timeline 缓存，流畅呈现思考、工具与正文。
struct AssistantBody: View {
    let message: ChatMessage
    var stopping: Bool = false

    private var noteText: String? {
        if stopping { return "正在停止…" }
        if message.status == "queued" { return "排队中，等待上一条回复完成" }
        return nil
    }

    var body: some View {
        let t = message.timeline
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
                        .equatable()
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
                    .equatable()
                    .transition(.opacity)
            }

            if active && t.items.isEmpty && content.isEmpty {
                HStack(spacing: 8) {
                    Mascot(size: 18, active: true)
                    Text(message.status == "queued" ? "排队中…" : "思考中…")
                        .font(.footnote)
                        .foregroundStyle(Theme.secondaryInk)
                        .shimmer(true)
                }
                .padding(.vertical, 4)
                .transition(.opacity)
            } else if running {
                HStack(spacing: 6) {
                    Mascot(size: 15, active: true)
                    if let note = noteText {
                        Text(note)
                            .font(.footnote)
                            .foregroundStyle(Theme.secondaryInk)
                            .shimmer(true)
                    }
                }
                .padding(.top, 2)
                .transition(.opacity)
            } else if active, let note = noteText {
                Label(note, systemImage: "hourglass")
                    .font(.footnote)
                    .foregroundStyle(Theme.secondaryInk)
                    .shimmer(true)
            }

            if let err = message.errorText {
                HStack(alignment: .top, spacing: 8) {
                    Image(systemName: "exclamationmark.triangle.fill")
                        .font(.footnote)
                        .foregroundStyle(.red)
                        .padding(.top, 2)
                    Text(err)
                        .font(.callout)
                        .foregroundStyle(.red)
                        .textSelection(.enabled)
                }
                .padding(12)
                .frame(maxWidth: .infinity, alignment: .leading)
                .background(Color.red.opacity(0.08), in: RoundedRectangle(cornerRadius: 12, style: .continuous))
            } else if message.status == "stopped" {
                HStack(spacing: 6) {
                    Image(systemName: "stop.circle")
                        .font(.caption)
                    Text("已停止生成")
                        .font(.footnote)
                }
                .foregroundStyle(Theme.tertiaryInk)
            }
        }
        .frame(maxWidth: .infinity, alignment: .leading)
        .padding(.vertical, 2)
    }
}

// MARK: - 工具步骤（极简细边框折叠卡片）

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
        return "使用了 \(steps.count) 个工具" + (failed > 0 ? "（\(failed) 个出错）" : "")
    }

    var body: some View {
        VStack(alignment: .leading, spacing: 0) {
            Button {
                Haptics.tap()
                withAnimation(.snappy(duration: 0.24)) { expanded.toggle() }
            } label: {
                HStack(spacing: 8) {
                    Image(systemName: current.map { ToolStyle.icon($0.name) } ?? "wrench.and.screwdriver")
                        .font(.system(size: 12, weight: .medium))
                        .foregroundStyle(running ? Theme.accent : Theme.secondaryInk)
                        .frame(width: 16)
                        .symbolEffect(.pulse, isActive: running)
                    Text(title)
                        .font(.system(size: 13, weight: .medium))
                        .foregroundStyle(Theme.secondaryInk)
                        .lineLimit(1)
                        .truncationMode(.middle)
                        .shimmer(running)
                    Spacer(minLength: 4)
                    Image(systemName: "chevron.right")
                        .font(.system(size: 10, weight: .semibold))
                        .foregroundStyle(Theme.tertiaryInk)
                        .rotationEffect(.degrees(expanded ? 90 : 0))
                }
                .padding(.horizontal, 12)
                .padding(.vertical, 9)
                .contentShape(Rectangle())
            }
            .buttonStyle(.plain)

            if expanded {
                Rectangle()
                    .fill(Theme.hairline)
                    .frame(height: 0.5)
                    .padding(.horizontal, 12)

                VStack(alignment: .leading, spacing: 2) {
                    ForEach(steps) { step in
                        StepRow(step: step, running: running && !step.done)
                    }
                }
                .padding(.horizontal, 12)
                .padding(.vertical, 6)
                .transition(.opacity)
            }
        }
        .background(Theme.surfaceSubtle.opacity(0.65), in: RoundedRectangle(cornerRadius: 12, style: .continuous))
        .overlay {
            RoundedRectangle(cornerRadius: 12, style: .continuous)
                .strokeBorder(Theme.hairline, lineWidth: 0.7)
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
                withAnimation(.snappy(duration: 0.2)) { open.toggle() }
            } label: {
                HStack(alignment: .firstTextBaseline, spacing: 8) {
                    Image(systemName: ToolStyle.icon(step.name))
                        .font(.system(size: 11, weight: .medium))
                        .frame(width: 16)
                        .foregroundStyle(step.failed ? Color.red : Theme.secondaryInk)
                    VStack(alignment: .leading, spacing: 1) {
                        Text(ToolStyle.label(step.name) + (step.sub ? "（子任务）" : ""))
                            .font(.system(size: 13, weight: .medium))
                            .foregroundStyle(Theme.ink)
                        if !step.detail.isEmpty {
                            Text(step.detail)
                                .font(.system(.caption, design: .monospaced))
                                .foregroundStyle(Theme.secondaryInk)
                                .lineLimit(open ? nil : 1)
                                .truncationMode(.middle)
                        }
                    }
                    Spacer(minLength: 4)
                    if running {
                        ProgressView().controlSize(.mini).tint(Theme.accent)
                    } else if step.failed {
                        Image(systemName: "xmark.circle.fill").font(.caption).foregroundStyle(.red)
                    } else if step.done {
                        Image(systemName: "checkmark").font(.caption2.weight(.bold)).foregroundStyle(Theme.tertiaryInk)
                    }
                }
                .padding(.vertical, 5)
                .contentShape(Rectangle())
            }
            .buttonStyle(.plain)

            if open {
                VStack(alignment: .leading, spacing: 6) {
                    if !step.input.isEmpty && step.input != step.detail {
                        detailBox(step.input, color: Theme.secondaryInk)
                    }
                    if let r = step.result, !r.isEmpty {
                        detailBox(r, color: step.failed ? .red : Theme.secondaryInk)
                    }
                }
                .padding(.leading, 24)
                .padding(.bottom, 4)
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
            .background(Theme.codeBlock, in: RoundedRectangle(cornerRadius: 8, style: .continuous))
            .overlay {
                RoundedRectangle(cornerRadius: 8, style: .continuous)
                    .strokeBorder(Theme.hairline, lineWidth: 0.5)
            }
    }
}

/// 思考过程：Claude 风格的极简折叠行，展开后细竖线缩进呈现。
struct ReasoningView: View {
    let text: String
    let thinking: Bool
    @State private var expanded = false

    var body: some View {
        VStack(alignment: .leading, spacing: 8) {
            Button {
                Haptics.tap()
                withAnimation(.snappy(duration: 0.22)) { expanded.toggle() }
            } label: {
                HStack(spacing: 6) {
                    Text(thinking ? "正在思考…" : "思考过程")
                        .font(.system(size: 13.5, weight: .medium))
                        .foregroundStyle(Theme.secondaryInk)
                        .shimmer(thinking)
                    Image(systemName: "chevron.right")
                        .font(.system(size: 10, weight: .semibold))
                        .foregroundStyle(Theme.tertiaryInk)
                        .rotationEffect(.degrees(expanded ? 90 : 0))
                }
                .padding(.vertical, 2)
                .contentShape(Rectangle())
            }
            .buttonStyle(.plain)

            if expanded && !text.isEmpty {
                Text(text)
                    .font(.system(size: 14))
                    .foregroundStyle(Theme.secondaryInk)
                    .lineSpacing(4)
                    .textSelection(.enabled)
                    .frame(maxWidth: .infinity, alignment: .leading)
                    .padding(.leading, 12)
                    .overlay(alignment: .leading) {
                        Capsule()
                            .fill(Theme.secondaryInk.opacity(0.32))
                            .frame(width: 2)
                    }
                    .transition(.opacity)
            }
        }
    }
}

// MARK: - 高可读性 Markdown 渲染（支持标题、表格、引用、分割线、代码块、行内代码着色 + 块级 Equatable 缓存）

struct MarkdownText: View, Equatable {
    let text: String

    static func == (lhs: MarkdownText, rhs: MarkdownText) -> Bool {
        lhs.text == rhs.text
    }

    enum TableAlign: Equatable {
        case leading, center, trailing
        var textAlignment: Alignment {
            switch self {
            case .leading: return .leading
            case .center: return .center
            case .trailing: return .trailing
            }
        }
    }

    enum Block: Identifiable, Equatable {
        case heading(Int, Int, String)
        case quote(Int, String)
        case divider(Int)
        case table(Int, [String], [TableAlign], [[String]])
        case paragraph(Int, String)
        case code(Int, String, String)

        var id: Int {
            switch self {
            case .heading(let i, _, _),
                 .quote(let i, _),
                 .divider(let i),
                 .table(let i, _, _, _),
                 .paragraph(let i, _),
                 .code(let i, _, _):
                return i
            }
        }
    }

    private var blocks: [Block] {
        var out: [Block] = []
        var paraBuf: [String] = []
        var quoteBuf: [String] = []
        var codeBuf: [String] = []
        var codeLang = ""
        var inCode = false

        func flushParagraph() {
            let s = paraBuf.joined(separator: "\n").trimmingCharacters(in: .newlines)
            if !s.isEmpty { out.append(.paragraph(out.count, s)) }
            paraBuf = []
        }

        func flushQuote() {
            let s = quoteBuf.joined(separator: "\n").trimmingCharacters(in: .newlines)
            if !s.isEmpty { out.append(.quote(out.count, s)) }
            quoteBuf = []
        }

        let lines = text.components(separatedBy: "\n")
        var idx = 0
        while idx < lines.count {
            let line = lines[idx]
            let trimmed = line.trimmingCharacters(in: .whitespaces)

            if trimmed.hasPrefix("```") {
                if inCode {
                    out.append(.code(out.count, codeLang, codeBuf.joined(separator: "\n")))
                    codeBuf = []
                    codeLang = ""
                    inCode = false
                } else {
                    flushParagraph()
                    flushQuote()
                    codeLang = String(trimmed.dropFirst(3)).trimmingCharacters(in: .whitespaces)
                    inCode = true
                }
                idx += 1
                continue
            }

            if inCode {
                codeBuf.append(line)
                idx += 1
                continue
            }

            // GFM 表格检测：当前行含 |，下一行是合法的 |---|---| 分隔行
            if trimmed.contains("|"), idx + 1 < lines.count {
                let nextTrim = lines[idx + 1].trimmingCharacters(in: .whitespaces)
                if let aligns = Self.parseTableSeparator(nextTrim) {
                    let headers = Self.splitTableRow(trimmed)
                    if !headers.isEmpty {
                        flushParagraph()
                        flushQuote()
                        var rows: [[String]] = []
                        idx += 2
                        while idx < lines.count {
                            let rowTrim = lines[idx].trimmingCharacters(in: .whitespaces)
                            if rowTrim.isEmpty || !rowTrim.contains("|") { break }
                            rows.append(Self.splitTableRow(rowTrim))
                            idx += 1
                        }
                        out.append(.table(out.count, headers, aligns, rows))
                        continue
                    }
                }
            }

            // 分割线
            if trimmed.range(of: #"^([-*_]\s*){3,}$"#, options: .regularExpression) != nil {
                flushParagraph()
                flushQuote()
                out.append(.divider(out.count))
                idx += 1
                continue
            }

            // 标题 (# ~ ######)
            if let r = trimmed.range(of: #"^(#{1,6})\s+"#, options: .regularExpression) {
                flushParagraph()
                flushQuote()
                let hashes = trimmed[r].prefix { $0 == "#" }.count
                let content = String(trimmed[r.upperBound...])
                out.append(.heading(out.count, hashes, content))
                idx += 1
                continue
            }

            // 引用块 (> ...)
            if let r = trimmed.range(of: #"^>\s?"#, options: .regularExpression) {
                flushParagraph()
                quoteBuf.append(String(trimmed[r.upperBound...]))
                idx += 1
                continue
            } else if !quoteBuf.isEmpty {
                flushQuote()
            }

            // 空行分段
            if trimmed.isEmpty {
                flushParagraph()
                idx += 1
                continue
            }

            paraBuf.append(line)
            idx += 1
        }

        if inCode {
            out.append(.code(out.count, codeLang, codeBuf.joined(separator: "\n")))
        }
        flushQuote()
        flushParagraph()
        return out
    }

    var body: some View {
        VStack(alignment: .leading, spacing: 11) {
            ForEach(blocks) { block in
                MarkdownBlockView(block: block)
                    .equatable()
            }
        }
    }

    private static func splitTableRow(_ line: String) -> [String] {
        var s = line.trimmingCharacters(in: .whitespaces)
        if s.hasPrefix("|") { s.removeFirst() }
        if s.hasSuffix("|") { s.removeLast() }
        return s.components(separatedBy: "|").map { $0.trimmingCharacters(in: .whitespaces) }
    }

    private static func parseTableSeparator(_ line: String) -> [TableAlign]? {
        guard line.contains("|") || line.contains("-") else { return nil }
        let cells = splitTableRow(line)
        guard !cells.isEmpty else { return nil }
        var aligns: [TableAlign] = []
        for c in cells {
            let t = c.trimmingCharacters(in: .whitespaces)
            guard t.range(of: #"^:?-{2,}:?$"#, options: .regularExpression) != nil else { return nil }
            let left = t.hasPrefix(":")
            let right = t.hasSuffix(":")
            if left && right { aligns.append(.center) }
            else if right { aligns.append(.trailing) }
            else { aligns.append(.leading) }
        }
        return aligns
    }

    static func paragraphAttributed(_ s: String) -> AttributedString {
        let lines = s.components(separatedBy: "\n").map { line -> String in
            if let r = line.range(of: #"^(\s*)[-*+]\s+"#, options: .regularExpression) {
                let lead = line[r].prefix { $0 == " " }
                return String(lead) + "•  " + line[r.upperBound...]
            }
            return line
        }
        return inlineAttributed(lines.joined(separator: "\n"))
    }

    static func inlineAttributed(_ s: String) -> AttributedString {
        let opts = AttributedString.MarkdownParsingOptions(
            interpretedSyntax: .inlineOnlyPreservingWhitespace,
            failurePolicy: .returnPartiallyParsedIfPossible
        )
        var attr = (try? AttributedString(markdown: s, options: opts)) ?? AttributedString(s)
        let codeRanges = attr.runs.compactMap { run -> Range<AttributedString.Index>? in
            guard let intent = run.inlinePresentationIntent, intent.contains(.code) else { return nil }
            return run.range
        }
        for range in codeRanges {
            attr[range].font = .system(size: 14.5, design: .monospaced)
            attr[range].foregroundColor = Theme.accentDeep
            attr[range].backgroundColor = Theme.codeBlock
        }
        return attr
    }
}

/// 单个 Markdown 块视图：实现 Equatable，流式生成时已闭合的历史块跳过重算。
struct MarkdownBlockView: View, Equatable {
    let block: MarkdownText.Block

    var body: some View {
        switch block {
        case .heading(_, let level, let content):
            Text(MarkdownText.inlineAttributed(content))
                .font(headingFont(level))
                .foregroundStyle(Theme.ink)
                .textSelection(.enabled)
                .frame(maxWidth: .infinity, alignment: .leading)
                .padding(.top, level <= 2 ? 6 : 3)

        case .quote(_, let content):
            Text(MarkdownText.inlineAttributed(content))
                .font(.system(size: 15.5))
                .foregroundStyle(Theme.secondaryInk)
                .lineSpacing(4)
                .textSelection(.enabled)
                .frame(maxWidth: .infinity, alignment: .leading)
                .padding(.leading, 12)
                .overlay(alignment: .leading) {
                    Capsule().fill(Theme.accent.opacity(0.65)).frame(width: 2.5)
                }

        case .divider:
            Rectangle()
                .fill(Theme.hairline)
                .frame(height: 0.8)
                .padding(.vertical, 4)

        case .table(_, let headers, let aligns, let rows):
            MarkdownTable(headers: headers, aligns: aligns, rows: rows)

        case .paragraph(_, let content):
            Text(MarkdownText.paragraphAttributed(content))
                .font(.system(size: 16.5))
                .foregroundStyle(Theme.ink)
                .lineSpacing(5)
                .textSelection(.enabled)
                .frame(maxWidth: .infinity, alignment: .leading)

        case .code(_, let lang, let code):
            CodeBlock(language: lang, code: code)
        }
    }

    private func headingFont(_ level: Int) -> Font {
        switch level {
        case 1: return .system(size: 21, weight: .semibold, design: .serif)
        case 2: return .system(size: 18.5, weight: .semibold)
        default: return .system(size: 16.5, weight: .semibold)
        }
    }
}

/// 暖纸出版物风格的 GFM 表格：自适应列宽 + 横向滚动 + 表头与斑马纹 + 单元格内 Markdown。
struct MarkdownTable: View {
    let headers: [String]
    let aligns: [MarkdownText.TableAlign]
    let rows: [[String]]

    private var colCount: Int {
        max(headers.count, rows.map(\.count).max() ?? 0)
    }

    private func alignment(for col: Int) -> Alignment {
        col < aligns.count ? aligns[col].textAlignment : .leading
    }

    var body: some View {
        ScrollView(.horizontal, showsIndicators: false) {
            Grid(alignment: .leading, horizontalSpacing: 0, verticalSpacing: 0) {
                GridRow {
                    ForEach(0..<colCount, id: \.self) { col in
                        let title = col < headers.count ? headers[col] : ""
                        Text(MarkdownText.inlineAttributed(title))
                            .font(.system(size: 13.5, weight: .semibold))
                            .foregroundStyle(Theme.ink)
                            .textSelection(.enabled)
                            .frame(minWidth: 72, maxWidth: 220, alignment: alignment(for: col))
                            .padding(.horizontal, 12)
                            .padding(.vertical, 9)
                    }
                }
                .background(Theme.codeHeader)

                ForEach(Array(rows.enumerated()), id: \.offset) { rIdx, row in
                    Rectangle()
                        .fill(Theme.hairline)
                        .frame(height: 0.6)
                        .gridCellUnsizedAxes(.horizontal)

                    GridRow {
                        ForEach(0..<colCount, id: \.self) { col in
                            let val = col < row.count ? row[col] : ""
                            Text(MarkdownText.inlineAttributed(val))
                                .font(.system(size: 14))
                                .foregroundStyle(Theme.ink)
                                .lineSpacing(2)
                                .textSelection(.enabled)
                                .frame(minWidth: 72, maxWidth: 220, alignment: alignment(for: col))
                                .padding(.horizontal, 12)
                                .padding(.vertical, 8.5)
                        }
                    }
                    .background(rIdx % 2 == 1 ? Theme.tableStripe : Theme.surface.opacity(0.65))
                }
            }
        }
        .clipShape(RoundedRectangle(cornerRadius: 12, style: .continuous))
        .overlay {
            RoundedRectangle(cornerRadius: 12, style: .continuous)
                .strokeBorder(Theme.hairline, lineWidth: 0.8)
        }
    }
}

struct CodeBlock: View {
    let language: String
    let code: String
    @State private var copied = false

    var body: some View {
        VStack(alignment: .leading, spacing: 0) {
            HStack {
                Text(language.isEmpty ? "代码" : language.lowercased())
                    .font(.system(size: 12, weight: .medium, design: .monospaced))
                    .foregroundStyle(Theme.secondaryInk)
                Spacer()
                Button {
                    UIPasteboard.general.string = code.hiddenStripped
                    Haptics.success()
                    copied = true
                    Task {
                        try? await Task.sleep(nanoseconds: 1_200_000_000)
                        copied = false
                    }
                } label: {
                    HStack(spacing: 4) {
                        Image(systemName: copied ? "checkmark" : "doc.on.doc")
                            .font(.system(size: 11, weight: .medium))
                        Text(copied ? "已复制" : "复制")
                            .font(.system(size: 12, weight: .medium))
                    }
                    .foregroundStyle(copied ? Theme.accent : Theme.secondaryInk)
                }
                .buttonStyle(.plain)
            }
            .padding(.horizontal, 12)
            .padding(.vertical, 8)
            .background(Theme.codeHeader)

            Rectangle()
                .fill(Theme.hairline)
                .frame(height: 0.5)

            ScrollView(.horizontal, showsIndicators: false) {
                Text(code)
                    .font(.system(size: 13.5, design: .monospaced))
                    .foregroundStyle(Theme.ink)
                    .lineSpacing(3)
                    .textSelection(.enabled)
                    .padding(12)
            }
        }
        .background(Theme.codeBlock)
        .clipShape(RoundedRectangle(cornerRadius: 12, style: .continuous))
        .overlay {
            RoundedRectangle(cornerRadius: 12, style: .continuous)
                .strokeBorder(Theme.hairline, lineWidth: 0.8)
        }
    }
}
