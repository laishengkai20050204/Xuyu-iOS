import QuickLook
import SwiftUI
import UIKit

// MARK: - 絮语活文档（Xuyu Docs）对话内卡片与全屏纸张批注阅读器

private struct DocAnnotationItem: Identifiable, Equatable {
    var id: String
    var blockID: String
    var quote: String
    var comment: String
}

private func parseDocEdits(_ state: [String: JSONValue]?) -> [String: String] {
    guard let obj = state?["edits"]?.objectValue else { return [:] }
    var out: [String: String] = [:]
    for (k, v) in obj {
        if let s = v.stringValue { out[k] = s }
    }
    return out
}

private func parseDocAnnotations(_ state: [String: JSONValue]?) -> [DocAnnotationItem] {
    guard let arr = state?["annotations"]?.arrayValue else { return [] }
    var out: [DocAnnotationItem] = []
    for item in arr {
        guard let obj = item.objectValue else { continue }
        let id = obj["id"]?.stringValue ?? UUID().uuidString
        let bid = obj["block_id"]?.stringValue ?? ""
        let quote = obj["quote"]?.stringValue ?? ""
        let comment = obj["comment"]?.stringValue ?? ""
        if !bid.isEmpty && !comment.isEmpty {
            out.append(DocAnnotationItem(id: id, blockID: bid, quote: quote, comment: comment))
        }
    }
    return out
}

private func encodeDocState(edits: [String: String], annotations: [DocAnnotationItem]) -> [String: JSONValue] {
    let editObj: [String: JSONValue] = edits.mapValues { .string($0) }
    let annArr: [JSONValue] = annotations.map { ann in
        .object([
            "id": .string(ann.id),
            "block_id": .string(ann.blockID),
            "quote": .string(ann.quote),
            "comment": .string(ann.comment),
        ])
    }
    return [
        "edits": .object(editObj),
        "annotations": .array(annArr),
    ]
}

private func renderInlineMarkdown(_ raw: String) -> AttributedString {
    if let attr = try? AttributedString(
        markdown: raw,
        options: AttributedString.MarkdownParsingOptions(interpretedSyntax: .inlineOnlyPreservingWhitespace)
    ) {
        return attr
    }
    return AttributedString(raw)
}

// MARK: - 对话流内的极简活文档入口卡片

struct LiveDocCardView: View {
    let card: ArtifactCard
    @Environment(ChatStore.self) private var store
    @Environment(SettingsStore.self) private var settings

    @State private var showReader = false
    @State private var exportingFormat: String? = nil
    @State private var exportedURL: URL? = nil
    @State private var exportError: String? = nil

    private var blocks: [LiveDocBlock] { card.doc?.blocks ?? [] }
    private var wordCount: Int { card.doc?.wordCount ?? (card.doc?.markdown.count ?? 0) }
    private var edits: [String: String] { parseDocEdits(card.state) }
    private var annotations: [DocAnnotationItem] { parseDocAnnotations(card.state) }
    private var contentRev: Int { max(1, card.contentRev ?? 1) }

    private var previewLines: [String] {
        var out: [String] = []
        for b in blocks {
            if b.kind == "divider" { continue }
            let txt = (edits[b.id] ?? b.text).trimmingCharacters(in: .whitespacesAndNewlines)
            if txt.isEmpty { continue }
            let oneLine = txt.replacingOccurrences(of: "\n", with: " ")
            out.append(oneLine)
            if out.count >= 3 { break }
        }
        return out
    }

