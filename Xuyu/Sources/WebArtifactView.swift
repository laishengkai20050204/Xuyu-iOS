import SwiftUI
import UIKit
import WebKit

// MARK: - 内联 Web 工件高度缓存（重开对话或切回前台时零高度跳动、零空白）

@MainActor
final class InlineWebHeightCache {
    static let shared = InlineWebHeightCache()
    private var heights: [String: CGFloat] = [:]

    func height(for key: String) -> CGFloat? {
        heights[key]
    }

    func set(_ h: CGFloat, for key: String) {
        heights[key] = h
    }

    func clear() {
        heights.removeAll()
    }
}

// MARK: - 无边框完全内联渲染 HTML & SVG 工件（直接融进对话画布 + 真实高度自然展开 + 切回自动恢复）

struct InlineWebArtifactCard: View {
    let file: FileAttachment
    let onExpand: (URL) -> Void

    @Environment(ChatStore.self) private var store
    @Environment(SettingsStore.self) private var settings

    @State private var localURL: URL?
    @State private var failed = false
    @State private var measuredHeight: CGFloat
    @State private var syncBadge = false
    @State private var retry = 0
    @State private var downloads = FileDownloadManager.shared

    private var cacheKey: String { FileDownloadSpec.attachment(file, config: settings.config).id }
    private var minHeight: CGFloat { file.isSVG ? 120 : 140 }
    // 放开高度让移动端微应用、幻灯片等完整展开，仅保留极端超长页的安全兜底上限
    private var maxHeight: CGFloat { file.isSVG ? 1000 : 1600 }

    init(file: FileAttachment, onExpand: @escaping (URL) -> Void) {
        self.file = file
        self.onExpand = onExpand
        _localURL = State(initialValue: nil)
        _measuredHeight = State(initialValue: 0)
    }

    private var clampedHeight: CGFloat {
        if measuredHeight <= 0 {
            return file.isSVG ? 220 : 320
        }
        return min(max(measuredHeight, minHeight), maxHeight)
    }

    private var isOverflowing: Bool {
        measuredHeight > maxHeight + 14
    }

    private var isPinned: Bool {
        file.isAccountScoped || store.accountArtifacts.contains(where: { $0.id == file.id })
    }

