import SwiftUI

// MARK: - 轻量原生 LaTeX 数学公式渲染（零依赖、120fps 滚动、支持行内 $...$ 与块级 $$...$$ 分式排版）

enum MathFormatter {
    private static let symbols: [(String, String)] = [
        // 希腊字母（先长后短，防止前缀误替换）
        ("\\varepsilon", "ε"), ("\\vartheta", "ϑ"), ("\\varrho", "ϱ"), ("\\varphi", "φ"),
        ("\\varsigma", "ς"), ("\\epsilon", "ε"), ("\\upsilon", "υ"), ("\\omicron", "ο"),
        ("\\Upsilon", "Υ"), ("\\lambda", "λ"), ("\\Lambda", "Λ"), ("\\sigma", "σ"),
        ("\\Sigma", "Σ"), ("\\omega", "ω"), ("\\Omega", "Ω"), ("\\alpha", "α"),
        ("\\gamma", "γ"), ("\\Gamma", "Γ"), ("\\delta", "δ"), ("\\Delta", "Δ"),
        ("\\theta", "θ"), ("\\Theta", "Θ"), ("\\kappa", "κ"), ("\\beta", "β"),
        ("\\zeta", "ζ"), ("\\iota", "ι"), ("\\eta", "η"), ("\\rho", "ρ"),
        ("\\tau", "τ"), ("\\phi", "φ"), ("\\Phi", "Φ"), ("\\chi", "χ"),
        ("\\psi", "ψ"), ("\\Psi", "Ψ"), ("\\mu", "μ"), ("\\nu", "ν"),
        ("\\xi", "ξ"), ("\\Xi", "Ξ"), ("\\pi", "π"), ("\\Pi", "Π"),
        // 运算与关系符
        ("\\Longleftrightarrow", "⟺"), ("\\longrightarrow", "⟶"), ("\\longleftarrow", "⟵"),
        ("\\Leftrightarrow", "⇔"), ("\\leftrightarrow", "↔"), ("\\Rightarrow", "⇒"),
        ("\\Leftarrow", "⇐"), ("\\rightarrow", "→"), ("\\leftarrow", "←"),
        ("\\mapsto", "↦"), ("\\to", "→"),
        ("\\therefore", "∴"), ("\\because", "∵"), ("\\emptyset", "∅"), ("\\varnothing", "∅"),
        ("\\subseteq", "⊆"), ("\\supseteq", "⊇"), ("\\subset", "⊂"), ("\\supset", "⊃"),
        ("\\approx", "≈"), ("\\propto", "∝"), ("\\partial", "∂"), ("\\nabla", "∇"),
        ("\\infty", "∞"), ("\\equiv", "≡"), ("\\notin", "∉"), ("\\forall", "∀"),
        ("\\exists", "∃"), ("\\times", "×"), ("\\cdots", "⋯"), ("\\ldots", "…"),
        ("\\vdots", "⋮"), ("\\ddots", "⋱"), ("\\dots", "…"), ("\\angle", "∠"),
        ("\\parallel", "∥"), ("\\degree", "°"), ("\\circ", "°"),
        ("\\simeq", "≃"), ("\\cong", "≅"), ("\\perp", "⊥"), ("\\prod", "∏"),
        ("\\iint", "∬"), ("\\iiint", "∭"), ("\\oint", "∮"), ("\\int", "∫"),
        ("\\sum", "∑"), ("\\div", "÷"), ("\\cdot", "·"), ("\\leq", "≤"),
        ("\\geq", "≥"), ("\\neq", "≠"), ("\\sim", "∼"), ("\\cup", "∪"),
        ("\\cap", "∩"), ("\\neg", "¬"), ("\\land", "∧"), ("\\lor", "∨"),
        ("\\pm", "±"), ("\\mp", "∓"), ("\\le", "≤"), ("\\ge", "≥"),
        ("\\ne", "≠"), ("\\in", "∈"), ("\\ll", "≪"), ("\\gg", "≫"),
        // 常见函数名保持正体可读
        ("\\lim", "lim"), ("\\log", "log"), ("\\ln", "ln"), ("\\exp", "exp"),
        ("\\sin", "sin"), ("\\cos", "cos"), ("\\tan", "tan"), ("\\cot", "cot"),
        ("\\sec", "sec"), ("\\csc", "csc"), ("\\arcsin", "arcsin"), ("\\arccos", "arccos"),
        ("\\arctan", "arctan"), ("\\max", "max"), ("\\min", "min"), ("\\arg", "arg"),
        ("\\det", "det"), ("\\mod", "mod"), ("\\gcd", "gcd"), ("\\Pr", "Pr"),
        // 空白控制符
        ("\\qquad", "  "), ("\\quad", " "), ("\\;", " "), ("\\:", " "), ("\\,", " "), ("\\!", ""),
        ("\\left", ""), ("\\right", ""), ("\\displaystyle", ""), ("\\textstyle", ""),
        ("\\{", "{"), ("\\}", "}"), ("\\%", "%"),
    ]

