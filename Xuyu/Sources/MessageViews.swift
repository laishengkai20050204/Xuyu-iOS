import SwiftUI

struct MessageRow: View, Equatable {
    let message: ChatMessage
    let isLast: Bool
    let isStopping: Bool
    var animateLaunch: Bool = false
    var isHighlighted: Bool = false
    var onRetry: (() -> Void)? = nil
    var onEditUserMessage: ((ChatMessage) -> Void)? = nil
    var onRecallQueued: (() -> Void)? = nil
    var onSendQueuedNow: (() -> Void)? = nil

    @Environment(\.textSelectionActions) private var selectionActions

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
                        let isLongText = isLongUserMessage(message.content)
                        Group {
                            if isLongText {
                                VStack(alignment: .leading, spacing: 8) {
                                    Text(String(message.content.prefix(650)))
                                        .font(.system(size: 15.5))
                                        .foregroundStyle(Theme.ink)
                                        .lineSpacing(3)
                                        .lineLimit(10)
                                        .multilineTextAlignment(.leading)

                                    Rectangle()
                                        .fill(Theme.hairline)
                                        .frame(height: 0.6)

                                    HStack(spacing: 6) {
                                        Image(systemName: "doc.text")
                                            .font(.system(size: 11.5, weight: .medium))
                                            .foregroundStyle(Theme.secondaryInk)
                                        Text("长文本 · 共 \(formatCharCount(message.content.count)) 字")
                                            .font(.system(size: 12, weight: .medium))
                                            .foregroundStyle(Theme.secondaryInk)
                                            .monospacedDigit()
                                        Spacer(minLength: 8)
                                        HStack(spacing: 3) {
                                            Text("查看全文")
                                                .font(.system(size: 12, weight: .semibold))
                                            Image(systemName: "chevron.right")
                                                .font(.system(size: 10, weight: .semibold))
                                        }
                                        .foregroundStyle(Theme.ink)
                                    }
                                }
                                .padding(.horizontal, 14)
                                .padding(.vertical, 11)
                                .onTapGesture {
                                    Haptics.tap()
                                    selectionActions.onSelectText?(message.content)
                                }
                            } else {
                                Text(message.content)
                                    .font(.system(size: 16))
                                    .foregroundStyle(Theme.ink)
                                    .lineSpacing(3)
                                    .padding(.horizontal, 15)
                                    .padding(.vertical, 10)
                            }
                        }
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
                        .contentShape(RoundedRectangle(cornerRadius: 20, style: .continuous))
                        .contextMenu {
                                Button {
                                    UIPasteboard.general.string = message.content
                                    Haptics.success()
                                } label: { Label("复制", systemImage: "doc.on.doc") }

                                if let onSelectText = selectionActions.onSelectText {
                                    Button {
                                        Haptics.tap()
                                        onSelectText(message.content)
                                    } label: { Label("选择文字", systemImage: "text.cursor") }
                                }

                                if let onQuote = selectionActions.onQuote {
                                    Button {
                                        Haptics.tap()
                                        onQuote(message.content)
                                    } label: { Label("引用", systemImage: "quote.opening") }
                                }

                                if let onSideChat = selectionActions.onSideChat {
                                    Button {
                                        Haptics.tap()
                                        onSideChat(message.content)
                                    } label: { Label("临时追问", systemImage: "bubble.left.and.text.bubble.right") }
                                }

                                if let onEditUserMessage {
                                    Divider()
                                    Button {
                                        Haptics.tap()
                                        onEditUserMessage(message)
                                    } label: { Label("编辑并重发", systemImage: "pencil") }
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
                AssistantBody(
                    message: message,
                    stopping: isStopping,
                    onRetry: isLast ? onRetry : nil,
                    onRecallQueued: onRecallQueued,
                    onSendQueuedNow: onSendQueuedNow
                )

                if !message.isActive && (!copyText.isEmpty || !message.artifacts.isEmpty || message.status == "error" || message.status == "stopped") {
                    MessageActions(
                        text: copyText,
                        meta: message.stats?.summary,
                        onSelectText: (!copyText.isEmpty && selectionActions.onSelectText != nil) ? {
                            selectionActions.onSelectText?(copyText)
                        } : nil,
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

    private func isLongUserMessage(_ text: String) -> Bool {
        if text.count > 1_200 { return true }
        var newlines = 0
        for ch in text {
            if ch == "\n" {
                newlines += 1
                if newlines > 18 { return true }
            }
        }
        return false
    }

    private func formatCharCount(_ count: Int) -> String {
        if count >= 10_000 {
            return String(format: "%.1fk", Double(count) / 1000.0)
        }
        return "\(count)"
    }
}

struct MessageActions: View {
    let text: String
    var meta: String? = nil
    var onSelectText: (() -> Void)? = nil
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

            if let onSelectText, !text.isEmpty {
                Button {
                    Haptics.tap()
                    onSelectText()
                } label: {
                    Image(systemName: "text.cursor")
                        .font(.system(size: 13, weight: .medium))
                        .foregroundStyle(Theme.tertiaryInk)
                        .padding(.vertical, 4)
                        .padding(.horizontal, 4)
                        .contentShape(Rectangle())
                }
                .accessibilityLabel("选择文字")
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

/// Claude App 风格正文：默认将所有思考与工具调用收束在顶部的单行 L Logo 状态栏内，
/// 用户轻点即可按真实发生顺序展开查看完整思维链（支持再点单个工具查看原始入参/输出）。
struct AssistantBody: View {
    let message: ChatMessage
    var stopping: Bool = false
    var onRetry: (() -> Void)? = nil
    var onRecallQueued: (() -> Void)? = nil
    var onSendQueuedNow: (() -> Void)? = nil

    @Environment(\.textSelectionActions) private var selectionActions
    @State private var showTraceSheet = false

    private var blocks: [TraceBlock] {
        TraceBlock.group(message.effectiveTrace)
    }

    private var liveLabel: String {
        if stopping { return "正在停止…" }
        if let label = message.progress?.label, !label.isEmpty { return label }
        return message.status == "queued" ? "排队中…" : "正在思考…"
    }

    private var liveStepCount: Int {
        let reported = message.progress?.stepCount ?? 0
        if reported > 0 { return reported }
        return blocks.reduce(0) { acc, b in
            if case .steps(_, let list) = b { return acc + list.count }
            return acc
        }
    }

    private func finishedSummary(for traceBlocks: [TraceBlock]) -> String {
        var hasThinking = false
        var totalSteps = 0
        var failedSteps = 0
        for b in traceBlocks {
            switch b {
            case .thinking:
                hasThinking = true
            case .steps(_, let list):
                totalSteps += list.count
                failedSteps += list.filter(\.failed).count
            case .note:
                break
            }
        }
        let failSuffix = failedSteps > 0 ? "（\(failedSteps) 个出错）" : ""
        if hasThinking && totalSteps > 0 {
            return "已思考 · 使用了 \(totalSteps) 个工具" + failSuffix
        }
        if totalSteps > 0 {
            return "使用了 \(totalSteps) 个工具" + failSuffix
        }
        if hasThinking {
            if let ms = message.stats?.durationMs, ms >= 1000 {
                return "已思考 \(Int((Double(ms) / 1000.0).rounded())) 秒"
            }
            return "已思考"
        }
        return "查看执行过程"
    }

    var body: some View {
        let traceBlocks = blocks
        let showHeader = message.isActive || !traceBlocks.isEmpty

        VStack(alignment: .leading, spacing: 11) {
            // 1. 统一的 L Logo 思维链入口（点击弹出独立小卡片查看完整思考、工具步骤与消耗）
            if showHeader {
                VStack(alignment: .leading, spacing: 8) {
                    HStack(spacing: 8) {
                        Button {
                            Haptics.tap()
                            showTraceSheet = true
                        } label: {
                            HStack(spacing: 8) {
                                Mascot(size: message.isActive ? 16 : 14, active: message.isActive)
                                Text(message.isActive ? liveLabel : finishedSummary(for: traceBlocks))
                                    .font(.system(size: 13.5, weight: .medium))
                                    .foregroundStyle(message.isActive ? Theme.ink : Theme.secondaryInk)
                                    .lineLimit(1)
                                    .truncationMode(.middle)
                                    .shimmer(message.isActive)
                                if message.isActive && liveStepCount > 0 {
                                    Text("\(liveStepCount) 步")
                                        .font(.system(size: 11.5))
                                        .foregroundStyle(Theme.tertiaryInk)
                                        .monospacedDigit()
                                }
                                Spacer(minLength: 4)
                                Image(systemName: "chevron.right")
                                    .font(.system(size: 10, weight: .semibold))
                                    .foregroundStyle(Theme.tertiaryInk)
                            }
                            .padding(.horizontal, message.isActive ? 12 : 2)
                            .padding(.vertical, message.isActive ? 9 : 3)
                            .background {
                                if message.isActive {
                                    RoundedRectangle(cornerRadius: 13, style: .continuous)
                                        .fill(Theme.surfaceSubtle.opacity(0.65))
                                        .overlay {
                                            RoundedRectangle(cornerRadius: 13, style: .continuous)
                                                .strokeBorder(Theme.hairline, lineWidth: 0.7)
                                        }
                                }
                            }
                            .contentShape(Rectangle())
                        }
                        .buttonStyle(.plain)
                        .accessibilityLabel("查看思考与工具卡片")
                    }

                    if message.status == "queued" && (onSendQueuedNow != nil || onRecallQueued != nil) {
                        HStack(spacing: 8) {
                            if let onSendQueuedNow {
                                Button {
                                    onSendQueuedNow()
                                } label: {
                                    HStack(spacing: 4) {
                                        Image(systemName: "bolt.fill")
                                            .font(.system(size: 10.5, weight: .semibold))
                                        Text("直接发送")
                                            .font(.system(size: 12, weight: .medium))
                                    }
                                    .foregroundStyle(Theme.ink)
                                    .padding(.horizontal, 10)
                                    .padding(.vertical, 5)
                                    .background(Theme.surfaceSubtle, in: Capsule())
                                    .overlay {
                                        Capsule().strokeBorder(Theme.hairline, lineWidth: 0.7)
                                    }
                                }
                                .buttonStyle(PressableStyle(scale: 0.96))
                            }

                            if let onRecallQueued {
                                Button {
                                    onRecallQueued()
                                } label: {
                                    HStack(spacing: 4) {
                                        Image(systemName: "arrow.uturn.backward")
                                            .font(.system(size: 10.5, weight: .semibold))
                                        Text("撤回")
                                            .font(.system(size: 12, weight: .medium))
                                    }
                                    .foregroundStyle(Theme.secondaryInk)
                                    .padding(.horizontal, 10)
                                    .padding(.vertical, 5)
                                    .background(Theme.surface.opacity(0.7), in: Capsule())
                                    .overlay {
                                        Capsule().strokeBorder(Theme.hairline, lineWidth: 0.7)
                                    }
                                }
                                .buttonStyle(PressableStyle(scale: 0.96))
                            }
                            Spacer(minLength: 0)
                        }
                        .padding(.leading, 2)
                    }
                }
                .sheet(isPresented: $showTraceSheet) {
                    TraceDetailSheet(
                        message: message,
                        blocks: traceBlocks,
                        title: message.isActive ? liveLabel : finishedSummary(for: traceBlocks)
                    )
                    .presentationDetents([.medium, .large])
                    .presentationDragIndicator(.visible)
                    .presentationCornerRadius(28)
                }
            }

            // 2. 完成后一次性渲染最终 Markdown 正文
            if !message.isActive {
                let content = message.content.hiddenStripped
                if !content.isEmpty {
                    MarkdownText(text: content)
                        .equatable()
                        .contentShape(Rectangle())
                        .contextMenu {
                            Button {
                                UIPasteboard.general.string = content
                                Haptics.success()
                            } label: { Label("复制", systemImage: "doc.on.doc") }

                            if let onSelectText = selectionActions.onSelectText {
                                Button {
                                    Haptics.tap()
                                    onSelectText(content)
                                } label: { Label("选择文字", systemImage: "text.cursor") }
                            }

                            if let onQuote = selectionActions.onQuote {
                                Button {
                                    Haptics.tap()
                                    onQuote(content)
                                } label: { Label("引用", systemImage: "quote.opening") }
                            }

                            if let onSideChat = selectionActions.onSideChat {
                                Button {
                                    Haptics.tap()
                                    onSideChat(content)
                                } label: { Label("临时追问", systemImage: "bubble.left.and.text.bubble.right") }
                            }

                            if let onRetry {
                                Divider()
                                Button {
                                    Haptics.tap()
                                    onRetry()
                                } label: { Label("重新生成", systemImage: "arrow.clockwise") }
                            }
                        }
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

            // 5. 异常或停止提示
            if !message.isActive {
                if let err = message.errorText, !err.isEmpty {
                    HStack(alignment: .top, spacing: 8) {
                        Image(systemName: "exclamationmark.triangle.fill")
                            .font(.footnote)
                            .foregroundStyle(Theme.destructive)
                            .padding(.top, 2)
                        Text(err)
                            .font(.callout)
                            .foregroundStyle(Theme.destructive)
                            .textSelection(.enabled)
                    }
                    .padding(12)
                    .frame(maxWidth: .infinity, alignment: .leading)
                    .background(Theme.destructive.opacity(0.08), in: RoundedRectangle(cornerRadius: 12, style: .continuous))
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
        .animation(.easeOut(duration: 0.22), value: message.isActive)
    }
}

/// 独立弹出式思考与工具调用卡片（Obsidian & Ivory 编辑风重构版）
private struct TraceDetailSheet: View {
    let message: ChatMessage
    let blocks: [TraceBlock]
    let title: String

    @Environment(\.dismiss) private var dismiss

    private var subtitleText: String {
        var parts: [String] = []
        let raw = message.stats?.model ?? message.model ?? ""
        if !raw.isEmpty {
            parts.append(ModelNameFormatter.compactPillName(for: raw, fallbackLabel: raw))
        }
        if message.isActive {
            parts.append(title)
        } else {
            let stepCount = blocks.reduce(0) { acc, b in
                if case .steps(_, let list) = b { return acc + list.count }
                return acc
            }
            let thoughtCount = blocks.reduce(0) { acc, b in
                if case .thinking = b { return acc + 1 }
                return acc
            }
            if thoughtCount > 0 { parts.append("\(thoughtCount) 段思考") }
            if stepCount > 0 { parts.append("\(stepCount) 次工具调用") }
            if thoughtCount == 0 && stepCount == 0 { parts.append(title) }
        }
        return parts.joined(separator: " · ")
    }

    private var statItems: [(label: String, value: String)] {
        guard let s = message.stats else { return [] }
        var items: [(String, String)] = []
        if let ms = s.durationMs, ms > 0 {
            items.append(("耗时", String(format: "%.1fs", Double(ms) / 1000.0)))
        }
        if let t = s.turns, t > 0 {
            items.append(("轮次", "\(t)"))
        }
        if s.totalTokens > 0 {
            items.append(("Token", fmtTokens(s.totalTokens)))
        }
        if let cost = s.costLabel {
            items.append(("费用", cost))
        }
        return items
    }

    private func fmtTokens(_ n: Int) -> String {
        if n >= 1_000_000 { return String(format: "%.2fM", Double(n) / 1_000_000.0) }
        if n >= 1_000 { return String(format: "%.1fk", Double(n) / 1_000.0) }
        return "\(n)"
    }

    var body: some View {
        VStack(spacing: 0) {
            // 极简顶部标题区
            HStack(alignment: .center, spacing: 12) {
                Mascot(size: 20, active: message.isActive)
                VStack(alignment: .leading, spacing: 3) {
                    Text(message.isActive ? "正在思考" : "思考过程")
                        .font(.system(size: 17.5, weight: .semibold))
                        .foregroundStyle(Theme.ink)
                        .lineLimit(1)
                    if !subtitleText.isEmpty {
                        Text(subtitleText)
                            .font(.system(size: 12.5))
                            .foregroundStyle(Theme.secondaryInk)
                            .lineLimit(1)
                    }
                }
                Spacer(minLength: 8)
                Button {
                    Haptics.soft()
                    dismiss()
                } label: {
                    Image(systemName: "xmark")
                        .font(.system(size: 11.5, weight: .semibold))
                        .foregroundStyle(Theme.secondaryInk)
                        .frame(width: 28, height: 28)
                        .background(Theme.surfaceSubtle, in: Circle())
                }
                .buttonStyle(.plain)
                .accessibilityLabel("关闭")
            }
            .padding(.horizontal, 20)
            .padding(.top, 20)
            .padding(.bottom, 14)

            // 统计摘要卡片（单层细线分栏，替代杂乱横向胶囊）
            let stats = statItems
            if !stats.isEmpty {
                HStack(spacing: 0) {
                    ForEach(Array(stats.enumerated()), id: \.offset) { idx, item in
                        if idx > 0 {
                            Rectangle()
                                .fill(Theme.hairline)
                                .frame(width: 0.6, height: 26)
                        }
                        VStack(spacing: 3) {
                            Text(item.label)
                                .font(.system(size: 10.5, weight: .medium))
                                .foregroundStyle(Theme.tertiaryInk)
                            Text(item.value)
                                .font(.system(size: 13.5, weight: .semibold))
                                .foregroundStyle(Theme.ink)
                                .monospacedDigit()
                                .lineLimit(1)
                                .minimumScaleFactor(0.85)
                        }
                        .frame(maxWidth: .infinity)
                    }
                }
                .padding(.vertical, 11)
                .background(Theme.surface, in: RoundedRectangle(cornerRadius: 14, style: .continuous))
                .overlay {
                    RoundedRectangle(cornerRadius: 14, style: .continuous)
                        .strokeBorder(Theme.hairline, lineWidth: 0.6)
                }
                .padding(.horizontal, 20)
                .padding(.bottom, 8)
            }

            // 正文滚动时间线（留白充足，无硬分割线与粗左竖条）
            ScrollView {
                TraceChainView(blocks: blocks, isActive: message.isActive)
                    .padding(.horizontal, 20)
                    .padding(.top, 10)
                    .padding(.bottom, 28)
                    .frame(maxWidth: .infinity, alignment: .leading)
            }
        }
        .background(Theme.background.ignoresSafeArea())
    }
}

/// 展开后的完整思维链（思考为干净编辑风正文，工具步骤聚合在单层细线分组卡片内）
private struct TraceChainView: View {
    let blocks: [TraceBlock]
    let isActive: Bool

    var body: some View {
        VStack(alignment: .leading, spacing: 18) {
            if blocks.isEmpty {
                VStack(spacing: 10) {
                    Spacer(minLength: 40)
                    Mascot(size: 24, active: isActive)
                    Text("正在整理思路…")
                        .font(.system(size: 13.5))
                        .foregroundStyle(Theme.tertiaryInk)
                }
                .frame(maxWidth: .infinity)
            } else {
                ForEach(blocks) { block in
                    let isLatest = (block.id == blocks.last?.id)
                    switch block {
                    case .thinking(_, let text):
                        let streaming = isActive && isLatest
                        VStack(alignment: .leading, spacing: 7) {
                            HStack(spacing: 6) {
                                Circle()
                                    .fill(streaming ? Theme.accent : Theme.tertiaryInk.opacity(0.55))
                                    .frame(width: 5, height: 5)
                                Text(streaming ? "正在思考…" : "思考")
                                    .font(.system(size: 11.5, weight: .medium))
                                    .foregroundStyle(Theme.tertiaryInk)
                                    .shimmer(streaming)
                            }
                            Text(text)
                                .font(.system(size: 14.5))
                                .foregroundStyle(Theme.ink.opacity(0.86))
                                .lineSpacing(5.5)
                                .textSelection(.enabled)
                                .frame(maxWidth: .infinity, alignment: .leading)
                        }

                    case .steps(_, let list):
                        VStack(alignment: .leading, spacing: 0) {
                            ForEach(Array(list.enumerated()), id: \.element.id) { idx, step in
                                if idx > 0 {
                                    Rectangle()
                                        .fill(Theme.hairline)
                                        .frame(height: 0.5)
                                        .padding(.leading, 50)
                                }
                                StepRow(step: step)
                            }
                        }
                        .background(Theme.surface, in: RoundedRectangle(cornerRadius: 16, style: .continuous))
                        .clipShape(RoundedRectangle(cornerRadius: 16, style: .continuous))
                        .overlay {
                            RoundedRectangle(cornerRadius: 16, style: .continuous)
                                .strokeBorder(Theme.hairline, lineWidth: 0.6)
                        }

                    case .note(_, let text):
                        HStack(spacing: 8) {
                            Image(systemName: "arrow.turn.down.right")
                                .font(.system(size: 11.5, weight: .medium))
                                .foregroundStyle(Theme.tertiaryInk)
                            Text(text)
                                .font(.system(size: 13))
                                .foregroundStyle(Theme.secondaryInk)
                                .frame(maxWidth: .infinity, alignment: .leading)
                        }
                        .padding(.horizontal, 12)
                        .padding(.vertical, 9)
                        .background(Theme.surfaceSubtle.opacity(0.7), in: RoundedRectangle(cornerRadius: 12, style: .continuous))
                    }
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
        case "mcp__xuyu__save_memory", "save_memory": return "保存记忆"
        case "mcp__xuyu__delete_memory", "delete_memory": return "遗忘记忆"
        case "mcp__xuyu__search_memory", "search_memory": return "检索记忆"
        default:
            if name.hasPrefix("mcp__") {
                return name.components(separatedBy: "__").last ?? name
            }
            return name
        }
    }
}

// MARK: - 工具步骤样式与单行详情（点击展开原始入参/输出）

struct StepRow: View {
    let step: ToolStep
    @State private var open = false

    private var hasInputDetail: Bool {
        !step.input.isEmpty && step.input != step.detail
    }

    private var hasLongDetail: Bool {
        step.detail.count > 36 || step.detail.contains("\n")
    }

    private var hasResultDetail: Bool {
        guard let r = step.result else { return false }
        return !r.isEmpty
    }

    private var hasExpandableDetail: Bool {
        hasInputDetail || hasResultDetail || hasLongDetail
    }

    var body: some View {
        VStack(alignment: .leading, spacing: 0) {
            Button {
                guard hasExpandableDetail else { return }
                Haptics.selection()
                withAnimation(.snappy(duration: 0.22)) { open.toggle() }
            } label: {
                HStack(alignment: .top, spacing: 10) {
                    ZStack {
                        RoundedRectangle(cornerRadius: 8, style: .continuous)
                            .fill(step.failed ? Theme.destructive.opacity(0.12) : Theme.surfaceSubtle)
                        Image(systemName: ToolStyle.icon(step.name))
                            .font(.system(size: 12.5, weight: .medium))
                            .foregroundStyle(step.failed ? Theme.destructive : (step.running ? Theme.accent : Theme.ink.opacity(0.8)))
                    }
                    .frame(width: 28, height: 28)
                    .padding(.top, 1)

                    VStack(alignment: .leading, spacing: 2) {
                        HStack(spacing: 6) {
                            Text(ToolStyle.label(step.name))
                                .font(.system(size: 14, weight: .medium))
                                .foregroundStyle(Theme.ink)
                                .lineLimit(1)
                            if step.sub {
                                Text("子任务")
                                    .font(.system(size: 10, weight: .medium))
                                    .foregroundStyle(Theme.secondaryInk)
                                    .padding(.horizontal, 5.5)
                                    .padding(.vertical, 1.5)
                                    .background(Theme.surfaceSubtle, in: Capsule())
                            }
                        }
                        if !step.detail.isEmpty {
                            Text(step.detail)
                                .font(.system(size: 12, design: .monospaced))
                                .foregroundStyle(Theme.secondaryInk)
                                .lineLimit(open ? 3 : 1)
                                .truncationMode(.middle)
                        }
                    }

                    Spacer(minLength: 6)

                    HStack(spacing: 6) {
                        if step.running {
                            ProgressView().controlSize(.mini).tint(Theme.accent)
                        } else if step.failed {
                            Image(systemName: "xmark.circle.fill")
                                .font(.system(size: 13))
                                .foregroundStyle(Theme.destructive)
                        } else {
                            Image(systemName: "checkmark")
                                .font(.system(size: 10.5, weight: .semibold))
                                .foregroundStyle(Theme.tertiaryInk)
                        }

                        if hasExpandableDetail {
                            Image(systemName: "chevron.down")
                                .font(.system(size: 9.5, weight: .semibold))
                                .foregroundStyle(Theme.tertiaryInk)
                                .rotationEffect(.degrees(open ? 180 : 0))
                        }
                    }
                    .padding(.top, 6)
                }
                .padding(.horizontal, 12)
                .padding(.vertical, 10)
                .contentShape(Rectangle())
            }
            .buttonStyle(.plain)

            if open && hasExpandableDetail {
                VStack(alignment: .leading, spacing: 10) {
                    if hasInputDetail {
                        StepCodeSection(title: "输入", content: step.input, tint: Theme.secondaryInk)
                    } else if hasLongDetail {
                        StepCodeSection(title: "参数", content: step.detail, tint: Theme.secondaryInk)
                    }
                    if let r = step.result, !r.isEmpty {
                        StepCodeSection(
                            title: step.failed ? "错误输出" : "输出",
                            content: r,
                            tint: step.failed ? Theme.destructive : Theme.secondaryInk
                        )
                    }
                }
                .padding(.horizontal, 12)
                .padding(.bottom, 12)
                .transition(.opacity)
            }
        }
        .clipped()
    }
}

private struct StepCodeSection: View {
    let title: String
    let content: String
    let tint: Color

    @State private var copied = false

    private var displayContent: String {
        content.count > 2_000 ? String(content.prefix(2_000)) + "\n…" : content
    }

    private var isScrollable: Bool {
        displayContent.count > 420 || displayContent.components(separatedBy: "\n").count > 10
    }

    var body: some View {
        VStack(alignment: .leading, spacing: 5) {
            HStack {
                Text(title)
                    .font(.system(size: 10.5, weight: .semibold))
                    .foregroundStyle(Theme.tertiaryInk)
                Spacer()
                Button {
                    UIPasteboard.general.string = content
                    Haptics.soft()
                    copied = true
                    Task { @MainActor in
                        try? await Task.sleep(nanoseconds: 1_200_000_000)
                        copied = false
                    }
                } label: {
                    Image(systemName: copied ? "checkmark" : "doc.on.doc")
                        .font(.system(size: 10.5, weight: .medium))
                        .foregroundStyle(copied ? Theme.ink : Theme.tertiaryInk)
                        .frame(width: 22, height: 22)
                        .contentShape(Rectangle())
                }
                .buttonStyle(.plain)
                .accessibilityLabel("复制\(title)")
            }

            Group {
                if isScrollable {
                    ScrollView(.vertical) {
                        codeText
                    }
                    .frame(maxHeight: 220)
                } else {
                    codeText
                }
            }
            .background(Theme.codeBlock, in: RoundedRectangle(cornerRadius: 10, style: .continuous))
            .clipShape(RoundedRectangle(cornerRadius: 10, style: .continuous))
            .overlay {
                RoundedRectangle(cornerRadius: 10, style: .continuous)
                    .strokeBorder(Theme.hairline, lineWidth: 0.5)
            }
        }
    }

    private var codeText: some View {
        Text(displayContent)
            .font(.system(size: 11.5, design: .monospaced))
            .foregroundStyle(tint)
            .textSelection(.enabled)
            .fixedSize(horizontal: false, vertical: true)
            .frame(maxWidth: .infinity, alignment: .leading)
            .padding(10)
    }
}

