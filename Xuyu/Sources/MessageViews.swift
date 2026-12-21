import SwiftUI

struct MessageRow: View, Equatable {
    let message: ChatMessage
    let isLast: Bool
    let isStopping: Bool
    var animateLaunch: Bool = false
    var isHighlighted: Bool = false
    var onRetry: (() -> Void)? = nil
    var onEditUserMessage: ((ChatMessage) -> Void)? = nil

    static func == (lhs: MessageRow, rhs: MessageRow) -> Bool {
        lhs.message == rhs.message &&
        lhs.isLast == rhs.isLast &&
        lhs.isStopping == rhs.isStopping &&
        lhs.animateLaunch == rhs.animateLaunch &&
        lhs.isHighlighted == rhs.isHighlighted
    }

    var body: some View {
        if message.role == .user {
            HStack {
                Spacer(minLength: 48)
                VStack(alignment: .trailing, spacing: 6) {
                    if !message.attachments.isEmpty {
                        UserAttachmentsView(attachments: message.attachments)
                    }
                    if !message.content.isEmpty {
                        SelectableTextView(
                            plainText: message.content,
                            font: .systemFont(ofSize: 16),
                            color: Theme.ink,
                            lineSpacing: 3,
                            fillsWidth: false,
                            onEditMessage: onEditUserMessage.map { handler in
                                { handler(message) }
                            }
                        )
                        .padding(.horizontal, 15)
                        .padding(.vertical, 10)
                        .background(
                            isHighlighted ? Theme.accentSoft : Theme.userBubble,
                            in: RoundedRectangle(cornerRadius: 20, style: .continuous)
                        )
                        .overlay {
                            if isHighlighted {
                                RoundedRectangle(cornerRadius: 20, style: .continuous)
                                    .strokeBorder(Theme.accent.opacity(0.6), lineWidth: 1.2)
                            }
                        }
                        .animation(.easeOut(duration: 0.3), value: isHighlighted)
                    }
                }
            }
            .padding(.top, 4)
            .launchFromInput(animateLaunch)
        } else {
            VStack(alignment: .leading, spacing: 10) {
                AssistantBody(message: message, stopping: isStopping)

                if !message.isActive && (!copyText.isEmpty || !message.artifacts.isEmpty || message.status == "error" || message.status == "stopped") {
                    MessageActions(
                        text: copyText,
                        meta: isLast ? message.stats?.summary : nil,
                        onRetry: isLast ? onRetry : nil
                    )
                    .transition(.opacity)
                }
            }
            .frame(maxWidth: .infinity, alignment: .leading)
            .animation(.easeOut(duration: 0.24), value: message.status)
        }
    }

    private var copyText: String {
        message.content.hiddenStripped
    }
}

struct MessageActions: View {
    let text: String
    var meta: String? = nil
    var onRetry: (() -> Void)? = nil
    @State private var copied = false