    var body: some View {
        VStack(alignment: .leading, spacing: 11) {
            cardHeader

            if let desc = card.description, !desc.isEmpty {
                Text(desc)
                    .font(.system(size: 12.5))
                    .foregroundStyle(Theme.secondaryInk)
                    .lineLimit(2)
            }

            if !previewLines.isEmpty {
                Button {
                    Haptics.tap()
                    showReader = true
                } label: {
                    VStack(alignment: .leading, spacing: 5) {
                        ForEach(Array(previewLines.enumerated()), id: \.offset) { idx, line in
                            Text(renderInlineMarkdown(line))
                                .font(.system(size: idx == 0 ? 13.5 : 12.5, weight: idx == 0 ? .medium : .regular))
                                .foregroundStyle(idx == 0 ? Theme.ink : Theme.secondaryInk)
                                .lineLimit(idx == 0 ? 1 : 2)
                                .multilineTextAlignment(.leading)
                        }
                    }
                    .padding(11)
                    .frame(maxWidth: .infinity, alignment: .leading)
                    .background(Theme.surfaceSubtle.opacity(0.65), in: RoundedRectangle(cornerRadius: 11, style: .continuous))
                    .overlay {
                        RoundedRectangle(cornerRadius: 11, style: .continuous)
                            .strokeBorder(Theme.hairline.opacity(0.8), lineWidth: 0.7)
                    }
                    .contentShape(RoundedRectangle(cornerRadius: 11, style: .continuous))
                }
                .buttonStyle(.plain)
            }

            cardFooterActions
        }
        .padding(14)
        .frame(maxWidth: .infinity, alignment: .leading)
        .background(Theme.surface, in: RoundedRectangle(cornerRadius: 16, style: .continuous))
        .overlay {
            RoundedRectangle(cornerRadius: 16, style: .continuous)
                .strokeBorder(Theme.hairline, lineWidth: 0.8)
        }
        .sheet(isPresented: $showReader) {
            LiveDocReaderSheet(card: card)
                .environment(store)
                .environment(settings)
                .tint(Theme.accent)
                .preferredColorScheme(settings.appearanceMode.colorScheme)
        }
        .stableFilePreview($exportedURL)
        .alert("导出失败", isPresented: Binding(get: { exportError != nil }, set: { if !$0 { exportError = nil } })) {
            Button("好", role: .cancel) {}
        } message: {
            Text(exportError ?? "")
        }
    }

    private var cardHeader: some View {
        HStack(alignment: .center, spacing: 8) {
            ZStack {
                RoundedRectangle(cornerRadius: 8, style: .continuous)
                    .fill(Theme.accentSoft)
                    .frame(width: 28, height: 28)
                Image(systemName: "doc.richtext")
                    .font(.system(size: 13.5, weight: .semibold))
                    .foregroundStyle(Theme.accent)
            }

            VStack(alignment: .leading, spacing: 1) {
                HStack(spacing: 6) {
                    Text(card.title)
                        .font(.system(size: 14.5, weight: .semibold))
                        .foregroundStyle(Theme.ink)
                        .lineLimit(1)
                    Text("v\(contentRev)")
                        .font(.system(size: 10.5, weight: .semibold, design: .rounded))
                        .foregroundStyle(Theme.accent)
                        .padding(.horizontal, 5.5)
                        .padding(.vertical, 1.5)
                        .background(Theme.accentSoft, in: Capsule())
                }
                Text("活文档 · 约 \(wordCount) 字" + (annotations.isEmpty ? "" : " · \(annotations.count) 条批注"))
                    .font(.system(size: 11.5))
                    .foregroundStyle(Theme.tertiaryInk)
            }

            Spacer(minLength: 4)

            Button {
                Haptics.tap()
                Task {
                    if card.isAccountScoped {
                        _ = await store.unpromoteArtifact(id: card.id, config: settings.config)
                    } else {
                        _ = await store.promoteArtifact(
                            id: card.id,
                            title: card.title,
                            description: card.description,
                            config: settings.config
                        )
                    }
                }
            } label: {
                if store.promotingArtifacts.contains(card.id) {
                    ProgressView().controlSize(.mini).tint(Theme.accent)
                } else {
                    Image(systemName: card.isAccountScoped ? "bookmark.fill" : "bookmark")
                        .font(.system(size: 12.5, weight: .medium))
                        .foregroundStyle(card.isAccountScoped ? Theme.accent : Theme.tertiaryInk)
                        .padding(5)
                        .contentShape(Rectangle())
                }
            }
            .buttonStyle(.plain)
            .accessibilityLabel(card.isAccountScoped ? "从我的工件移除" : "保存到我的工件")
        }
    }

