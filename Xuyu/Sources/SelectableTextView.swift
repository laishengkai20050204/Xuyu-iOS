import SwiftUI
import UIKit

// MARK: - 文本划选菜单回调环境

struct TextSelectionActions {
    var onQuote: ((String) -> Void)?
    var onSideChat: ((String) -> Void)?
}

private struct TextSelectionActionsKey: EnvironmentKey {
    static let defaultValue = TextSelectionActions()
}

extension EnvironmentValues {
    var textSelectionActions: TextSelectionActions {
        get { self[TextSelectionActionsKey.self] }
        set { self[TextSelectionActionsKey.self] = newValue }
    }
}

// MARK: - 原生可局部划选文本视图（UITextView 封装）

/// 基于 UITextView 的只读自适应文本组件：
/// - 支持 iOS 原生拖柄精确划选任意片段（解决 SwiftUI Text 只能整段复制的局限）；
/// - 自动保留系统原生「拷贝 / 查询 / 翻译 / 朗读 / 共享」全部常规操作；
/// - 通过 editMenuForTextIn 无缝注入「引用」与「临时追问」自定义操作；
/// - 完整保留 Markdown 粗体、斜体、删除线、行内代码底色与可点击链接。
struct SelectableTextView: UIViewRepresentable {
    let attributed: AttributedString
    let cacheKey: String
    var baseFont: UIFont
    var baseColor: UIColor
    var lineSpacing: CGFloat = 4
    var textAlignment: NSTextAlignment = .natural
    var fillsWidth: Bool = true
    var wrapsLines: Bool = true
    var onEditMessage: (() -> Void)? = nil

    @Environment(\.textSelectionActions) private var selectionActions

    init(
        markdownAttributed: AttributedString,
        rawText: String,
        font: UIFont,
        color: Color,
        lineSpacing: CGFloat = 4,
        textAlignment: NSTextAlignment = .natural,
        fillsWidth: Bool = true,
        wrapsLines: Bool = true,
        onEditMessage: (() -> Void)? = nil
    ) {
        self.attributed = markdownAttributed
        self.cacheKey = "\(rawText)|\(font.pointSize)|\(font.fontName)|\(lineSpacing)|\(textAlignment.rawValue)"
        self.baseFont = font
        self.baseColor = UIColor(color)
        self.lineSpacing = lineSpacing
        self.textAlignment = textAlignment
        self.fillsWidth = fillsWidth
        self.wrapsLines = wrapsLines
        self.onEditMessage = onEditMessage
    }

    init(
        plainText: String,
        font: UIFont,
        color: Color,
        lineSpacing: CGFloat = 3,
        textAlignment: NSTextAlignment = .natural,
        fillsWidth: Bool = false,
        wrapsLines: Bool = true,
        onEditMessage: (() -> Void)? = nil
    ) {
        self.attributed = AttributedString(plainText)
        self.cacheKey = "plain|\(plainText)|\(font.pointSize)|\(font.fontName)|\(lineSpacing)|\(textAlignment.rawValue)"
        self.baseFont = font
        self.baseColor = UIColor(color)
        self.lineSpacing = lineSpacing
        self.textAlignment = textAlignment
        self.fillsWidth = fillsWidth
        self.wrapsLines = wrapsLines
        self.onEditMessage = onEditMessage
    }

    func makeCoordinator() -> Coordinator {
        Coordinator(actions: selectionActions, onEditMessage: onEditMessage)
    }

    func makeUIView(context: Context) -> NonScrollingSelectableTextView {
        let tv = NonScrollingSelectableTextView()
        tv.isEditable = false
        tv.isSelectable = true
        tv.isScrollEnabled = false
        tv.backgroundColor = .clear
        tv.textContainerInset = .zero
        tv.textContainer.lineFragmentPadding = 0
        tv.textContainer.lineBreakMode = wrapsLines ? .byWordWrapping : .byClipping
        tv.dataDetectorTypes = []
        tv.tintColor = UIColor(Theme.accent)
        tv.linkTextAttributes = [
            .foregroundColor: UIColor(Theme.accent),
            .underlineStyle: NSUnderlineStyle.single.rawValue,
        ]
        tv.setContentCompressionResistancePriority(.defaultLow, for: .horizontal)
        tv.setContentHuggingPriority(.required, for: .vertical)
        tv.delegate = context.coordinator
        applyContent(to: tv, coordinator: context.coordinator)
        return tv
    }

    func updateUIView(_ uiView: NonScrollingSelectableTextView, context: Context) {
        context.coordinator.actions = selectionActions
        context.coordinator.onEditMessage = onEditMessage
        uiView.tintColor = UIColor(Theme.accent)
        if context.coordinator.lastKey != cacheKey {
            applyContent(to: uiView, coordinator: context.coordinator)
        }
    }

    func sizeThatFits(_ proposal: ProposedViewSize, uiView: NonScrollingSelectableTextView, context: Context) -> CGSize? {
        if !wrapsLines {
            let s = uiView.sizeThatFits(CGSize(width: CGFloat.greatestFiniteMagnitude, height: CGFloat.greatestFiniteMagnitude))
            return CGSize(width: ceil(s.width), height: ceil(s.height))
        }
        guard let proposedWidth = proposal.width, proposedWidth > 0, proposedWidth.isFinite else {
            let s = uiView.sizeThatFits(CGSize(width: CGFloat.greatestFiniteMagnitude, height: CGFloat.greatestFiniteMagnitude))
            return CGSize(width: ceil(s.width), height: ceil(s.height))
        }
        let fitted = uiView.sizeThatFits(CGSize(width: proposedWidth, height: CGFloat.greatestFiniteMagnitude))
        let width = fillsWidth ? proposedWidth : min(ceil(fitted.width), proposedWidth)
        return CGSize(width: max(width, 1), height: max(ceil(fitted.height), 1))
    }