    var body: some View {
        HStack(spacing: 10) {
            if !text.isEmpty {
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
            }

            if let onRetry {
                Button {
                    onRetry()
                } label: {
                    Image(systemName: "arrow.clockwise")
                        .font(.system(size: 13, weight: .medium))
                        .foregroundStyle(Theme.tertiaryInk)
                        .padding(.vertical, 4)
                        .padding(.horizontal, 4)
                        .contentShape(Rectangle())
                }
                .accessibilityLabel("重新生成")
                .buttonStyle(PressableStyle(scale: 0.9))
            }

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

// MARK: - 有序交错时间线块（还原 Claude App：思考 → 工具组 → 思考 → 工具组 → 正文与产物）

enum TraceBlock: Identifiable, Equatable {
    case thinking(id: String, text: String)
    case steps(id: String, items: [ToolStep])
    case note(id: String, text: String)

    var id: String {
        switch self {
        case .thinking(let id, _), .steps(let id, _), .note(let id, _):
            return id
        }
    }

    static func group(_ items: [TraceItem]) -> [TraceBlock] {
        var blocks: [TraceBlock] = []
        for item in items {
            switch item.kind {
            case "thinking":
                let t = (item.text ?? "").trimmingCharacters(in: .whitespacesAndNewlines)
                guard !t.isEmpty else { continue }
                blocks.append(.thinking(id: item.id, text: t))
            case "step":
                let step = item.asToolStep
                if case .steps(let gid, var list) = blocks.last {
                    list.append(step)
                    blocks[blocks.count - 1] = .steps(id: gid, items: list)
                } else {
                    blocks.append(.steps(id: "grp-" + item.id, items: [step]))
                }
            case "note":
                let t = (item.text ?? "").trimmingCharacters(in: .whitespacesAndNewlines)
                guard !t.isEmpty else { continue }
                blocks.append(.note(id: item.id, text: t))
            default:
                break
            }
        }
        return blocks
    }
}

/// Claude 风格正文：运行中实时按顺序展示思考过程与工具调用，完成后在原位平滑补上正文与多模态产物。
struct AssistantBody: View {
    let message: ChatMessage
    var stopping: Bool = false

    private var blocks: [TraceBlock] {
        TraceBlock.group(message.effectiveTrace)
    }

    private var liveLabel: String {
        if stopping { return "正在停止…" }
        if let label = message.progress?.label, !label.isEmpty { return label }
        return message.status == "queued" ? "排队中…" : "正在思考…"
    }

    var body: some View {
        let traceBlocks = blocks
        VStack(alignment: .leading, spacing: 11) {
            // 1. 思考与工具调用按真实发生顺序交错展示（运行中与完成后共用同一套节点，零跳动）
            ForEach(traceBlocks) { block in
                let isLatest = (block.id == traceBlocks.last?.id)
                switch block {
                case .thinking(_, let text):
                    ReasoningView(text: text, active: message.isActive && isLatest)
                case .steps(_, let list):
                    StepsGroup(
                        steps: list,
                        isLive: message.isActive && (list.contains(where: \.running) || isLatest),
                        startExpanded: Demo.isOn
                    )
                case .note(_, let text):
                    Text(text)
                        .font(.footnote)
                        .foregroundStyle(Theme.secondaryInk)
                }
            }

            // 2. 完成后一次性渲染最终 Markdown 正文
            if !message.isActive {
                let content = message.content.hiddenStripped
                if !content.isEmpty {
                    MarkdownText(text: content)
                        .equatable()
                        .transition(.opacity)
                }
            }

            // 3. 原生结构化卡片（运行中已 emit 也可提前展示）
            if !message.cards.isEmpty {
                VStack(spacing: 10) {
                    ForEach(message.cards) { card in
                        NativeCardView(card: card)
                    }
                }
                .transition(.opacity)
            }

            // 4. 多模态产物（图片 / HTML / 文档等）
            if !message.artifacts.isEmpty {
                ArtifactsListView(artifacts: message.artifacts)
                    .transition(.opacity)
            }

            // 5. 运行中的底部轻态指示行
            if message.isActive {
                LiveStatusBar(
                    label: liveLabel,
                    stepCount: message.progress?.stepCount ?? 0,
                    compact: !traceBlocks.isEmpty
                )
                .transition(.opacity)
            }

            // 6. 异常或停止提示
            if !message.isActive {
                if let err = message.errorText, !err.isEmpty {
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
        }
        .frame(maxWidth: .infinity, alignment: .leading)
        .padding(.vertical, 2)
        .animation(.easeOut(duration: 0.22), value: traceBlocks.count)
    }
}

/// 底部轻量运行状态行：尚无步骤时呈柔和卡片，已有步骤时收束为极简 L 徽标状态行
struct LiveStatusBar: View {
    let label: String
    let stepCount: Int
    let compact: Bool

    var body: some View {
        HStack(spacing: 9) {
            Mascot(size: compact ? 15 : 18, active: true)
            Text(label)
                .font(.system(size: compact ? 13 : 14, weight: .medium))
                .foregroundStyle(compact ? Theme.secondaryInk : Theme.ink)
                .lineLimit(1)
                .truncationMode(.middle)
                .shimmer(true)
            Spacer(minLength: 4)
            if stepCount > 0 {
                Text("已调用 \(stepCount) 步")
                    .font(.system(size: 11.5))
                    .foregroundStyle(Theme.tertiaryInk)
                    .monospacedDigit()
            }
        }
        .padding(.horizontal, compact ? 2 : 14)
        .padding(.vertical, compact ? 4 : 11)
        .background {
            if !compact {
                RoundedRectangle(cornerRadius: 14, style: .continuous)
                    .fill(Theme.surfaceSubtle.opacity(0.75))
                    .overlay {
                        RoundedRectangle(cornerRadius: 14, style: .continuous)
                            .strokeBorder(Theme.hairline, lineWidth: 0.7)
                    }
            }
        }
    }
}

// MARK: - 工具步骤折叠卡片（支持运行中实时转圈与点开查看详情）

enum ToolStyle {
    static func icon(_ name: String) -> String {
        let n = name.lowercased()
        if n == "mcp__xuyu__web_search" || n == "web_search" { return "globe" }
        if n == "mcp__xuyu__search_conversations" || n == "search_conversations" { return "magnifyingglass" }
        if n == "mcp__xuyu__recent_conversations" || n == "recent_conversations" { return "clock.arrow.circlepath" }
        if n == "mcp__xuyu__read_conversation" || n == "read_conversation" { return "text.book.closed" }
        if n == "mcp__xuyu__read_workspace_file" || n == "read_workspace_file" || n == "read_file" { return "doc.text" }
        if n == "mcp__xuyu__write_outbox_file" || n == "write_outbox_file" || n == "write_file" || n == "edit_file" { return "square.and.pencil" }
        if n == "mcp__xuyu__emit_artifact" || n == "emit_artifact" { return "paperclip" }
        if n == "mcp__xuyu__emit_card" || n == "emit_card" { return "rectangle.grid.1x2" }
        if n == "mcp__xuyu__ask_user" || n == "ask_user" { return "questionmark.bubble" }
        if n == "mcp__xuyu__read_artifact_state" || n == "read_artifact_state" { return "arrow.triangle.2.circlepath" }
        if n == "fetch_url" { return "link" }
        if n == "list_tasks" || n == "task_detail" { return "list.bullet.rectangle" }
        if n.contains("memory") { return "brain" }
        if n.hasPrefix("mcp__xuyu") { return "list.bullet.rectangle" }
        switch n {
        case "bash", "bashoutput", "killshell", "shell": return "terminal"
        case "read", "notebookread": return "doc.text"
        case "write", "edit", "multiedit", "notebookedit": return "pencil"
        case "websearch", "web_search": return "globe"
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
        case "read", "read_file": return "读文件"
        case "write", "write_file": return "写文件"
        case "edit", "multiedit", "edit_file": return "改文件"
        case "websearch", "web_search", "mcp__xuyu__web_search": return "搜索网页"
        case "webfetch", "fetch_url": return "打开网页"
        case "grep", "glob": return "查找"
        case "todowrite": return "待办清单"
        case "task", "agent": return "子任务"
        case "toolsearch": return "找工具"
        case "mcp__xuyu__search_conversations", "search_conversations": return "搜索历史对话"
        case "mcp__xuyu__recent_conversations", "recent_conversations": return "查看最近对话"
        case "mcp__xuyu__read_conversation", "read_conversation": return "读取历史对话"
        case "mcp__xuyu__read_workspace_file", "read_workspace_file": return "读工作区文件"
        case "mcp__xuyu__write_outbox_file", "write_outbox_file": return "写产物文件"
        case "mcp__xuyu__list_tasks", "list_tasks": return "查看任务"
        case "mcp__xuyu__task_detail", "task_detail": return "任务详情"
        case "mcp__xuyu__emit_artifact", "emit_artifact": return "生成产物"
        case "mcp__xuyu__emit_card", "emit_card": return "生成卡片"
        case "mcp__xuyu__ask_user", "ask_user": return "向你提问"
        case "mcp__xuyu__read_artifact_state", "read_artifact_state": return "读取交互状态"
        case "mcp__xuyu__read_memory", "read_memory": return "读取记忆"
        case "mcp__xuyu__update_memory", "update_memory": return "更新记忆"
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
    var isLive: Bool = false
    @State private var expanded: Bool

    init(steps: [ToolStep], isLive: Bool = false, startExpanded: Bool = false) {
        self.steps = steps
        self.isLive = isLive
        _expanded = State(initialValue: startExpanded)
    }

    private var activeStep: ToolStep? {
        steps.last(where: \.running)
    }

    private var title: String {
        if let cur = activeStep {
            let d = cur.detail.isEmpty ? "" : " · " + cur.detail
            return ToolStyle.label(cur.name) + d
        }
        let failed = steps.filter(\.failed).count
        return "使用了 \(steps.count) 个工具" + (failed > 0 ? "（\(failed) 个出错）" : "")
    }

    var body: some View {
        let runningNow = activeStep != nil
        VStack(alignment: .leading, spacing: 0) {
            Button {
                Haptics.tap()
                withAnimation(.snappy(duration: 0.24)) { expanded.toggle() }
            } label: {
                HStack(spacing: 8) {
                    Image(systemName: activeStep.map { ToolStyle.icon($0.name) } ?? "wrench.and.screwdriver")
                        .font(.system(size: 12, weight: .medium))
                        .foregroundStyle(runningNow ? Theme.accent : Theme.secondaryInk)
                        .frame(width: 16)
                        .symbolEffect(.pulse, isActive: runningNow)
                    Text(title)
                        .font(.system(size: 13, weight: .medium))
                        .foregroundStyle(runningNow ? Theme.ink : Theme.secondaryInk)
                        .lineLimit(1)
                        .truncationMode(.middle)
                        .shimmer(runningNow)
                    Spacer(minLength: 4)
                    if runningNow {
                        ProgressView().controlSize(.mini).tint(Theme.accent)
                    }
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
                        StepRow(step: step)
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
                .strokeBorder(runningNow ? Theme.accent.opacity(0.35) : Theme.hairline, lineWidth: 0.7)
        }
    }
}

struct StepRow: View {
    let step: ToolStep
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
                        .foregroundStyle(step.failed ? Color.red : (step.running ? Theme.accent : Theme.secondaryInk))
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
                    if step.running {
                        ProgressView().controlSize(.mini).tint(Theme.accent)
                    } else if step.failed {
                        Image(systemName: "xmark.circle.fill").font(.caption).foregroundStyle(.red)
                    } else {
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

/// 思考过程折叠行（运行中与完成后均可随时展开阅读）
struct ReasoningView: View {
    let text: String
    var active: Bool = false
    @State private var expanded = false

    var body: some View {
        VStack(alignment: .leading, spacing: 8) {
            Button {
                Haptics.tap()
                withAnimation(.snappy(duration: 0.22)) { expanded.toggle() }
            } label: {
                HStack(spacing: 6) {
                    Text(active ? "正在思考…" : "思考过程")
                        .font(.system(size: 13.5, weight: .medium))
                        .foregroundStyle(Theme.secondaryInk)
                        .shimmer(active)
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

// MARK: - 高可读性 Markdown 渲染（标题、GFM 表格、引用、分割线、代码块、行内代码着色）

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
        case math(Int, String)

        var id: Int {
            switch self {
            case .heading(let i, _, _),
                 .quote(let i, _),
                 .divider(let i),
                 .table(let i, _, _, _),
                 .paragraph(let i, _),
                 .code(let i, _, _),
                 .math(let i, _):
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

            // 块级 LaTeX 公式（$$...$$ 或 \[...\]）
            if trimmed.hasPrefix("$$") {
                flushParagraph()
                flushQuote()
                let afterOpen = String(trimmed.dropFirst(2))
                if afterOpen.hasSuffix("$$") && afterOpen.count >= 2 {
                    let inner = String(afterOpen.dropLast(2)).trimmingCharacters(in: .whitespaces)
                    if !inner.isEmpty { out.append(.math(out.count, inner)) }
                    idx += 1
                    continue
                }
                var mathLines: [String] = []
                if !afterOpen.trimmingCharacters(in: .whitespaces).isEmpty {
                    mathLines.append(afterOpen)
                }
                idx += 1
                while idx < lines.count {
                    let mt = lines[idx].trimmingCharacters(in: .whitespaces)
                    if mt.hasSuffix("$$") {
                        let beforeClose = String(mt.dropLast(2)).trimmingCharacters(in: .whitespaces)
                        if !beforeClose.isEmpty { mathLines.append(beforeClose) }
                        idx += 1
                        break
                    }
                    mathLines.append(lines[idx])
                    idx += 1
                }
                let joined = mathLines.joined(separator: "\n").trimmingCharacters(in: .whitespacesAndNewlines)
                if !joined.isEmpty { out.append(.math(out.count, joined)) }
                continue
            }

            if trimmed.hasPrefix("\\[") {
                flushParagraph()
                flushQuote()
                let afterOpen = String(trimmed.dropFirst(2))
                if afterOpen.hasSuffix("\\]") && afterOpen.count >= 2 {
                    let inner = String(afterOpen.dropLast(2)).trimmingCharacters(in: .whitespaces)
                    if !inner.isEmpty { out.append(.math(out.count, inner)) }
                    idx += 1
                    continue
                }
                var mathLines: [String] = []
                if !afterOpen.trimmingCharacters(in: .whitespaces).isEmpty {
                    mathLines.append(afterOpen)
                }
                idx += 1
                while idx < lines.count {
                    let mt = lines[idx].trimmingCharacters(in: .whitespaces)
                    if mt.hasSuffix("\\]") {
                        let beforeClose = String(mt.dropLast(2)).trimmingCharacters(in: .whitespaces)
                        if !beforeClose.isEmpty { mathLines.append(beforeClose) }
                        idx += 1
                        break
                    }
                    mathLines.append(lines[idx])
                    idx += 1
                }
                let joined = mathLines.joined(separator: "\n").trimmingCharacters(in: .whitespacesAndNewlines)
                if !joined.isEmpty { out.append(.math(out.count, joined)) }
                continue
            }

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

            if trimmed.range(of: #"^([-*_]\s*){3,}$"#, options: .regularExpression) != nil {
                flushParagraph()
                flushQuote()
                out.append(.divider(out.count))
                idx += 1
                continue
            }

            if let r = trimmed.range(of: #"^(#{1,6})\s+"#, options: .regularExpression) {
                flushParagraph()
                flushQuote()
                let hashes = trimmed[r].prefix { $0 == "#" }.count
                let content = String(trimmed[r.upperBound...])
                out.append(.heading(out.count, hashes, content))
                idx += 1
                continue
            }

            if let r = trimmed.range(of: #"^>\s?"#, options: .regularExpression) {
                flushParagraph()
                quoteBuf.append(String(trimmed[r.upperBound...]))
                idx += 1
                continue
            } else if !quoteBuf.isEmpty {
                flushQuote()
            }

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
        let processed = MathFormatter.preprocessInlineMath(in: s)
        let opts = AttributedString.MarkdownParsingOptions(
            interpretedSyntax: .inlineOnlyPreservingWhitespace,
            failurePolicy: .returnPartiallyParsedIfPossible
        )
        var attr = (try? AttributedString(markdown: processed, options: opts)) ?? AttributedString(processed)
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

struct MarkdownBlockView: View, Equatable {
    let block: MarkdownText.Block

    var body: some View {
        switch block {
        case .heading(_, let level, let content):
            SelectableTextView(
                markdownAttributed: MarkdownText.inlineAttributed(content),
                rawText: content,
                font: headingUIFont(level),
                color: Theme.ink,
                lineSpacing: 3,
                fillsWidth: true
            )
            .frame(maxWidth: .infinity, alignment: .leading)
            .padding(.top, level <= 2 ? 6 : 3)

        case .quote(_, let content):
            SelectableTextView(
                markdownAttributed: MarkdownText.inlineAttributed(content),
                rawText: content,
                font: .systemFont(ofSize: 15.5),
                color: Theme.secondaryInk,
                lineSpacing: 4,
                fillsWidth: true
            )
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
            SelectableTextView(
                markdownAttributed: MarkdownText.paragraphAttributed(content),
                rawText: content,
                font: .systemFont(ofSize: 16.5),
                color: Theme.ink,
                lineSpacing: 5,
                fillsWidth: true
            )
            .frame(maxWidth: .infinity, alignment: .leading)

        case .code(_, let lang, let code):
            CodeBlock(language: lang, code: code)

        case .math(_, let latex):
            MathBlockView(latex: latex)
                .equatable()
        }
    }

    private func headingUIFont(_ level: Int) -> UIFont {
        switch level {
        case 1: return .xuyuSerif(size: 21, weight: .semibold)
        case 2: return .systemFont(ofSize: 18.5, weight: .semibold)
        default: return .systemFont(ofSize: 16.5, weight: .semibold)
        }
    }
}

struct MarkdownTable: View {
    let headers: [String]
    let aligns: [MarkdownText.TableAlign]
    let rows: [[String]]

    @State private var copiedCellKey: String? = nil

    private var colCount: Int {
        max(headers.count, rows.map(\.count).max() ?? 0)
    }

    private func alignment(for col: Int) -> Alignment {
        col < aligns.count ? aligns[col].textAlignment : .leading
    }

    private func textAlign(for col: Int) -> TextAlignment {
        guard col < aligns.count else { return .leading }
        switch aligns[col] {
        case .leading: return .leading
        case .center: return .center
        case .trailing: return .trailing
        }
    }

    private func copyCell(_ raw: String, key: String) {
        let clean = raw.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !clean.isEmpty else { return }
        UIPasteboard.general.string = clean
        Haptics.success()
        withAnimation(.easeOut(duration: 0.16)) {
            copiedCellKey = key
        }
        Task {
            try? await Task.sleep(nanoseconds: 1_100_000_000)
            if copiedCellKey == key {
                withAnimation(.easeOut(duration: 0.2)) {
                    copiedCellKey = nil
                }
            }
        }
    }

    var body: some View {
        ZStack(alignment: .topTrailing) {
            ScrollView(.horizontal, showsIndicators: true) {
                Grid(alignment: .topLeading, horizontalSpacing: 0, verticalSpacing: 0) {
                    GridRow(alignment: .top) {
                        ForEach(0..<colCount, id: \.self) { col in
                            let title = col < headers.count ? headers[col] : ""
                            let key = "h-\(col)"
                            Text(MarkdownText.inlineAttributed(title))
                                .font(.system(size: 13.5, weight: .semibold))
                                .foregroundStyle(Theme.ink)
                                .multilineTextAlignment(textAlign(for: col))
                                .lineLimit(nil)
                                .fixedSize(horizontal: false, vertical: true)
                                .textSelection(.enabled)
                                .frame(minWidth: 76, maxWidth: 260, alignment: alignment(for: col))
                                .padding(.horizontal, 12)
                                .padding(.vertical, 9)
                                .background(copiedCellKey == key ? Theme.accentSoft : Color.clear)
                                .contentShape(Rectangle())
                                .onTapGesture { copyCell(title, key: key) }
                        }
                    }
                    .background(Theme.codeHeader)

                    ForEach(Array(rows.enumerated()), id: \.offset) { rIdx, row in
                        Rectangle()
                            .fill(Theme.hairline)
                            .frame(height: 0.6)
                            .gridCellUnsizedAxes(.horizontal)

                        GridRow(alignment: .top) {
                            ForEach(0..<colCount, id: \.self) { col in
                                let val = col < row.count ? row[col] : ""
                                let key = "r-\(rIdx)-\(col)"
                                Text(MarkdownText.inlineAttributed(val))
                                    .font(.system(size: 14))
                                    .foregroundStyle(Theme.ink)
                                    .multilineTextAlignment(textAlign(for: col))
                                    .lineSpacing(3)
                                    .lineLimit(nil)
                                    .fixedSize(horizontal: false, vertical: true)
                                    .textSelection(.enabled)
                                    .frame(minWidth: 76, maxWidth: 260, alignment: alignment(for: col))
                                    .padding(.horizontal, 12)
                                    .padding(.vertical, 8.5)
                                    .background(copiedCellKey == key ? Theme.accentSoft : Color.clear)
                                    .contentShape(Rectangle())
                                    .onTapGesture { copyCell(val, key: key) }
                            }
                        }
                        .background(rIdx % 2 == 1 ? Theme.tableStripe : Theme.surface.opacity(0.65))
                    }
                }
            }

            if copiedCellKey != nil {
                HStack(spacing: 4) {
                    Image(systemName: "checkmark")
                        .font(.system(size: 10, weight: .semibold))
                    Text("已复制")
                        .font(.system(size: 10.5, weight: .medium))
                }
                .foregroundStyle(Theme.onAccent)
                .padding(.horizontal, 8)
                .padding(.vertical, 4)
                .background(Theme.accent, in: Capsule())
                .padding(6)
                .transition(.scale(scale: 0.85).combined(with: .opacity))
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
    @State private var previewing = false

    private var normalizedLang: String { language.trimmingCharacters(in: .whitespacesAndNewlines).lowercased() }
    private var canPreview: Bool { normalizedLang == "html" || normalizedLang == "htm" || normalizedLang == "svg" }

    var body: some View {
        VStack(alignment: .leading, spacing: 0) {
            HStack(spacing: 12) {
                Text(normalizedLang.isEmpty ? "代码" : normalizedLang)
                    .font(.system(size: 12, weight: .medium, design: .monospaced))
                    .foregroundStyle(Theme.secondaryInk)
                Spacer()
                if canPreview {
                    Button {
                        Haptics.tap()
                        previewing = true
                    } label: {
                        HStack(spacing: 4) {
                            Image(systemName: "play.fill")
                                .font(.system(size: 10, weight: .semibold))
                            Text("预览")
                                .font(.system(size: 12, weight: .semibold))
                        }
                        .foregroundStyle(Theme.accent)
                    }
                    .buttonStyle(.plain)
                }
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
                SelectableTextView(
                    plainText: code,
                    font: .monospacedSystemFont(ofSize: 13.5, weight: .regular),
                    color: Theme.ink,
                    lineSpacing: 3,
                    fillsWidth: false,
                    wrapsLines: false
                )
                .padding(12)
            }
        }
        .background(Theme.codeBlock)
        .clipShape(RoundedRectangle(cornerRadius: 12, style: .continuous))
        .overlay {
            RoundedRectangle(cornerRadius: 12, style: .continuous)
                .strokeBorder(Theme.hairline, lineWidth: 0.8)
        }
        .sheet(isPresented: $previewing) {
            InlineWebPreviewSheet(
                title: normalizedLang == "svg" ? "SVG 预览" : "HTML 交互预览",
                code: code,
                isSVG: normalizedLang == "svg"
            )
        }
    }
}