    private static let blackboard: [Character: String] = [
        "R": "ℝ", "N": "ℕ", "Z": "ℤ", "Q": "ℚ", "C": "ℂ", "E": "𝔼", "P": "ℙ", "H": "ℍ",
    ]

    private static let superscripts: [Character: Character] = [
        "0": "⁰", "1": "¹", "2": "²", "3": "³", "4": "⁴",
        "5": "⁵", "6": "⁶", "7": "⁷", "8": "⁸", "9": "⁹",
        "+": "⁺", "-": "⁻", "=": "⁼", "(": "⁽", ")": "⁾",
        "n": "ⁿ", "i": "ⁱ", "T": "ᵀ", "k": "ᵏ", "x": "ˣ",
    ]

    private static let subscripts: [Character: Character] = [
        "0": "₀", "1": "₁", "2": "₂", "3": "₃", "4": "₄",
        "5": "₅", "6": "₆", "7": "₇", "8": "₈", "9": "₉",
        "+": "₊", "-": "₋", "=": "₌", "(": "₍", ")": "₎",
        "a": "ₐ", "e": "ₑ", "h": "ₕ", "i": "ᵢ", "j": "ⱼ",
        "k": "ₖ", "l": "ₗ", "m": "ₘ", "n": "ₙ", "o": "ₒ",
        "p": "ₚ", "r": "ᵣ", "s": "ₛ", "t": "ₜ", "u": "ᵤ",
        "v": "ᵥ", "x": "ₓ",
    ]

    /// 将任意 LaTeX 表达式转换为清爽可读的 Unicode 数学排版字符串
    static func format(_ raw: String, inlineFractions: Bool = true) -> String {
        var s = raw.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !s.isEmpty else { return "" }

        // 1. 黑板粗体 \mathbb{R} -> ℝ
        s = replaceBraceCommand(s, command: "\\mathbb") { inner in
            String(inner.map { blackboard[$0].map(String.init) ?? String($0) }.joined())
        }

        // 2. 剥掉纯样式包装命令 \text{...} \mathrm{...} \mathbf{...} 等
        for cmd in ["\\text", "\\textrm", "\\textbf", "\\textit", "\\mathrm", "\\mathbf", "\\mathit", "\\mathcal", "\\boldsymbol", "\\operatorname", "\\boxed"] {
            s = replaceBraceCommand(s, command: cmd) { $0 }
        }

        // 3. 根号 \sqrt{x} -> √(x) 或 √x
        s = replaceBraceCommand(s, command: "\\sqrt") { inner in
            let formatted = format(inner, inlineFractions: true)
            return formatted.count <= 1 ? "√\(formatted)" : "√(\(formatted))"
        }

        // 4. 分式 \frac{a}{b}（行内折叠为 a/b；块级由 MathBlockView 独立做上下堆叠分式）
        if inlineFractions {
            s = replaceFracInline(s)
        }

        // 5. 替换希腊字母与数学符号
        for (cmd, rep) in symbols {
            if s.contains(cmd) {
                s = replaceCommandToken(s, command: cmd, replacement: rep)
            }
        }

        // 6. 上下标转换（^{...} / ^x 与 _{...} / _x）
        s = applyScripts(s, trigger: "^", map: superscripts)
        s = applyScripts(s, trigger: "_", map: subscripts)

        // 7. 清理多余空格与孤立花括号
        s = s.replacingOccurrences(of: "\\\\", with: "\n")
        s = s.replacingOccurrences(of: "  ", with: " ")
        return s.trimmingCharacters(in: .whitespacesAndNewlines)
    }