    private var cardFooterActions: some View {
        HStack(spacing: 8) {
            Button {
                Haptics.tap()
                showReader = true
            } label: {
                HStack(spacing: 6) {
                    Image(systemName: "doc.text.magnifyingglass")
                        .font(.system(size: 12.5, weight: .semibold))
                    Text("阅读与批注")
                        .font(.system(size: 13, weight: .semibold))
                }
                .foregroundStyle(Theme.onAccent)
                .frame(maxWidth: .infinity)
                .padding(.vertical, 9)
                .background(Theme.accent, in: RoundedRectangle(cornerRadius: 10.5, style: .continuous))
                .contentShape(RoundedRectangle(cornerRadius: 10.5, style: .continuous))
            }
            .buttonStyle(PressableStyle(scale: 0.98))

            Menu {
                Button {
                    triggerExport("docx")
                } label: {
                    Label("导出 Word (.docx)", systemImage: "doc.text")
                }
                Button {
                    triggerExport("pdf")
                } label: {
                    Label("导出 PDF (.pdf)", systemImage: "doc.richtext")
                }
                Button {
                    triggerExport("md")
                } label: {
                    Label("导出 Markdown (.md)", systemImage: "chevron.left.forwardslash.chevron.right")
                }
            } label: {
                HStack(spacing: 5) {
                    if exportingFormat != nil {
                        ProgressView().controlSize(.mini).tint(Theme.ink)
                    } else {
                        Image(systemName: "square.and.arrow.up")
                            .font(.system(size: 12.5, weight: .medium))
                    }
                    Text(exportingFormat == nil ? "导出" : "导出中")
                        .font(.system(size: 13, weight: .medium))
                }
                .foregroundStyle(Theme.ink)
                .padding(.horizontal, 13)
                .padding(.vertical, 9)
                .background(Theme.surfaceSubtle, in: RoundedRectangle(cornerRadius: 10.5, style: .continuous))
                .overlay {
                    RoundedRectangle(cornerRadius: 10.5, style: .continuous)
                        .strokeBorder(Theme.hairline, lineWidth: 0.75)
                }
                .contentShape(RoundedRectangle(cornerRadius: 10.5, style: .continuous))
            }
            .disabled(exportingFormat != nil)
        }
    }

    private func triggerExport(_ fmt: String) {
        guard exportingFormat == nil else { return }
        Haptics.tap()
        exportingFormat = fmt
        let snapshotState = encodeDocState(edits: edits, annotations: annotations)
        Task {
            defer { exportingFormat = nil }
            do {
                if !edits.isEmpty || !annotations.isEmpty {
                    _ = try? await BackendAPI.syncArtifactState(
                        artifactID: card.id,
                        state: snapshotState,
                        config: settings.config
                    )
                }
                let url = try await BackendAPI.exportArtifactDoc(
                    artifactID: card.id,
                    title: card.title,
                    format: fmt,
                    config: settings.config
                )
                Haptics.success()
                exportedURL = url
            } catch {
                exportError = error.localizedDescription
            }
        }
    }
}

// MARK: - 全屏纸张阅读、逐段批注/轻编辑与导出工作台

struct LiveDocReaderSheet: View {
    let card: ArtifactCard
    @Environment(ChatStore.self) private var store
    @Environment(SettingsStore.self) private var settings
    @Environment(\.dismiss) private var dismiss

    @State private var edits: [String: String]
    @State private var annotations: [DocAnnotationItem]
    @State private var activeBlock: LiveDocBlock? = nil
    @State private var exportingFormat: String? = nil
    @State private var exportedURL: URL? = nil
    @State private var exportError: String? = nil
    @State private var copiedTip = false

    init(card: ArtifactCard) {
        self.card = card
        _edits = State(initialValue: parseDocEdits(card.state))
        _annotations = State(initialValue: parseDocAnnotations(card.state))
    }

    private var blocks: [LiveDocBlock] { card.doc?.blocks ?? [] }
    private var isSubmitting: Bool { store.submittingArtifacts.contains(card.id) }
    private var hasChanges: Bool { !annotations.isEmpty || !edits.isEmpty }
    private var contentRev: Int { max(1, card.contentRev ?? 1) }

