import SwiftUI
import UIKit
import UniformTypeIdentifiers

/// Reads attachments only in response to an explicit user paste or file selection.
enum ClipboardAttachments {
    static let maxBytes = 500 * 1024 * 1024

    enum ReadError: LocalizedError {
        case tooLarge, invalidFile, unreadable
        var errorDescription: String? {
            switch self {
            case .tooLarge: return "文件超过 500 MB 上传上限。"
            case .invalidFile: return "无法读取本地文件，请通过「选择任意文件」导入。"
            case .unreadable: return "剪贴板附件无法读取，请重新复制或通过文件选择器导入。"
            }
        }
    }

    /// Prefer an actual file URL or media representation over textual alternatives.
    /// Rich text, links and ordinary text continue to be pasted as text.
    static func attachmentTypes(_ identifiers: [String]) -> [UTType] {
        let types = identifiers.compactMap { UTType($0) }
        let explicit = types.filter {
            $0.conforms(to: .fileURL) || $0.conforms(to: .image) ||
            $0.conforms(to: .audiovisualContent) || $0.conforms(to: .pdf) ||
            $0.conforms(to: .archive)
        }
        // Preserve advertised order within each priority group. A file URL can
        // fail for a cloud-backed document; try its concrete data representation next.
        let binary = types.filter {
            !$0.conforms(to: .text) && !$0.conforms(to: .url) &&
            $0.conforms(to: .data) && !explicit.contains($0) &&
            ($0 == .data || $0.preferredFilenameExtension != nil || $0.preferredMIMEType != nil)
        }
        if !explicit.isEmpty {
            let fileURLs = explicit.filter { $0.conforms(to: .fileURL) }
            return fileURLs + explicit.filter { !$0.conforms(to: .fileURL) } + binary
        }
        if types.contains(where: { $0.conforms(to: .text) || $0.conforms(to: .url) }) {
            return []
        }
        return binary
    }

    static func providers(_ providers: [NSItemProvider]) -> [NSItemProvider] {
        providers.filter { !attachmentTypes($0.registeredTypeIdentifiers).isEmpty }
    }

    /// Compatibility with traditional pasteboard writers that publish images or file URLs
    /// without registering useful item-provider representations.
    @MainActor
    static func fromPasteboard() -> [NSItemProvider] {
        let pasteboard = UIPasteboard.general
        let items = providers(pasteboard.itemProviders)
        if !items.isEmpty { return items }
        if pasteboard.contains(pasteboardTypes: [UTType.fileURL.identifier]) {
            let files = (pasteboard.urls ?? []).filter { $0.isFileURL }
            if !files.isEmpty {
                return files.map { NSItemProvider(item: $0 as NSURL, typeIdentifier: UTType.fileURL.identifier) }
            }
        }
        if pasteboard.hasImages {
            return (pasteboard.images ?? []).map { NSItemProvider(object: $0) }
        }
        return []
    }

    private static func checked(_ data: Data) throws -> Data {
        guard data.count <= maxBytes else { throw ReadError.tooLarge }
        return data
    }

    static func readFile(_ url: URL, preferredName: String? = nil, fallbackType: UTType? = nil) throws -> PickedMediaItem {
        guard url.isFileURL else { throw ReadError.invalidFile }
        let scoped = url.startAccessingSecurityScopedResource()
        defer { if scoped { url.stopAccessingSecurityScopedResource() } }
        let values = try url.resourceValues(forKeys: [.isRegularFileKey, .fileSizeKey])
        guard values.isRegularFile != false else { throw ReadError.invalidFile }
        if let size = values.fileSize, size > maxBytes { throw ReadError.tooLarge }
        let data = try checked(Data(contentsOf: url))
        let fileType = UTType(filenameExtension: url.pathExtension)
        let type: UTType
        if let fallbackType, let fileType, fileType.conforms(to: fallbackType) {
            type = fileType
        } else {
            type = fallbackType ?? fileType ?? .data
        }
        return try makeItem(data: data, suggestedName: preferredName ?? url.lastPathComponent, type: type)
    }