    /// 预处理 Markdown 行内数学公式（$...$ 与 \(...\)），跳过行内代码块与货币金额（如 $100）
    static func preprocessInlineMath(in input: String) -> String {
        guard input.contains("$") || input.contains("\\(") else { return input }
        // 按行内反引号分段，保证代码片段里的 $ 绝不被误改
        let parts = input.components(separatedBy: "`")
        var rebuilt: [String] = []
        rebuilt.reserveCapacity(parts.count)
        for (i, part) in parts.enumerated() {
            if i % 2 == 1 {
                rebuilt.append(part)
            } else {
                rebuilt.append(transformInlineOutsideCode(part))
            }
        }
        return rebuilt.joined(separator: "`")
    }

    private static func transformInlineOutsideCode(_ s: String) -> String {
        var text = s
        // 先处理 \( ... \)
        if text.contains("\\("),
           let rx = try? NSRegularExpression(pattern: #"\\\((.+?)\\\)"#, options: []) {
            text = applyInlineRegex(rx, to: text)
        }
        // 再处理 $ ... $（避免 $$、避免首尾空格如 "$ 100"，避免纯货币如 "$50"）
        if text.contains("$"),
           let rx = try? NSRegularExpression(pattern: #"(?<!\\)(?<!\$)\$(?!\$)(?!\s)([^\n$]+?)(?<!\s)(?<!\\)\$(?!\$)"#, options: []) {
            text = applyInlineRegex(rx, to: text)
        }
        return text
    }