    var body: some View {
        VStack(alignment: .leading, spacing: 6) {
            // 无边框内联渲染视口：直接融进聊天画布（不依赖脆弱的 isVisible 开关，打开即渲染永不空白）
            ZStack {
                Color.clear

                if let url = localURL {
                    LocalWebContentView(
                        fileURL: url,
                        inlineHTML: file.isSVG ? svgWrappedInline(url) : nil,
                        artifact: file.isInteractive ? file : nil,
                        inlineMode: true,
                        allowInternalScroll: isOverflowing,
                        onHeightChange: { h in
                            guard h > 24 else { return }
                            InlineWebHeightCache.shared.set(h, for: cacheKey)
                            if abs(h - measuredHeight) > 4 {
                                withAnimation(.easeOut(duration: 0.2)) {
                                    measuredHeight = h
                                }
                            }
                        },
                        onStateChange: { nextState in
                            guard file.isInteractive else { return }
                            store.syncArtifactState(artifactID: file.id, state: nextState, config: settings.config)
                            withAnimation(.easeOut(duration: 0.2)) { syncBadge = true }
                        },
                        onSubmit: { payload, summary in
                            guard file.isInteractive else { return }
                            Haptics.send()
                            store.submitArtifact(
                                artifactID: file.id,
                                title: file.displayTitle,
                                state: payload,
                                summary: summary ?? "",
                                config: settings.config
                            )
                        }
                    )
                    .id(cacheKey)
                } else if failed {
                    VStack(spacing: 8) {
                        Label("加载工件失败", systemImage: "exclamationmark.triangle")
                            .font(.footnote)
                            .foregroundStyle(Theme.secondaryInk)
                        Button("重试") {
                            retry += 1
                        }
                        .font(.caption.weight(.semibold))
                        .foregroundStyle(Theme.accent)
                    }
                    .frame(maxWidth: .infinity, maxHeight: .infinity)
                } else {
                    VStack(spacing: 8) {
                        if let record = downloads.status(.attachment(file, config: settings.config)), record.phase == .downloading {
                            DownloadProgressLine(record: record).padding(.horizontal, 24)
                        } else {
                            ProgressView().tint(Theme.accent)
                        }
                        Text("正在加载预览…")
                            .font(.caption)
                            .foregroundStyle(Theme.tertiaryInk)
                    }
                    .frame(maxWidth: .infinity, maxHeight: .infinity)
                }
            }
            .frame(height: clampedHeight)
            .clipped()

            // 底部极简透明操作行（无底色无边框，保留固定到「我的工件」与全屏能力）
            HStack(spacing: 12) {
                HStack(spacing: 5) {
                    Text(file.displayTitle)
                        .font(.system(size: 12))
                        .foregroundStyle(Theme.tertiaryInk)
                        .lineLimit(1)
                    if syncBadge || (file.stateRev ?? 1) > 1 {
                        Image(systemName: "checkmark.icloud")
                            .font(.system(size: 11))
                            .foregroundStyle(Theme.tertiaryInk)
                    }
                }

                Spacer(minLength: 4)

                Button {
                    Haptics.tap()
                    Task {
                        if isPinned {
                            _ = await store.unpromoteArtifact(id: file.id, config: settings.config)
                        } else {
                            _ = await store.promoteArtifact(id: file.id, title: file.displayTitle, config: settings.config)
                        }
                    }
                } label: {
                    if store.promotingArtifacts.contains(file.id) {
                        ProgressView().controlSize(.mini).tint(Theme.accent)
                    } else if isPinned {
                        Label("已存工件", systemImage: "bookmark.fill")
                            .font(.system(size: 11.5, weight: .medium))
                            .foregroundStyle(Theme.accent)
                    } else {
                        Label("存工件", systemImage: "bookmark")
                            .font(.system(size: 11.5, weight: .medium))
                            .foregroundStyle(Theme.tertiaryInk)
                    }
                }
                .buttonStyle(.plain)
                .accessibilityLabel(isPinned ? "从我的工件移除" : "保存到我的工件")

                Button {
                    if let url = localURL, FileManager.default.fileExists(atPath: url.path) {
                        Haptics.tap()
                        onExpand(url)
                    } else {
                        retry += 1
                    }
                } label: {
                    Label("全屏", systemImage: "arrow.up.left.and.arrow.down.right")
                        .font(.system(size: 11.5, weight: .medium))
                        .foregroundStyle(Theme.tertiaryInk)
                }
                .buttonStyle(.plain)
                .disabled(localURL == nil)
            }
            .padding(.horizontal, 2)
        }
        .task(id: cacheKey + "-\(retry)") {
            localURL = BackendAPI.cachedFileURL(file, config: settings.config)
            measuredHeight = InlineWebHeightCache.shared.height(for: cacheKey) ?? 0
            if localURL == nil { await loadFile() }
        }
    }

    private func loadFile() async {
        failed = false
        do {
            let url = try await BackendAPI.downloadFile(file, config: settings.config)
            try Task.checkCancellation()
            localURL = url
        } catch {
            if !Task.isCancelled { failed = true }
        }
    }

    private func svgWrappedInline(_ url: URL) -> String? {
        guard let raw = try? String(contentsOf: url, encoding: .utf8) else { return nil }
        return InlineWebPreviewSheet.wrapSVG(raw, inline: true)
    }
}

// MARK: - 交互式 HTML & SVG 产物预览（内置 window.xuyu 双向状态桥接）

struct HTMLPreviewSheet: View {
    let title: String
    let fileURL: URL
    var isSVG: Bool = false
    var artifact: FileAttachment? = nil
    var accountArtifact: AccountArtifact? = nil
    var onChatWithArtifact: ((AccountArtifact) -> Void)? = nil

    @Environment(ChatStore.self) private var store
    @Environment(SettingsStore.self) private var settings
    @Environment(\.dismiss) private var dismiss
    @State private var syncBadge = false
    @State private var promotedItem: AccountArtifact?
    @State private var locallyUnpinned = false

    private var activeAccountArtifact: AccountArtifact? {
        if locallyUnpinned { return nil }
        if let p = promotedItem { return p }
        if let a = accountArtifact {
            return store.accountArtifacts.first(where: { $0.id == a.id }) ?? a
        }
        if let aid = artifact?.id {
            return store.accountArtifacts.first(where: { $0.id == aid })
        }
        return nil
    }

    private var isPinned: Bool {
        if locallyUnpinned { return false }
        return activeAccountArtifact != nil || (artifact?.isAccountScoped ?? false)
    }