    private func applyContent(to tv: UITextView, coordinator: Coordinator) {
        coordinator.lastKey = cacheKey
        tv.attributedText = Self.buildNSAttributedString(
            from: attributed,
            baseFont: baseFont,
            baseColor: baseColor,
            lineSpacing: lineSpacing,
            alignment: textAlignment
        )
        tv.invalidateIntrinsicContentSize()
    }

    // MARK: - AttributedString → NSAttributedString（保留粗斜体、删除线、行内代码与链接）

    private static func buildNSAttributedString(
        from source: AttributedString,
        baseFont: UIFont,
        baseColor: UIColor,
        lineSpacing: CGFloat,
        alignment: NSTextAlignment
    ) -> NSAttributedString {
        let result = NSMutableAttributedString()
        let para = NSMutableParagraphStyle()
        para.lineSpacing = lineSpacing
        para.alignment = alignment

        let codeColor = UIColor(Theme.accentDeep)
        let codeBg = UIColor(Theme.codeBlock)
        let linkColor = UIColor(Theme.accent)
        let monoFont = UIFont.monospacedSystemFont(ofSize: max(baseFont.pointSize - 2, 12.5), weight: .regular)

        for run in source.runs {
            let piece = String(source[run.range].characters)
            guard !piece.isEmpty else { continue }

            var attrs: [NSAttributedString.Key: Any] = [
                .paragraphStyle: para,
                .foregroundColor: baseColor,
                .font: baseFont,
            ]

            if let intent = run.inlinePresentationIntent {
                if intent.contains(.code) {
                    attrs[.font] = monoFont
                    attrs[.foregroundColor] = codeColor
                    attrs[.backgroundColor] = codeBg
                } else {
                    var traits = baseFont.fontDescriptor.symbolicTraits
                    if intent.contains(.stronglyEmphasized) { traits.insert(.traitBold) }
                    if intent.contains(.emphasized) { traits.insert(.traitItalic) }
                    if traits != baseFont.fontDescriptor.symbolicTraits,
                       let desc = baseFont.fontDescriptor.withSymbolicTraits(traits) {
                        attrs[.font] = UIFont(descriptor: desc, size: baseFont.pointSize)
                    }
                }
                if intent.contains(.strikethrough) {
                    attrs[.strikethroughStyle] = NSUnderlineStyle.single.rawValue
                }
            }

            if let url = run.link {
                attrs[.link] = url
                attrs[.foregroundColor] = linkColor
            }

            result.append(NSAttributedString(string: piece, attributes: attrs))
        }

        return result
    }

    // MARK: - Delegate（注入自定义划选菜单）

    final class Coordinator: NSObject, UITextViewDelegate {
        var actions: TextSelectionActions
        var onEditMessage: (() -> Void)?
        var lastKey: String = ""

        init(actions: TextSelectionActions, onEditMessage: (() -> Void)?) {
            self.actions = actions
            self.onEditMessage = onEditMessage
        }

        func textView(
            _ textView: UITextView,
            editMenuForTextIn range: NSRange,
            suggestedActions: [UIMenuElement]
        ) -> UIMenu? {
            guard range.length > 0,
                  let full = textView.text,
                  let swiftRange = Range(range, in: full) else {
                return UIMenu(children: suggestedActions)
            }
            let selected = String(full[swiftRange]).trimmingCharacters(in: .whitespacesAndNewlines)
            guard !selected.isEmpty else {
                return UIMenu(children: suggestedActions)
            }

            var custom: [UIMenuElement] = []
            if let onQuote = actions.onQuote {
                custom.append(UIAction(
                    title: "引用",
                    image: UIImage(systemName: "quote.opening")
                ) { _ in
                    Haptics.tap()
                    textView.selectedTextRange = nil
                    onQuote(selected)
                })
            }
            if let onSideChat = actions.onSideChat {
                custom.append(UIAction(
                    title: "临时追问",
                    image: UIImage(systemName: "bubble.left.and.text.bubble.right")
                ) { _ in
                    Haptics.tap()
                    textView.selectedTextRange = nil
                    onSideChat(selected)
                })
            }
            if let onEditMessage {
                custom.append(UIAction(
                    title: "编辑并重跑",
                    image: UIImage(systemName: "arrow.triangle.branch")
                ) { _ in
                    Haptics.tap()
                    textView.selectedTextRange = nil
                    onEditMessage()
                })
            }

            guard !custom.isEmpty else {
                return UIMenu(children: suggestedActions)
            }
            return UIMenu(children: custom + suggestedActions)
        }
    }
}

final class NonScrollingSelectableTextView: UITextView {
    override var canBecomeFirstResponder: Bool {
        true
    }
}

// MARK: - 字体辅助（对齐现有 SwiftUI Font 视觉参数）

extension UIFont {
    static func xuyuSerif(size: CGFloat, weight: UIFont.Weight = .regular) -> UIFont {
        let base = UIFont.systemFont(ofSize: size, weight: weight)
        if let desc = base.fontDescriptor.withDesign(.serif) {
            return UIFont(descriptor: desc, size: size)
        }
        return base
    }
}