    private static func applyInlineRegex(_ rx: NSRegularExpression, to text: String) -> String {
        let ns = text as NSString
        let matches = rx.matches(in: text, options: [], range: NSRange(location: 0, length: ns.length))
        guard !matches.isEmpty else { return text }
        var result = ""
        var cursor = 0
        for m in matches {
            let fullRange = m.range
            let innerRange = m.range(at: 1)
            result += ns.substring(with: NSRange(location: cursor, length: fullRange.location - cursor))
            let inner = ns.substring(with: innerRange)
            // 如果像 "$100 和 $200" 这种误跨句匹配（纯数字开头且含中文），跳过
            let looksCurrency = inner.first?.isNumber == true && inner.range(of: #"[\u4e00-\u9fff]"#, options: .regularExpression) != nil
            if looksCurrency {
                result += ns.substring(with: fullRange)
            } else {
                let formatted = format(inner, inlineFractions: true)
                result += formatted
            }
            cursor = fullRange.location + fullRange.length
        }
        result += ns.substring(from: cursor)
        return result
    }

    // MARK: - 块级公式解析为行内片段 + 上下堆叠分式节点

    enum MathNode: Identifiable, Equatable {
        case text(Int, String)
        case fraction(Int, String, String)

        var id: Int {
            switch self {
            case .text(let i, _), .fraction(let i, _, _): return i
            }
        }
    }

    static func parseDisplayNodes(_ raw: String) -> [MathNode] {
        let s = raw.trimmingCharacters(in: .whitespacesAndNewlines)
        var nodes: [MathNode] = []
        var buf = ""
        var idx = s.startIndex

        func flushText() {
            let f = format(buf, inlineFractions: true)
            if !f.isEmpty {
                nodes.append(.text(nodes.count, f))
            }
            buf = ""
        }

        while idx < s.endIndex {
            if s[idx...].hasPrefix("\\frac") || s[idx...].hasPrefix("\\dfrac") || s[idx...].hasPrefix("\\tfrac") {
                let cmdLen = s[idx...].hasPrefix("\\frac") ? 5 : 6
                let afterCmd = s.index(idx, offsetBy: cmdLen)
                if let (num, next1) = extractBraced(s, from: afterCmd),
                   let (den, next2) = extractBraced(s, from: next1) {
                    flushText()
                    nodes.append(.fraction(nodes.count, format(num, inlineFractions: true), format(den, inlineFractions: true)))
                    idx = next2
                    continue
                }
            }
            buf.append(s[idx])
            idx = s.index(after: idx)
        }
        flushText()
        return nodes
    }

    // MARK: - 词法辅助

    private static func extractBraced(_ s: String, from start: String.Index) -> (String, String.Index)? {
        var i = start
        while i < s.endIndex && s[i].isWhitespace {
            i = s.index(after: i)
        }
        guard i < s.endIndex, s[i] == "{" else { return nil }
        i = s.index(after: i)
        let contentStart = i
        var depth = 1
        while i < s.endIndex && depth > 0 {
            let ch = s[i]
            if ch == "\\" {
                i = s.index(after: i)
                if i < s.endIndex { i = s.index(after: i) }
                continue
            }
            if ch == "{" { depth += 1 }
            else if ch == "}" { depth -= 1 }
            if depth > 0 {
                i = s.index(after: i)
            }
        }
        guard depth == 0 else { return nil }
        let inner = String(s[contentStart..<i])
        return (inner, s.index(after: i))
    }

    private static func replaceBraceCommand(_ s: String, command: String, transform: (String) -> String) -> String {
        guard s.contains(command) else { return s }
        var out = ""
        var i = s.startIndex
        while i < s.endIndex {
            if s[i...].hasPrefix(command) {
                let after = s.index(i, offsetBy: command.count)
                if let (inner, next) = extractBraced(s, from: after) {
                    out += transform(inner)
                    i = next
                    continue
                }
            }
            out.append(s[i])
            i = s.index(after: i)
        }
        return out
    }

    private static func replaceFracInline(_ s: String) -> String {
        var cur = s
        for cmd in ["\\dfrac", "\\tfrac", "\\frac"] {
            while cur.contains(cmd) {
                var changed = false
                var out = ""
                var i = cur.startIndex
                while i < cur.endIndex {
                    if cur[i...].hasPrefix(cmd) {
                        let after = cur.index(i, offsetBy: cmd.count)
                        if let (num, next1) = extractBraced(cur, from: after),
                           let (den, next2) = extractBraced(cur, from: next1) {
                            let fn = format(num, inlineFractions: true)
                            let fd = format(den, inlineFractions: true)
                            let left = fn.contains(" ") || fn.contains("+") || fn.contains("-") ? "(\(fn))" : fn
                            let right = fd.contains(" ") || fd.contains("+") || fd.contains("-") ? "(\(fd))" : fd
                            out += "\(left)/\(right)"
                            i = next2
                            changed = true
                            continue
                        }
                    }
                    out.append(cur[i])
                    i = cur.index(after: i)
                }
                cur = out
                if !changed { break }
            }
        }
        return cur
    }

    private static func replaceCommandToken(_ s: String, command: String, replacement: String) -> String {
        let isAlphaCmd = command.dropFirst().allSatisfy(\.isLetter)
        var out = ""
        var i = s.startIndex
        while i < s.endIndex {
            if s[i...].hasPrefix(command) {
                let after = s.index(i, offsetBy: command.count)
                if !isAlphaCmd || after == s.endIndex || !s[after].isLetter {
                    out += replacement
                    i = after
                    continue
                }
            }
            out.append(s[i])
            i = s.index(after: i)
        }
        return out
    }

    private static func applyScripts(_ s: String, trigger: Character, map: [Character: Character]) -> String {
        guard s.contains(trigger) else { return s }
        var out = ""
        var i = s.startIndex
        while i < s.endIndex {
            if s[i] == trigger {
                let next = s.index(after: i)
                if next < s.endIndex {
                    if s[next] == "{", let (inner, after) = extractBraced(s, from: next) {
                        let trimmed = inner.trimmingCharacters(in: .whitespaces)
                        if !trimmed.isEmpty, trimmed.allSatisfy({ map[$0] != nil }) {
                            out += String(trimmed.compactMap { map[$0] })
                            i = after
                            continue
                        }
                    } else if let mapped = map[s[next]] {
                        out.append(mapped)
                        i = s.index(after: next)
                        continue
                    }
                }
            }
            out.append(s[i])
            i = s.index(after: i)
        }
        return out
    }
}

// MARK: - 块级公式展示卡片（支持堆叠分式 + 横向滚动 + 一键复制 LaTeX）

struct MathBlockView: View, Equatable {
    let latex: String
    @State private var copied = false

