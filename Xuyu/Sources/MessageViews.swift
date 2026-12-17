import SwiftUI

struct MessageRow: View {
    @EnvironmentObject private var store: ChatStore
    @EnvironmentObject private var settings: SettingsStore

    let message: ChatMessage
    let isLast: Bool
    let isStreaming: Bool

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
                    .contextMenu { menuItems }
            }
        } else {
            VStack(alignment: .leading, spacing: 6) {
                AssistantCard(message: message, isStreaming: isStreaming)
                    .contextMenu { menuItems }
                if isLast && !store.isStreaming && !message.content.isEmpty {
                    MessageActions(message: message) {
                        store.regenerate(config: settings.config)
                    }
                    .padding(.leading, 8)
                    .transition(.opacity.combined(with: .move(edge: .top)))
                }
            }
            .animation(.spring(response: 0.4, dampingFraction: 0.85), value: store.isStreaming)
        }
    }

    @ViewBuilder
    private var menuItems: some View {
        Button {
            UIPasteboard.general.string = message.content.hiddenStripped
        } label: { Label("复制", systemImage: "doc.on.doc") }
        if message.role == .assistant && isLast && !store.isStreaming {
            Button {
                store.regenerate(config: settings.config)
            } label: { Label("重新生成", systemImage: "arrow.clockwise") }
        }
        if !store.isStreaming {
            Button(role: .destructive) {
                store.deleteMessage(message.id)
            } label: { Label("删除", systemImage: "trash") }
        }
    }
}

/// 最后一条回复下面的小按钮：复制、重新生成。
struct MessageActions: View {
    let message: ChatMessage
    let regenerate: () -> Void
    @State private var copied = false

    var body: some View {
        HStack(spacing: 2) {
            Button {
                UIPasteboard.general.string = message.content.hiddenStripped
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
            Button {
                Haptics.tap()
                regenerate()
            } label: {
                Image(systemName: "arrow.clockwise")
                    .frame(width: 34, height: 30)
                    .contentShape(Rectangle())
            }
            .accessibilityLabel("重新生成")
        }
        .font(.system(size: 14, weight: .medium))
        .foregroundStyle(.secondary)
        .buttonStyle(PressableStyle(scale: 0.85))
    }
}

struct AssistantCard: View {
    let message: ChatMessage
    let isStreaming: Bool
    @State private var showReasoning = false

    private var shape: RoundedRectangle { RoundedRectangle(cornerRadius: 26, style: .continuous) }

    var body: some View {
        VStack(alignment: .leading, spacing: 10) {
            if let r = message.reasoning, !r.isEmpty {
                ReasoningView(text: r,
                              thinking: isStreaming && message.content.isEmpty,
                              expanded: $showReasoning)
            }

            if message.content.isEmpty && message.errorText == nil {
                TypingDots()
                    .padding(.vertical, 6)
                    .transition(.opacity)
            } else if !message.content.isEmpty {
                MarkdownText(text: message.content)
                    .transition(.opacity)
            }

            if let err = message.errorText {
                Label(err, systemImage: "exclamationmark.triangle.fill")
                    .font(.callout)
                    .foregroundStyle(.red)
                    .textSelection(.enabled)
            }
        }
        .animation(.easeOut(duration: 0.25), value: message.content.isEmpty)
        .padding(.horizontal, 18)
        .padding(.vertical, 15)
        .frame(maxWidth: .infinity, alignment: .leading)
        .background(Theme.assistantCard, in: shape)
        .overlay {
            if isStreaming {
                StreamingGlow(shape: shape)
                    .transition(.opacity)
            }
        }
        .animation(.easeInOut(duration: 0.5), value: isStreaming)
    }
}

/// 思考过程：可以展开收起，思考中时文字上有一道光扫过。
struct ReasoningView: View {
    let text: String
    let thinking: Bool
    @Binding var expanded: Bool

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
