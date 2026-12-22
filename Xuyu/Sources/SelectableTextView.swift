import SwiftUI
import UIKit

// MARK: - 文本操作菜单回调环境

struct TextSelectionActions {
    var onQuote: ((String) -> Void)? = nil
    var onSideChat: ((String) -> Void)? = nil
    var onSelectText: ((String) -> Void)? = nil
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

// MARK: - 专注「选择文字」选词页（两段式：先长按整段，再精确拖柄选字）

struct SelectTextPayload: Identifiable {
    let id = UUID()
    let text: String
    var onQuote: ((String) -> Void)? = nil
    var onSideChat: ((String) -> Void)? = nil
}

struct TextSelectionSheet: View {
    let payload: SelectTextPayload

    @Environment(\.dismiss) private var dismiss
    @State private var copiedAll = false

    private var headerHint: String {
        let n = payload.text.count
        if n > 1_200 {
            let countStr = n >= 10_000 ? String(format: "%.1fk", Double(n) / 1000.0) : "\(n)"
            return "共 \(countStr) 字 · 可自由滑动阅读、拖柄选字或一键复制全部"
        }
        return "长按或拖动选柄精确选择任意文字，选中后可拷贝、引用或追问"
    }

    var body: some View {
        NavigationStack {
            VStack(spacing: 0) {
                HStack(spacing: 6) {
                    Image(systemName: "hand.tap")
                        .font(.system(size: 11.5))
                    Text(headerHint)
                        .font(.system(size: 12))
                        .lineLimit(2)
                }
                .foregroundStyle(Theme.tertiaryInk)
                .frame(maxWidth: .infinity, alignment: .leading)
                .padding(.horizontal, 20)
                .padding(.top, 10)
                .padding(.bottom, 6)

                ScrollableSelectableTextView(
                    text: payload.text,
                    onQuote: payload.onQuote.map { handler in
                        { snippet in
                            dismiss()
                            handler(snippet)
                        }
                    },
                    onSideChat: payload.onSideChat.map { handler in
                        { snippet in
                            dismiss()
                            handler(snippet)
                        }
                    }
                )
            }
            .background(Theme.background.ignoresSafeArea())
            .navigationTitle("选择文字")
            .navigationBarTitleDisplayMode(.inline)
            .toolbar {
                ToolbarItem(placement: .topBarLeading) {
                    Button {
                        UIPasteboard.general.string = payload.text
                        Haptics.success()
                        copiedAll = true
                        Task { @MainActor in
                            try? await Task.sleep(nanoseconds: 1_200_000_000)
                            copiedAll = false
                        }
                    } label: {
                        Label(copiedAll ? "已复制" : "复制全部", systemImage: copiedAll ? "checkmark" : "doc.on.doc")
                            .font(.system(size: 14, weight: .medium))
                            .foregroundStyle(copiedAll ? Theme.accent : Theme.ink)
                    }
                }
                ToolbarItem(placement: .confirmationAction) {
                    Button("完成") {
                        dismiss()
                    }
                    .foregroundStyle(Theme.ink)
                }
            }
        }
    }
}

private struct ScrollableSelectableTextView: UIViewRepresentable {
    let text: String
    var onQuote: ((String) -> Void)? = nil
    var onSideChat: ((String) -> Void)? = nil

    func makeCoordinator() -> Coordinator {
        Coordinator(onQuote: onQuote, onSideChat: onSideChat)
    }

    func makeUIView(context: Context) -> UITextView {
        let tv = UITextView()
        tv.isEditable = false
        tv.isSelectable = true
        tv.isScrollEnabled = true
        tv.alwaysBounceVertical = true
        tv.backgroundColor = .clear
        tv.textContainerInset = UIEdgeInsets(top: 14, left: 20, bottom: 32, right: 20)
        tv.textContainer.lineFragmentPadding = 0
        tv.tintColor = UIColor(Theme.accent)
        tv.linkTextAttributes = [
            .foregroundColor: UIColor(Theme.accent),
            .underlineStyle: NSUnderlineStyle.single.rawValue,
        ]
        tv.delegate = context.coordinator
        applyText(to: tv, coordinator: context.coordinator)
        return tv
    }

    func updateUIView(_ uiView: UITextView, context: Context) {
        context.coordinator.onQuote = onQuote
        context.coordinator.onSideChat = onSideChat
        uiView.tintColor = UIColor(Theme.accent)
        if context.coordinator.lastText != text {
            applyText(to: uiView, coordinator: context.coordinator)
        }
    }

    private func applyText(to tv: UITextView, coordinator: Coordinator) {
        coordinator.lastText = text
        // 超长文本禁用同步正则链接探测，保证 20w+ 字文本毫秒级打开不卡顿
        tv.dataDetectorTypes = text.count > 20_000 ? [] : [.link]
        let para = NSMutableParagraphStyle()
        para.lineSpacing = 6
        tv.attributedText = NSAttributedString(
            string: text,
            attributes: [
                .font: UIFont.systemFont(ofSize: 17, weight: .regular),
                .foregroundColor: UIColor(Theme.ink),
                .paragraphStyle: para,
            ]
        )
    }

    final class Coordinator: NSObject, UITextViewDelegate {
        var onQuote: ((String) -> Void)?
        var onSideChat: ((String) -> Void)?
        var lastText: String = ""

        init(onQuote: ((String) -> Void)?, onSideChat: ((String) -> Void)?) {
            self.onQuote = onQuote
            self.onSideChat = onSideChat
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
            if let onQuote {
                custom.append(UIAction(
                    title: "引用",
                    image: UIImage(systemName: "quote.opening")
                ) { _ in
                    Haptics.tap()
                    textView.selectedTextRange = nil
                    onQuote(selected)
                })
            }
            if let onSideChat {
                custom.append(UIAction(
                    title: "临时追问",
                    image: UIImage(systemName: "bubble.left.and.text.bubble.right")
                ) { _ in
                    Haptics.tap()
                    textView.selectedTextRange = nil
                    onSideChat(selected)
                })
            }

            guard !custom.isEmpty else {
                return UIMenu(children: suggestedActions)
            }
            return UIMenu(children: custom + suggestedActions)
        }
    }
}