    var body: some View {
        NavigationStack {
            ZStack(alignment: .bottom) {
                Theme.background.ignoresSafeArea()

                ScrollView {
                    VStack(alignment: .leading, spacing: 14) {
                        docHeaderBlock

                        Rectangle()
                            .fill(Theme.hairline)
                            .frame(height: 0.7)

                        ForEach(Array(blocks.enumerated()), id: \.element.id) { idx, block in
                            blockRow(block: block, index: idx + 1)
                        }
                    }
                    .padding(.horizontal, 18)
                    .padding(.top, 14)
                    .padding(.bottom, hasChanges ? 96 : 36)
                }

                if hasChanges {
                    revisionActionBar
                        .transition(.move(edge: .bottom).combined(with: .opacity))
                }
            }
            .animation(.snappy(duration: 0.24), value: hasChanges)
            .navigationTitle("活文档 v\(contentRev)")
            .navigationBarTitleDisplayMode(.inline)
            .toolbar {
                ToolbarItem(placement: .topBarLeading) {
                    HStack(spacing: 12) {
                        exportMenuButton

                        Button {
                            Haptics.tap()
                            Task {
                                if card.isAccountScoped {
                                    _ = await store.unpromoteArtifact(id: card.id, config: settings.config)
                                } else {
                                    _ = await store.promoteArtifact(
                                        id: card.id,
                                        title: card.title,
                                        description: card.description,
                                        config: settings.config
                                    )
                                }
                            }
                        } label: {
                            Image(systemName: card.isAccountScoped ? "bookmark.fill" : "bookmark")
                                .foregroundStyle(card.isAccountScoped ? Theme.accent : Theme.ink)
                        }
                        .accessibilityLabel(card.isAccountScoped ? "从我的工件移除" : "保存到我的工件")
                    }
                }
                ToolbarItem(placement: .confirmationAction) {
                    Button("完成") { dismiss() }
                }
            }
            .onChange(of: card.contentRev) { _, _ in
                edits = parseDocEdits(card.state)
                annotations = parseDocAnnotations(card.state)
            }
            .sheet(item: $activeBlock) { blk in
                DocBlockActionSheet(
                    block: blk,
                    currentText: edits[blk.id] ?? blk.text,
                    existingAnnotations: annotations.filter { $0.blockID == blk.id },
                    onAddAnnotation: { comment in
                        let quote = String((edits[blk.id] ?? blk.text).prefix(48))
                        annotations.append(DocAnnotationItem(
                            id: UUID().uuidString,
                            blockID: blk.id,
                            quote: quote,
                            comment: comment
                        ))
                        syncState()
                    },
                    onDeleteAnnotation: { annID in
                        annotations.removeAll { $0.id == annID }
                        syncState()
                    },
                    onSaveEdit: { newText in
                        let clean = newText.trimmingCharacters(in: .whitespacesAndNewlines)
                        if clean.isEmpty || clean == blk.text.trimmingCharacters(in: .whitespacesAndNewlines) {
                            edits.removeValue(forKey: blk.id)
                        } else {
                            edits[blk.id] = clean
                        }
                        syncState()
                    }
                )
                .tint(Theme.accent)
                .preferredColorScheme(settings.appearanceMode.colorScheme)
            }
            .stableFilePreview($exportedURL)
            .alert("导出失败", isPresented: Binding(get: { exportError != nil }, set: { if !$0 { exportError = nil } })) {
                Button("好", role: .cancel) {}
            } message: {
                Text(exportError ?? "")
            }
            .overlay(alignment: .top) {
                if copiedTip {
                    Text("已复制文档 Markdown")
                        .font(.system(size: 12, weight: .semibold))
                        .foregroundStyle(Theme.onAccent)
                        .padding(.horizontal, 12)
                        .padding(.vertical, 6)
                        .background(Theme.accent, in: Capsule())
                        .padding(.top, 10)
                        .transition(.opacity.combined(with: .move(edge: .top)))
                }
            }
        }
    }

    private var docHeaderBlock: some View {
        VStack(alignment: .leading, spacing: 6) {
            Text(card.title)
                .font(.system(size: 22, weight: .bold))
                .foregroundStyle(Theme.ink)
            HStack(spacing: 8) {
                Text("约 \(card.doc?.wordCount ?? 0) 字")
                Text("·")
                Text("\(blocks.count) 个段落")
                Text("·")
                Text("轻点段落留批注或编辑")
            }
            .font(.system(size: 12))
            .foregroundStyle(Theme.tertiaryInk)
        }
    }

    private var exportMenuButton: some View {
        Menu {
            Button {
                triggerExport("docx")
            } label: {
                Label("导出 Word (.docx)", systemImage: "doc.text")
            }
            Button {
                triggerExport("pdf")
            } label: {
                Label("导出 PDF (.pdf)", systemImage: "doc.richtext")
            }
            Button {
                triggerExport("md")
            } label: {
                Label("导出 Markdown (.md)", systemImage: "chevron.left.forwardslash.chevron.right")
            }
            Divider()
            Button {
                UIPasteboard.general.string = effectiveMarkdown()
                Haptics.success()
                withAnimation(.easeOut(duration: 0.18)) { copiedTip = true }
                Task { @MainActor in
                    try? await Task.sleep(nanoseconds: 1_300_000_000)
                    withAnimation(.easeOut(duration: 0.2)) { copiedTip = false }
                }
            } label: {
                Label("复制全文 Markdown", systemImage: "doc.on.doc")
            }
        } label: {
            if exportingFormat != nil {
                ProgressView().controlSize(.mini).tint(Theme.accent)
            } else {
                Image(systemName: "square.and.arrow.up")
                    .foregroundStyle(Theme.ink)
            }
        }
        .disabled(exportingFormat != nil)
    }