    var body: some View {
        VStack(spacing: 0) {
            FilePreviewHeader(title: title, onClose: { dismiss() }) {
                    HStack(spacing: 12) {
                        ShareLink(item: fileURL) {
                            Image(systemName: "square.and.arrow.up")
                        }
                        if let artID = accountArtifact?.id ?? artifact?.id {
                            Button {
                                Haptics.tap()
                                Task {
                                    if isPinned {
                                        if await store.unpromoteArtifact(id: artID, config: settings.config) {
                                            promotedItem = nil
                                            locallyUnpinned = true
                                        }
                                    } else {
                                        if let p = await store.promoteArtifact(id: artID, title: title, config: settings.config) {
                                            locallyUnpinned = false
                                            promotedItem = p
                                        }
                                    }
                                }
                            } label: {
                                if store.promotingArtifacts.contains(artID) {
                                    ProgressView().controlSize(.mini).tint(Theme.accent)
                                } else {
                                    Image(systemName: isPinned ? "bookmark.fill" : "bookmark")
                                        .foregroundStyle(isPinned ? Theme.accent : Theme.ink)
                                }
                            }
                            .accessibilityLabel(isPinned ? "从我的工件移除" : "保存到我的工件")
                        }
                        if let acc = activeAccountArtifact, let onChat = onChatWithArtifact {
                            Button {
                                Haptics.selection()
                                onChat(acc)
                            } label: {
                                Image(systemName: "plus.bubble")
                            }
                            .accessibilityLabel("带入对话或升级")
                        }
                        if syncBadge {
                            Image(systemName: "checkmark.icloud")
                                .font(.caption)
                                .foregroundStyle(Theme.accent)
                                .transition(.opacity)
                        }
                    }
            }
            LocalWebContentView(
                fileURL: fileURL,
                inlineHTML: isSVG ? svgWrappedHTML() : nil,
                artifact: isSVG ? nil : artifact,
                onStateChange: { nextState in
                    guard let art = artifact else { return }
                    store.syncArtifactState(artifactID: art.id, state: nextState, config: settings.config)
                    withAnimation(.easeOut(duration: 0.2)) { syncBadge = true }
                },
                onSubmit: { payload, summary in
                    guard let art = artifact else { return }
                    Haptics.send()
                    store.submitArtifact(
                        artifactID: art.id,
                        title: art.displayTitle,
                        state: payload,
                        summary: summary ?? "",
                        config: settings.config
                    )
                    dismiss()
                }
            )
            .background(Theme.background)
            .frame(maxWidth: .infinity, maxHeight: .infinity)
        }
        .background(Theme.background)
        .preferredColorScheme(settings.appearanceMode.colorScheme)
    }

    private func svgWrappedHTML() -> String? {
        guard let raw = try? String(contentsOf: fileURL, encoding: .utf8) else { return nil }
        return InlineWebPreviewSheet.wrapSVG(raw)
    }
}

/// 代码块内 HTML / SVG 一键交互预览 Sheet
struct InlineWebPreviewSheet: View {
    let title: String
    let code: String
    let isSVG: Bool
    @Environment(SettingsStore.self) private var settings
    @Environment(\.dismiss) private var dismiss

    static func wrapSVG(_ svg: String, inline: Bool = false) -> String {
        let heightRule = inline ? "min-height: 0; padding: 12px;" : "min-height: 100vh; padding: 16px;"
        return """
        <!doctype html>
        <html>
        <head>
        <meta name="viewport" content="width=device-width, initial-scale=1.0, maximum-scale=5.0, user-scalable=yes">
        <meta name="color-scheme" content="light dark">
        <style>
          html, body {
            margin: 0; \(heightRule) box-sizing: border-box;
            display: flex; align-items: center; justify-content: center;
            background: var(--xuyu-bg, #FAFAFA);
            color: var(--xuyu-ink, #111113);
          }
          @media (prefers-color-scheme: dark) {
            html:not([data-theme="light"]), html:not([data-theme="light"]) body {
              background: var(--xuyu-bg, #0C0C0E);
              color: var(--xuyu-ink, #F2F2F0);
            }
          }
          html[data-theme="dark"], html[data-theme="dark"] body {
            background: var(--xuyu-bg, #0C0C0E);
            color: var(--xuyu-ink, #F2F2F0);
          }
          svg { max-width: 100%; height: auto; display: block; }
        </style>
        </head>
        <body>\(svg)</body>
        </html>
        """
    }

    var body: some View {
        VStack(spacing: 0) {
            FilePreviewHeader(title: title, onClose: { dismiss() }) { EmptyView() }
            LocalWebContentView(
                fileURL: nil,
                inlineHTML: isSVG ? Self.wrapSVG(code) : code,
                artifact: nil,
                onStateChange: { _ in },
                onSubmit: { _, _ in }
            )
            .background(Theme.background)
            .frame(maxWidth: .infinity, maxHeight: .infinity)
        }
        .background(Theme.background)
        .preferredColorScheme(settings.appearanceMode.colorScheme)
    }
}