    static func == (lhs: MathBlockView, rhs: MathBlockView) -> Bool {
        lhs.latex == rhs.latex
    }

    private var lines: [[MathFormatter.MathNode]] {
        latex
            .replacingOccurrences(of: "\\\\", with: "\n")
            .components(separatedBy: "\n")
            .map { $0.trimmingCharacters(in: .whitespacesAndNewlines) }
            .filter { !$0.isEmpty }
            .map { MathFormatter.parseDisplayNodes($0) }
    }

    var body: some View {
        ZStack(alignment: .topTrailing) {
            ScrollView(.horizontal, showsIndicators: false) {
                VStack(alignment: .center, spacing: 10) {
                    ForEach(Array(lines.enumerated()), id: \.offset) { _, row in
                        HStack(alignment: .center, spacing: 5) {
                            ForEach(row) { node in
                                switch node {
                                case .text(_, let str):
                                    Text(str)
                                        .font(.system(size: 17, weight: .regular, design: .serif))
                                        .italic()
                                        .foregroundStyle(Theme.ink)
                                        .fixedSize()
                                case .fraction(_, let num, let den):
                                    VStack(spacing: 2) {
                                        Text(num)
                                            .font(.system(size: 14.5, weight: .regular, design: .serif))
                                            .italic()
                                            .foregroundStyle(Theme.ink)
                                            .padding(.horizontal, 4)
                                        Rectangle()
                                            .fill(Theme.ink.opacity(0.75))
                                            .frame(height: 0.9)
                                        Text(den)
                                            .font(.system(size: 14.5, weight: .regular, design: .serif))
                                            .italic()
                                            .foregroundStyle(Theme.ink)
                                            .padding(.horizontal, 4)
                                    }
                                    .fixedSize()
                                }
                            }
                        }
                    }
                }
                .frame(minWidth: 200)
                .padding(.horizontal, 18)
                .padding(.vertical, 14)
                .padding(.trailing, 22)
            }

            Button {
                UIPasteboard.general.string = latex.trimmingCharacters(in: .whitespacesAndNewlines)
                Haptics.success()
                copied = true
                Task {
                    try? await Task.sleep(nanoseconds: 1_200_000_000)
                    copied = false
                }
            } label: {
                Image(systemName: copied ? "checkmark" : "doc.on.doc")
                    .font(.system(size: 11, weight: .medium))
                    .foregroundStyle(copied ? Theme.accent : Theme.tertiaryInk)
                    .padding(7)
                    .contentShape(Rectangle())
            }
            .buttonStyle(.plain)
            .accessibilityLabel("复制公式")
        }
        .frame(maxWidth: .infinity)
        .background(Theme.codeBlock.opacity(0.75), in: RoundedRectangle(cornerRadius: 12, style: .continuous))
        .overlay {
            RoundedRectangle(cornerRadius: 12, style: .continuous)
                .strokeBorder(Theme.hairline, lineWidth: 0.8)
        }
    }
}