    @ViewBuilder
    private func blockRow(block: LiveDocBlock, index: Int) -> some View {
        if block.kind == "divider" {
            Rectangle()
                .fill(Theme.hairline)
                .frame(height: 0.7)
                .padding(.vertical, 4)
        } else {
            let blockAnns = annotations.filter { $0.blockID == block.id }
            let isEdited = edits[block.id] != nil
            let displayText = edits[block.id] ?? block.text

            VStack(alignment: .leading, spacing: 6) {
                Button {
                    Haptics.selection()
                    activeBlock = block
                } label: {
                    HStack(alignment: .top, spacing: 8) {
                        if !blockAnns.isEmpty || isEdited {
                            RoundedRectangle(cornerRadius: 2)
                                .fill(!blockAnns.isEmpty ? Theme.accent : Theme.secondaryInk)
                                .frame(width: 3)
                                .padding(.vertical, 2)
                        }

                        blockContentView(kind: block.kind, level: block.level ?? 2, text: displayText)
                            .frame(maxWidth: .infinity, alignment: .leading)
                    }
                    .padding(.vertical, 4)
                    .padding(.horizontal, (!blockAnns.isEmpty || isEdited) ? 8 : 0)
                    .background(
                        (!blockAnns.isEmpty || isEdited)
                            ? Theme.accentSoft.opacity(0.45)
                            : Color.clear,
                        in: RoundedRectangle(cornerRadius: 10, style: .continuous)
                    )
                    .contentShape(Rectangle())
                }
                .buttonStyle(.plain)

                if isEdited {
                    Label("已手动微调", systemImage: "pencil.line")
                        .font(.system(size: 11, weight: .medium))
                        .foregroundStyle(Theme.secondaryInk)
                        .padding(.leading, 10)
                }

                ForEach(blockAnns) { ann in
                    HStack(alignment: .top, spacing: 7) {
                        Image(systemName: "text.bubble.fill")
                            .font(.system(size: 11))
                            .foregroundStyle(Theme.accent)
                            .padding(.top, 2)
                        Text(ann.comment)
                            .font(.system(size: 12.5))
                            .foregroundStyle(Theme.ink)
                            .frame(maxWidth: .infinity, alignment: .leading)
                        Button {
                            Haptics.selection()
                            annotations.removeAll { $0.id == ann.id }
                            syncState()
                        } label: {
                            Image(systemName: "xmark")
                                .font(.system(size: 10.5, weight: .semibold))
                                .foregroundStyle(Theme.tertiaryInk)
                                .padding(4)
                                .contentShape(Rectangle())
                        }
                        .buttonStyle(.plain)
                    }
                    .padding(.horizontal, 10)
                    .padding(.vertical, 7)
                    .background(Theme.surface, in: RoundedRectangle(cornerRadius: 10, style: .continuous))
                    .overlay {
                        RoundedRectangle(cornerRadius: 10, style: .continuous)
                            .strokeBorder(Theme.accent.opacity(0.35), lineWidth: 0.8)
                    }
                    .padding(.leading, 8)
                }
            }
        }
    }