    private static func makeItem(data: Data, suggestedName: String?, type: UTType) throws -> PickedMediaItem {
        var name = (suggestedName ?? "").components(separatedBy: "/").last ?? ""
        if name.isEmpty { name = "Paste_\(UUID().uuidString.prefix(8))" }
        if let ext = type.preferredFilenameExtension {
            let existing = (name as NSString).pathExtension
            if existing.isEmpty {
                name += "." + ext
            } else if let existingType = UTType(filenameExtension: existing),
                      !existingType.conforms(to: type), !type.conforms(to: existingType) {
                name = (name as NSString).deletingPathExtension + "." + ext
            }
        }
        var payload = try checked(data)
        let ext = (name as NSString).pathExtension.lowercased()
        let isImage = type.conforms(to: .image) && ext != "svg"
        var mime = type.preferredMIMEType ?? "application/octet-stream"
        if isImage && !["jpg", "jpeg", "png", "gif", "webp"].contains(ext),
           let image = UIImage(data: payload),
           let jpg = image.jpegData(compressionQuality: 0.88) {
            payload = try checked(jpg)
            name = (name as NSString).deletingPathExtension + ".jpg"
            mime = "image/jpeg"
        }
        return PickedMediaItem(data: payload, filename: name, mime: mime, isImage: isImage)
    }

    static func load(_ provider: NSItemProvider) async throws -> PickedMediaItem {
        var lastError: Error = ReadError.unreadable
        for type in attachmentTypes(provider.registeredTypeIdentifiers) {
            do {
                if type.conforms(to: .fileURL) {
                    return try await withCheckedThrowingContinuation { continuation in
                        provider.loadItem(forTypeIdentifier: type.identifier, options: nil) { item, error in
                            do {
                                if let error { throw error }
                                let url: URL?
                                if let value = item as? URL { url = value }
                                else if let value = item as? Data, let string = String(data: value, encoding: .utf8) {
                                    url = URL(string: string.trimmingCharacters(in: .whitespacesAndNewlines))
                                } else if let value = item as? String { url = URL(string: value) }
                                else { url = nil }
                                guard let url else { throw ReadError.invalidFile }
                                continuation.resume(returning: try readFile(url))
                            } catch { continuation.resume(throwing: error) }
                        }
                    }
                }
                let name = provider.suggestedName
                do {
                    return try await withCheckedThrowingContinuation { continuation in
                        provider.loadFileRepresentation(forTypeIdentifier: type.identifier) { url, error in
                            do {
                                if let error { throw error }
                                guard let url else { throw ReadError.unreadable }
                                // The provider's temporary URL is valid only during this callback.
                                let item = try readFile(url, preferredName: name, fallbackType: type)
                                continuation.resume(returning: item)
                            } catch { continuation.resume(throwing: error) }
                        }
                    }
                } catch ReadError.tooLarge { throw ReadError.tooLarge }
                catch {
                    return try await withCheckedThrowingContinuation { continuation in
                        provider.loadDataRepresentation(forTypeIdentifier: type.identifier) { data, error in
                            do {
                                if let error { throw error }
                                guard let data else { throw ReadError.unreadable }
                                continuation.resume(returning: try makeItem(data: data, suggestedName: name, type: type))
                            } catch { continuation.resume(throwing: error) }
                        }
                    }
                }
            } catch ReadError.tooLarge { throw ReadError.tooLarge }
            catch { lastError = error }
        }
        if provider.canLoadObject(ofClass: UIImage.self) {
            return try await withCheckedThrowingContinuation { continuation in
                _ = provider.loadObject(ofClass: UIImage.self) { image, error in
                    do {
                        if let error { throw error }
                        guard let uiImage = image as? UIImage, let data = uiImage.pngData() else { throw ReadError.unreadable }
                        continuation.resume(returning: try makeItem(data: data, suggestedName: nil, type: .png))
                    } catch { continuation.resume(throwing: error) }
                }
            }
        }
        throw lastError
    }
}

/// UITextView's native Paste command handles attachment-only clipboards and
/// hardware keyboard shortcuts while preserving text selection and IME input.
private final class ClipboardTextView: UITextView {
    var onAttachmentPaste: (([NSItemProvider]) -> Void)?

    override func canPerformAction(_ action: Selector, withSender sender: Any?) -> Bool {
        if action == #selector(paste(_:)), isEditable,
           (UIPasteboard.general.hasImages || !ClipboardAttachments.attachmentTypes(UIPasteboard.general.types).isEmpty) {
            return true
        }
        return super.canPerformAction(action, withSender: sender)
    }

