import SwiftUI
import UIKit

// MARK: - 高可读性 Markdown 渲染（标题、GFM 表格、引用、分割线、代码块、行内代码着色）

// MARK: - Markdown 分块解析缓存（避免长回复重绘时重复正则切块）

private final class MarkdownBlockBox: NSObject {
    let blocks: [MarkdownText.Block]
    init(_ blocks: [MarkdownText.Block]) { self.blocks = blocks }
}

private enum MarkdownBlockCache {
    private static let cache: NSCache<NSString, MarkdownBlockBox> = {
        let c = NSCache<NSString, MarkdownBlockBox>()
        c.countLimit = 150
        c.totalCostLimit = 2 * 1024 * 1024
        return c
    }()

    static func blocks(for text: String, parse: (String) -> [MarkdownText.Block]) -> [MarkdownText.Block] {
        let key = text as NSString
        if let hit = cache.object(forKey: key) {
            return hit.blocks
        }
        let parsed = parse(text)
        cache.setObject(MarkdownBlockBox(parsed), forKey: key, cost: text.utf8.count)
        return parsed
    }
}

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
        MarkdownBlockCache.blocks(for: text, parse: Self.parseBlocks)
    }

    private static func parseBlocks(_ text: String) -> [Block] {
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