    @ViewBuilder
    private func blockContentView(kind: String, level: Int, text: String) -> some View {
        switch kind {
        case "heading":
            let sz: CGFloat = level == 1 ? 19 : (level == 2 ? 16.5 : 15)
            Text(renderInlineMarkdown(text))
                .font(.system(size: sz, weight: .bold))
                .foregroundStyle(Theme.ink)
                .padding(.top, level <= 2 ? 6 : 2)

        case "quote":
            HStack(spacing: 10) {
                RoundedRectangle(cornerRadius: 1.5)
                    .fill(Theme.tertiaryInk)
                    .frame(width: 2.5)
                Text(renderInlineMarkdown(text))
                    .font(.system(size: 14))
                    .foregroundStyle(Theme.secondaryInk)
                    .lineSpacing(4)
            }
            .padding(.horizontal, 10)
            .padding(.vertical, 8)
            .background(Theme.surfaceSubtle.opacity(0.65), in: RoundedRectangle(cornerRadius: 10, style: .continuous))

        case "code":
            ScrollView(.horizontal, showsIndicators: false) {
                Text(text)
                    .font(.system(size: 12.5, design: .monospaced))
                    .foregroundStyle(Theme.ink)
                    .padding(11)
            }
            .frame(maxWidth: .infinity, alignment: .leading)
            .background(Theme.surfaceSubtle, in: RoundedRectangle(cornerRadius: 10, style: .continuous))

        case "table":
            ScrollView(.horizontal, showsIndicators: false) {
                Text(text)
                    .font(.system(size: 12, design: .monospaced))
                    .foregroundStyle(Theme.ink)
                    .padding(10)
            }
            .frame(maxWidth: .infinity, alignment: .leading)
            .background(Theme.surface, in: RoundedRectangle(cornerRadius: 10, style: .continuous))
            .overlay {
                RoundedRectangle(cornerRadius: 10, style: .continuous)
                    .strokeBorder(Theme.hairline, lineWidth: 0.7)
            }

        default:
            Text(renderInlineMarkdown(text))
                .font(.system(size: 15))
                .foregroundStyle(Theme.ink)
                .lineSpacing(5)
                .multilineTextAlignment(.leading)
        }
    }

    private var revisionActionBar: some View {
        HStack(spacing: 10) {
            VStack(alignment: .leading, spacing: 2) {
                let parts: [String] = [
                    annotations.isEmpty ? nil : "\(annotations.count) 条批注",
                    edits.isEmpty ? nil : "\(edits.count) 处手改",
                ].compactMap { $0 }
                Text(parts.joined(separator: " · "))
                    .font(.system(size: 13, weight: .semibold))
                    .foregroundStyle(Theme.ink)
                Text("将在原文档上原地升级为 v\(contentRev + 1)")
                    .font(.system(size: 11))
                    .foregroundStyle(Theme.secondaryInk)
            }

            Spacer(minLength: 6)

            Button {
                submitForRevision()
            } label: {
                HStack(spacing: 6) {
                    if isSubmitting {
                        ProgressView().controlSize(.mini).tint(Theme.onAccent)
                    } else {
                        Image(systemName: "sparkles")
                            .font(.system(size: 12.5, weight: .semibold))
                    }
                    Text(isSubmitting ? "提交中…" : "让 AI 改稿")
                        .font(.system(size: 13.5, weight: .semibold))
                }
                .foregroundStyle(Theme.onAccent)
                .padding(.horizontal, 14)
                .padding(.vertical, 9)
                .background(Theme.accent, in: Capsule())
                .contentShape(Capsule())
            }
            .buttonStyle(PressableStyle(scale: 0.97))
            .disabled(isSubmitting)
        }
        .padding(.horizontal, 14)
        .padding(.vertical, 11)
        .liquidGlassCard(cornerRadius: 18)
        .padding(.horizontal, 16)
        .padding(.bottom, 12)
    }

    private func syncState() {
        let next = encodeDocState(edits: edits, annotations: annotations)
        store.syncArtifactState(artifactID: card.id, state: next, config: settings.config)
    }

    private func effectiveMarkdown() -> String {
        blocks.compactMap { b -> String? in
            if let ed = edits[b.id] {
                if b.kind == "heading", !ed.hasPrefix("#") {
                    return String(repeating: "#", count: max(1, min(b.level ?? 2, 4))) + " " + ed
                }
                return ed
            }
            return b.raw
        }.joined(separator: "\n\n")
    }

    private func submitForRevision() {
        guard !isSubmitting else { return }
        Haptics.send()
        let nextState = encodeDocState(edits: edits, annotations: annotations)
        var lines: [String] = [
            "请基于我在活文档「\(card.title)」（artifact_id=\(card.id)）中留下的批注与手动微调，调用 emit_doc(..., artifact_id=\"\(card.id)\") 原地修订并升级文档：",
        ]
        if !annotations.isEmpty {
            lines.append("【段落批注】")
            for (i, ann) in annotations.enumerated() {
                lines.append("\(i + 1). 段落 \(ann.blockID)（原文摘录：「\(ann.quote)」）→ 修改意见：\(ann.comment)")
            }
        }
        if !edits.isEmpty {
            lines.append("【我已手动微调的段落（请保留吸收）】")
            for b in blocks where edits[b.id] != nil {
                if let txt = edits[b.id] {
                    lines.append("- \(b.id)：\(txt)")
                }
            }
        }
        store.submitArtifact(
            artifactID: card.id,
            title: card.title,
            state: nextState,
            summary: lines.joined(separator: "\n"),
            config: settings.config
        )
        dismiss()
    }