    override func paste(_ sender: Any?) {
        let attachments = ClipboardAttachments.fromPasteboard()
        if !attachments.isEmpty, let onAttachmentPaste {
            onAttachmentPaste(attachments)
        } else {
            super.paste(sender)
        }
    }
}

/// A native multiline editor that grows to the configured line limit and then
/// scrolls internally; UIKit owns editing, selection, paste and marked text.
struct ClipboardComposer: View {
    @Binding var text: String
    @Binding var focused: Bool
    let placeholder: String
    let fontSize: CGFloat
    let maxLines: Int
    let onAttachmentPaste: ([NSItemProvider]) -> Void

    var body: some View {
        NativeEditor(text: $text, focused: $focused, fontSize: fontSize,
                     maxLines: maxLines, onAttachmentPaste: onAttachmentPaste)
            .overlay(alignment: .topLeading) {
                if text.isEmpty {
                    Text(placeholder)
                        .font(.system(size: fontSize))
                        .foregroundStyle(Theme.tertiaryInk)
                        .allowsHitTesting(false)
                        .accessibilityHidden(true)
                }
            }
            .accessibilityLabel(placeholder)
    }

    private struct NativeEditor: UIViewRepresentable {
        @Binding var text: String
        @Binding var focused: Bool
        let fontSize: CGFloat
        let maxLines: Int
        let onAttachmentPaste: ([NSItemProvider]) -> Void

        func makeCoordinator() -> Coordinator { Coordinator(parent: self) }

        func makeUIView(context: Context) -> ClipboardTextView {
            let view = ClipboardTextView()
            view.delegate = context.coordinator
            view.backgroundColor = .clear
            view.textContainerInset = .zero
            view.textContainer.lineFragmentPadding = 0
            view.font = .systemFont(ofSize: fontSize)
            view.textColor = UIColor(Theme.ink)
            view.tintColor = UIColor(Theme.accent)
            view.returnKeyType = .default
            view.isScrollEnabled = true
            view.showsVerticalScrollIndicator = false
            view.text = text
            view.onAttachmentPaste = onAttachmentPaste
            view.setContentCompressionResistancePriority(.defaultLow, for: .horizontal)
            return view
        }

        func updateUIView(_ view: ClipboardTextView, context: Context) {
            context.coordinator.parent = self
            view.onAttachmentPaste = onAttachmentPaste
            if view.text != text && view.markedTextRange == nil {
                let previous = view.selectedRange
                let wasAtEnd = NSMaxRange(previous) == (view.text as NSString).length
                view.text = text
                let length = (text as NSString).length
                let location = wasAtEnd ? length : min(previous.location, length)
                view.selectedRange = NSRange(location: location, length: min(previous.length, length - location))
                view.invalidateIntrinsicContentSize()
            }
            if view.isFirstResponder != focused {
                // UIKit focus callbacks must not change SwiftUI state during updateUIView.
                DispatchQueue.main.async { [weak view, weak coordinator = context.coordinator] in
                    guard let view, let coordinator, view.window != nil else { return }
                    if coordinator.parent.focused && !view.isFirstResponder {
                        view.becomeFirstResponder()
                    } else if !coordinator.parent.focused && view.isFirstResponder {
                        view.resignFirstResponder()
                    }
                }
            }
        }

        func sizeThatFits(_ proposal: ProposedViewSize, uiView: ClipboardTextView, context: Context) -> CGSize? {
            guard let width = proposal.width, width > 0 else { return nil }
            let line = ceil(uiView.font?.lineHeight ?? fontSize * 1.25)
            let fit = uiView.sizeThatFits(CGSize(width: width, height: .greatestFiniteMagnitude))
            return CGSize(width: width, height: min(max(ceil(fit.height), line), line * CGFloat(maxLines)))
        }

        final class Coordinator: NSObject, UITextViewDelegate {
            var parent: NativeEditor
            init(parent: NativeEditor) { self.parent = parent }

            func textViewDidChange(_ textView: UITextView) {
                textView.invalidateIntrinsicContentSize()
                if parent.text != textView.text { parent.text = textView.text }
            }

            func textViewDidBeginEditing(_ textView: UITextView) {
                if !parent.focused { parent.focused = true }
            }

            func textViewDidEndEditing(_ textView: UITextView) {
                if parent.focused { parent.focused = false }
            }
        }
    }
}