    private func triggerExport(_ fmt: String) {
        guard exportingFormat == nil else { return }
        Haptics.tap()
        exportingFormat = fmt
        let snapshotState = encodeDocState(edits: edits, annotations: annotations)
        Task {
            defer { exportingFormat = nil }
            do {
                _ = try? await BackendAPI.syncArtifactState(
                    artifactID: card.id,
                    state: snapshotState,
                    config: settings.config
                )
                let url = try await BackendAPI.exportArtifactDoc(
                    artifactID: card.id,
                    title: card.title,
                    format: fmt,
                    config: settings.config
                )
                Haptics.success()
                exportedURL = url
            } catch {
                exportError = error.localizedDescription
            }
        }
    }
}

// MARK: - 单段批注 / 轻编辑弹窗

private struct DocBlockActionSheet: View {
    let block: LiveDocBlock
    let currentText: String
    let existingAnnotations: [DocAnnotationItem]
    let onAddAnnotation: (String) -> Void
    let onDeleteAnnotation: (String) -> Void
    let onSaveEdit: (String) -> Void

    @Environment(\.dismiss) private var dismiss
    @State private var mode: Int = 0   // 0 = 留批注，1 = 直接改文字
    @State private var commentDraft: String = ""
    @State private var editDraft: String

    private let quickPresets = ["更精炼有力", "补充数据或案例", "改为更正式语气", "拆成要点列表", "重写这一段"]

    init(
        block: LiveDocBlock,
        currentText: String,
        existingAnnotations: [DocAnnotationItem],
        onAddAnnotation: @escaping (String) -> Void,
        onDeleteAnnotation: @escaping (String) -> Void,
        onSaveEdit: @escaping (String) -> Void
    ) {
        self.block = block
        self.currentText = currentText
        self.existingAnnotations = existingAnnotations
        self.onAddAnnotation = onAddAnnotation
        self.onDeleteAnnotation = onDeleteAnnotation
        self.onSaveEdit = onSaveEdit
        _editDraft = State(initialValue: currentText)
    }

    var body: some View {
        NavigationStack {
            ScrollView {
                VStack(alignment: .leading, spacing: 14) {
                    // 顶部两段切换
                    HStack(spacing: 4) {
                        modeTab(index: 0, title: "给 AI 留批注")
                        modeTab(index: 1, title: "直接改文字")
                    }
                    .padding(3)
                    .background(Theme.surfaceSubtle, in: RoundedRectangle(cornerRadius: 11, style: .continuous))

                    // 当前段落原文摘录
                    VStack(alignment: .leading, spacing: 4) {
                        Text("当前段落（\(block.id)）")
                            .font(.system(size: 11.5, weight: .semibold))
                            .foregroundStyle(Theme.tertiaryInk)
                        Text(currentText)
                            .font(.system(size: 13))
                            .foregroundStyle(Theme.secondaryInk)
                            .lineLimit(4)
                    }
                    .padding(11)
                    .frame(maxWidth: .infinity, alignment: .leading)
                    .background(Theme.surfaceSubtle.opacity(0.6), in: RoundedRectangle(cornerRadius: 11, style: .continuous))

                    if mode == 0 {
                        annotationSection
                    } else {
                        directEditSection
                    }
                }
                .padding(16)
            }
            .background(Theme.background)
            .navigationTitle("段落操作")
            .navigationBarTitleDisplayMode(.inline)
            .toolbar {
                ToolbarItem(placement: .cancellationAction) {
                    Button("关闭") { dismiss() }
                        .foregroundStyle(Theme.secondaryInk)
                }
                ToolbarItem(placement: .confirmationAction) {
                    if mode == 0 {
                        Button("添加批注") {
                            let c = commentDraft.trimmingCharacters(in: .whitespacesAndNewlines)
                            guard !c.isEmpty else { return }
                            Haptics.success()
                            onAddAnnotation(c)
                            dismiss()
                        }
                        .fontWeight(.semibold)
                        .disabled(commentDraft.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty)
                    } else {
                        Button("保存修改") {
                            Haptics.success()
                            onSaveEdit(editDraft)
                            dismiss()
                        }
                        .fontWeight(.semibold)
                    }
                }
            }
        }
        .presentationDetents([.medium, .large])
    }

    private func modeTab(index: Int, title: String) -> some View {
        let selected = mode == index
        return Button {
            Haptics.selection()
            withAnimation(.snappy(duration: 0.2)) { mode = index }
        } label: {
            Text(title)
                .font(.system(size: 13.5, weight: selected ? .semibold : .regular))
                .foregroundStyle(selected ? Theme.onAccent : Theme.secondaryInk)
                .frame(maxWidth: .infinity)
                .padding(.vertical, 8)
                .background(selected ? Theme.accent : Color.clear, in: RoundedRectangle(cornerRadius: 8.5, style: .continuous))
                .contentShape(RoundedRectangle(cornerRadius: 8.5, style: .continuous))
        }
        .buttonStyle(.plain)
    }

    private var annotationSection: some View {
        VStack(alignment: .leading, spacing: 12) {
            Text("快捷批注")
                .font(.system(size: 12.5, weight: .semibold))
                .foregroundStyle(Theme.secondaryInk)

            LazyVGrid(columns: [GridItem(.adaptive(minimum: 105), spacing: 7)], spacing: 7) {
                ForEach(quickPresets, id: \.self) { preset in
                    Button {
                        Haptics.selection()
                        commentDraft = commentDraft.isEmpty ? preset : "\(commentDraft)，\(preset)"
                    } label: {
                        Text(preset)
                            .font(.system(size: 12.5, weight: .medium))
                            .foregroundStyle(Theme.ink)
                            .frame(maxWidth: .infinity)
                            .padding(.vertical, 7)
                            .padding(.horizontal, 8)
                            .background(Theme.surface, in: RoundedRectangle(cornerRadius: 9, style: .continuous))
                            .overlay {
                                RoundedRectangle(cornerRadius: 9, style: .continuous)
                                    .strokeBorder(Theme.hairline, lineWidth: 0.75)
                            }
                            .contentShape(RoundedRectangle(cornerRadius: 9, style: .continuous))
                    }
                    .buttonStyle(.plain)
                }
            }

            TextEditor(text: $commentDraft)
                .font(.system(size: 14.5))
                .foregroundStyle(Theme.ink)
                .scrollContentBackground(.hidden)
                .frame(minHeight: 96)
                .padding(10)
                .background(Theme.surface, in: RoundedRectangle(cornerRadius: 12, style: .continuous))
                .overlay {
                    RoundedRectangle(cornerRadius: 12, style: .continuous)
                        .strokeBorder(Theme.hairline, lineWidth: 0.8)
                }

            if !existingAnnotations.isEmpty {
                VStack(alignment: .leading, spacing: 6) {
                    Text("本段已有批注")
                        .font(.system(size: 12, weight: .semibold))
                        .foregroundStyle(Theme.secondaryInk)
                    ForEach(existingAnnotations) { ann in
                        HStack {
                            Text(ann.comment)
                                .font(.system(size: 13))
                                .foregroundStyle(Theme.ink)
                            Spacer()
                            Button(role: .destructive) {
                                Haptics.selection()
                                onDeleteAnnotation(ann.id)
                            } label: {
                                Image(systemName: "trash")
                                    .font(.system(size: 12))
                                    .foregroundStyle(Theme.destructive)
                                    .padding(4)
                            }
                            .buttonStyle(.plain)
                        }
                        .padding(10)
                        .background(Theme.surface, in: RoundedRectangle(cornerRadius: 10, style: .continuous))
                    }
                }
            }
        }
    }

    private var directEditSection: some View {
        VStack(alignment: .leading, spacing: 8) {
            Text("直接编辑段落文本（将自动同步并在导出 Word/PDF 时生效）")
                .font(.system(size: 12))
                .foregroundStyle(Theme.secondaryInk)

            TextEditor(text: $editDraft)
                .font(.system(size: 15))
                .foregroundStyle(Theme.ink)
                .scrollContentBackground(.hidden)
                .frame(minHeight: 160)
                .padding(10)
                .background(Theme.surface, in: RoundedRectangle(cornerRadius: 12, style: .continuous))
                .overlay {
                    RoundedRectangle(cornerRadius: 12, style: .continuous)
                        .strokeBorder(Theme.hairline, lineWidth: 0.8)
                }
        }
    }
}
