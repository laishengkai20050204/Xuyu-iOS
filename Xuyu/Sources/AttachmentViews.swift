import QuickLook
import SwiftUI
import UIKit
import WebKit

// MARK: - 内存图片缓存，避免滚动重绘时重复解码磁盘文件

@MainActor
final class ImageMemoryCache {
    static let shared = ImageMemoryCache()
    private let cache = NSCache<NSString, UIImage>()

    func image(for id: String) -> UIImage? {
        cache.object(forKey: id as NSString)
    }

    func set(_ img: UIImage, for id: String) {
        cache.setObject(img, forKey: id as NSString)
    }

    func clear() {
        cache.removeAllObjects()
    }
}

// MARK: - 用户消息附件条（图片缩略图 + 任意文件胶囊）

struct UserAttachmentsView: View {
    let attachments: [FileAttachment]
    @Environment(SettingsStore.self) private var settings

    @State private var quickLookURL: URL?
    @State private var webPreview: (file: FileAttachment, url: URL)?
    @State private var fullImage: (UIImage, URL)?
    @State private var loadingID: String?

    var body: some View {
        VStack(alignment: .trailing, spacing: 6) {
            let images = attachments.filter(\.isImage)
            let files = attachments.filter { !$0.isImage }

            if !images.isEmpty {
                HStack(spacing: 6) {
                    ForEach(images) { img in
                        AuthenticatedImageThumb(file: img, size: 118) { uiImg, url in
                            fullImage = (uiImg, url)
                        }
                    }
                }
            }

            ForEach(files) { file in
                Button {
                    openFile(file)
                } label: {
                    HStack(spacing: 8) {
                        Image(systemName: file.iconName)
                            .font(.system(size: 14, weight: .medium))
                            .foregroundStyle(Theme.accent)
                            .frame(width: 24, height: 24)
                            .background(Theme.accentSoft, in: RoundedRectangle(cornerRadius: 7, style: .continuous))
                        VStack(alignment: .leading, spacing: 1) {
                            Text(file.displayTitle)
                                .font(.system(size: 13.5, weight: .medium))
                                .foregroundStyle(Theme.ink)
                                .lineLimit(1)
                            Text("\(file.fileExtension) · \(file.formattedSize)")
                                .font(.system(size: 11))
                                .foregroundStyle(Theme.secondaryInk)
                        }
                        if loadingID == file.id {
                            ProgressView().controlSize(.mini).tint(Theme.accent)
                        }
                    }
                    .padding(.horizontal, 11)
                    .padding(.vertical, 8)
                    .background(Theme.surface, in: RoundedRectangle(cornerRadius: 14, style: .continuous))
                    .overlay {
                        RoundedRectangle(cornerRadius: 14, style: .continuous)
                            .strokeBorder(Theme.hairline, lineWidth: 0.8)
                    }
                }
                .buttonStyle(PressableStyle(scale: 0.97))
            }
        }
        .quickLookPreview($quickLookURL)
        .sheet(isPresented: Binding(get: { webPreview != nil }, set: { if !$0 { webPreview = nil } })) {
            if let item = webPreview {
                HTMLPreviewSheet(title: item.file.displayTitle, fileURL: item.url, isSVG: item.file.isSVG, artifact: nil)
            }
        }
        .fullScreenCover(isPresented: Binding(get: { fullImage != nil }, set: { if !$0 { fullImage = nil } })) {
            if let item = fullImage {
                ImageDetailSheet(image: item.0, fileURL: item.1)
            }
        }
    }

    private func openFile(_ file: FileAttachment) {
        Haptics.tap()
        loadingID = file.id
        Task {
            defer { loadingID = nil }
            if let url = try? await BackendAPI.downloadFile(file, config: settings.config) {
                if file.isWebPreviewable {
                    webPreview = (file, url)
                } else {
                    quickLookURL = url
                }
            }
        }
    }
}

// MARK: - 智能体产物列表（内嵌位图 / 双向同步 HTML & SVG 预览卡 / 原生 QuickLook 文件卡）

struct ArtifactsListView: View {
    let artifacts: [FileAttachment]
    @Environment(ChatStore.self) private var store
    @Environment(SettingsStore.self) private var settings

    @State private var quickLookURL: URL?
    @State private var webPreview: (file: FileAttachment, url: URL)?
    @State private var fullImage: (UIImage, URL)?
    @State private var loadingID: String?
    @State private var errorTip: String?

    var body: some View {
        VStack(alignment: .leading, spacing: 10) {
            ForEach(artifacts) { item in
                if item.isImage {
                    AuthenticatedImageBlock(file: item) { img, url in
                        fullImage = (img, url)
                    }
                } else if item.isWebPreviewable {
                    InlineWebArtifactCard(file: item) { localURL in
                        webPreview = (item, localURL)
                    }
                } else {
                    artifactCard(item)
                }
            }
        }
        .quickLookPreview($quickLookURL)
        .sheet(isPresented: Binding(get: { webPreview != nil }, set: { if !$0 { webPreview = nil } })) {
            if let item = webPreview {
                HTMLPreviewSheet(
                    title: item.file.displayTitle,
                    fileURL: item.url,
                    isSVG: item.file.isSVG,
                    artifact: item.file.isInteractive ? item.file : nil
                )
            }
        }
        .fullScreenCover(isPresented: Binding(get: { fullImage != nil }, set: { if !$0 { fullImage = nil } })) {
            if let item = fullImage {
                ImageDetailSheet(image: item.0, fileURL: item.1)
            }
        }
        .alert("无法打开文件", isPresented: Binding(get: { errorTip != nil }, set: { if !$0 { errorTip = nil } })) {
            Button("好", role: .cancel) {}
        } message: {
            Text(errorTip ?? "")
        }
    }

    private func artifactCard(_ item: FileAttachment) -> some View {
        Button {
            openArtifact(item)
        } label: {
            HStack(spacing: 12) {
                ZStack {
                    RoundedRectangle(cornerRadius: 11, style: .continuous)
                        .fill(item.isWebPreviewable ? Theme.accentSoft : Theme.surfaceSubtle)
                        .frame(width: 40, height: 40)
                    Image(systemName: item.iconName)
                        .font(.system(size: 17, weight: .medium))
                        .foregroundStyle(item.isWebPreviewable ? Theme.accent : Theme.ink)
                }

                VStack(alignment: .leading, spacing: 2) {
                    HStack(spacing: 5) {
                        Text(item.displayTitle)
                            .font(.system(size: 14.5, weight: .medium))
                            .foregroundStyle(Theme.ink)
                            .lineLimit(1)
                        if item.isAccountScoped {
                            Image(systemName: "pin.fill")
                                .font(.system(size: 10))
                                .foregroundStyle(Theme.accent)
                        }
                    }
                    Text(subtitle(for: item))
                        .font(.system(size: 12))
                        .foregroundStyle(Theme.secondaryInk)
                }

                Spacer(minLength: 8)

                if loadingID == item.id {
                    ProgressView().controlSize(.small).tint(Theme.accent)
                } else {
                    Text(actionBadge(for: item))
                        .font(.system(size: 12.5, weight: .semibold))
                        .foregroundStyle(item.isSubmitted ? Theme.secondaryInk : Theme.accent)
                        .padding(.horizontal, 10)
                        .padding(.vertical, 5)
                        .background(
                            (item.isSubmitted ? Theme.surfaceSubtle : Theme.accentSoft),
                            in: Capsule()
                        )
                }
            }
            .padding(12)
            .background(Theme.surface, in: RoundedRectangle(cornerRadius: 16, style: .continuous))
            .overlay {
                RoundedRectangle(cornerRadius: 16, style: .continuous)
                    .strokeBorder(Theme.hairline, lineWidth: 0.8)
            }
            .contentShape(RoundedRectangle(cornerRadius: 16, style: .continuous))
        }
        .buttonStyle(PressableStyle(scale: 0.98))
        .contextMenu {
            if item.isAccountScoped {
                Label("已固定在「我的工件」", systemImage: "pin.fill")
            } else {
                Button {
                    Task {
                        _ = await store.promoteArtifact(id: item.id, title: item.displayTitle, config: settings.config)
                    }
                } label: {
                    Label("固定到「我的工件」", systemImage: "pin")
                }
            }
        }
    }

    private func subtitle(for item: FileAttachment) -> String {
        if item.isSVG { return "矢量图预览 · \(item.formattedSize)" }
        if item.isHTML {
            if item.mode == "prompt" {
                return item.isSubmitted ? "交互页面 · 已提交" : "交互页面 · 待操作提交"
            }
            if let rev = item.stateRev, rev > 1 {
                return "交互页面 · 状态已同步"
            }
            return "交互式预览 · \(item.formattedSize)"
        }
        return "\(item.fileExtension) · \(item.formattedSize)"
    }

    private func actionBadge(for item: FileAttachment) -> String {
        if item.isHTML && item.mode == "prompt" {
            return item.isSubmitted ? "查看" : "去填写"
        }
        return item.isWebPreviewable ? "打开" : "预览"
    }

    private func openArtifact(_ item: FileAttachment) {
        Haptics.tap()
        loadingID = item.id
        Task {
            defer { loadingID = nil }
            do {
                let localURL = try await BackendAPI.downloadFile(item, config: settings.config)
                if item.isWebPreviewable {
                    webPreview = (item, localURL)
                } else {
                    quickLookURL = localURL
                }
            } catch {
                errorTip = error.localizedDescription
            }
        }
    }
}

// MARK: - 分层内联渲染 HTML & SVG 工件卡片（消息流直接显示 + 自动测高 + 超长渐隐展开 + 离屏释放内存）

struct InlineWebArtifactCard: View {
    let file: FileAttachment
    let onExpand: (URL) -> Void

    @Environment(ChatStore.self) private var store
    @Environment(SettingsStore.self) private var settings

    @State private var localURL: URL?
    @State private var failed = false
    @State private var isVisible = false
    @State private var measuredHeight: CGFloat = 0
    @State private var syncBadge = false

    private var minHeight: CGFloat { file.isSVG ? 140 : 180 }
    private var maxHeight: CGFloat { file.isSVG ? 340 : 380 }

    private var clampedHeight: CGFloat {
        if measuredHeight <= 0 {
            return file.isSVG ? 210 : 250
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
        VStack(alignment: .leading, spacing: 0) {
            // 顶部极简标题与操作条
            HStack(spacing: 8) {
                Image(systemName: file.iconName)
                    .font(.system(size: 13, weight: .medium))
                    .foregroundStyle(Theme.accent)
                    .frame(width: 22, height: 22)
                    .background(Theme.accentSoft, in: RoundedRectangle(cornerRadius: 6, style: .continuous))

                Text(file.displayTitle)
                    .font(.system(size: 13.5, weight: .semibold))
                    .foregroundStyle(Theme.ink)
                    .lineLimit(1)

                if syncBadge || (file.stateRev ?? 1) > 1 {
                    Image(systemName: "checkmark.icloud")
                        .font(.system(size: 11))
                        .foregroundStyle(Theme.tertiaryInk)
                }

                Spacer(minLength: 4)

                // 固定到「我的工件」按钮
                if isPinned {
                    Image(systemName: "pin.fill")
                        .font(.system(size: 11.5))
                        .foregroundStyle(Theme.accent)
                        .padding(.horizontal, 4)
                        .accessibilityLabel("已固定到我的工件")
                } else {
                    Button {
                        Haptics.tap()
                        Task {
                            _ = await store.promoteArtifact(id: file.id, title: file.displayTitle, config: settings.config)
                        }
                    } label: {
                        if store.promotingArtifacts.contains(file.id) {
                            ProgressView().controlSize(.mini).tint(Theme.accent)
                        } else {
                            Image(systemName: "pin")
                                .font(.system(size: 12, weight: .medium))
                                .foregroundStyle(Theme.secondaryInk)
                                .padding(5)
                                .contentShape(Rectangle())
                        }
                    }
                    .buttonStyle(.plain)
                    .accessibilityLabel("固定到我的工件")
                }

                // 全屏展开按钮
                Button {
                    if let url = localURL {
                        Haptics.tap()
                        onExpand(url)
                    }
                } label: {
                    HStack(spacing: 3) {
                        Image(systemName: "arrow.up.left.and.arrow.down.right")
                            .font(.system(size: 10.5, weight: .semibold))
                        Text("全屏")
                            .font(.system(size: 11.5, weight: .semibold))
                    }
                    .foregroundStyle(Theme.accent)
                    .padding(.horizontal, 8)
                    .padding(.vertical, 4)
                    .background(Theme.accentSoft, in: Capsule())
                }
                .buttonStyle(.plain)
                .disabled(localURL == nil)
            }
            .padding(.horizontal, 12)
            .padding(.vertical, 9)
            .background(Theme.surface)

            Rectangle()
                .fill(Theme.hairline)
                .frame(height: 0.6)

            // 内联渲染视口（滚出屏幕自动释放 WKWebView 内存，滚回即用缓存秒加载）
            ZStack(alignment: .bottom) {
                Theme.background

                if let url = localURL {
                    if isVisible {
                        LocalWebContentView(
                            fileURL: url,
                            inlineHTML: file.isSVG ? svgWrappedInline(url) : nil,
                            artifact: file.isInteractive ? file : nil,
                            inlineMode: true,
                            onHeightChange: { h in
                                guard h > 24 else { return }
                                if abs(h - measuredHeight) > 6 {
                                    withAnimation(.easeOut(duration: 0.18)) {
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
                        .id("\(file.id)-v\(file.contentRev ?? 1)")
                    }
                } else if failed {
                    VStack(spacing: 8) {
                        Label("加载工件失败", systemImage: "exclamationmark.triangle")
                            .font(.footnote)
                            .foregroundStyle(Theme.secondaryInk)
                        Button("重试") {
                            Task { await loadFile() }
                        }
                        .font(.caption.weight(.semibold))
                        .foregroundStyle(Theme.accent)
                    }
                    .frame(maxWidth: .infinity, maxHeight: .infinity)
                } else {
                    VStack(spacing: 8) {
                        ProgressView().tint(Theme.accent)
                        Text("正在加载预览…")
                            .font(.caption)
                            .foregroundStyle(Theme.tertiaryInk)
                    }
                    .frame(maxWidth: .infinity, maxHeight: .infinity)
                }

                // 内容超出内联上限高度时，底部显示柔和渐隐 + 展开完整交互按钮
                if isOverflowing, let url = localURL {
                    ZStack(alignment: .bottom) {
                        LinearGradient(
                            stops: [
                                .init(color: Theme.background.opacity(0.0), location: 0.0),
                                .init(color: Theme.background.opacity(0.86), location: 0.65),
                                .init(color: Theme.background, location: 1.0)
                            ],
                            startPoint: .top,
                            endPoint: .bottom
                        )
                        .frame(height: 68)
                        .allowsHitTesting(false)

                        Button {
                            Haptics.tap()
                            onExpand(url)
                        } label: {
                            HStack(spacing: 5) {
                                Image(systemName: "arrow.up.left.and.arrow.down.right")
                                    .font(.system(size: 11, weight: .semibold))
                                Text(file.isHTML ? "展开完整交互" : "查看大图")
                                    .font(.system(size: 12.5, weight: .semibold))
                            }
                            .foregroundStyle(Theme.ink)
                            .padding(.horizontal, 13)
                            .padding(.vertical, 6)
                            .background(.ultraThinMaterial, in: Capsule())
                            .overlay {
                                Capsule().strokeBorder(Theme.hairline, lineWidth: 0.8)
                            }
                            .shadow(color: Theme.shadow, radius: 6, y: 2)
                        }
                        .buttonStyle(PressableStyle(scale: 0.96))
                        .padding(.bottom, 10)
                    }
                }
            }
            .frame(height: clampedHeight)
            .clipped()
        }
        .clipShape(RoundedRectangle(cornerRadius: 16, style: .continuous))
        .overlay {
            RoundedRectangle(cornerRadius: 16, style: .continuous)
                .strokeBorder(Theme.hairline, lineWidth: 0.85)
        }
        .onAppear { isVisible = true }
        .onDisappear { isVisible = false }
        .task(id: "\(file.id)-v\(file.contentRev ?? 1)") {
            await loadFile()
        }
    }

    private func loadFile() async {
        failed = false
        do {
            localURL = try await BackendAPI.downloadFile(file, config: settings.config)
        } catch {
            failed = true
        }
    }

    private func svgWrappedInline(_ url: URL) -> String? {
        guard let raw = try? String(contentsOf: url, encoding: .utf8) else { return nil }
        return InlineWebPreviewSheet.wrapSVG(raw, inline: true)
    }
}

// MARK: - 认证图片渲染（全宽成品图 & 缩略图）

struct AuthenticatedImageBlock: View {
    let file: FileAttachment
    let onTap: (UIImage, URL) -> Void
    @Environment(SettingsStore.self) private var settings

    @State private var image: UIImage?
    @State private var localURL: URL?
    @State private var failed = false

    private var aspectRatio: CGFloat? {
        guard let w = file.meta?.width, let h = file.meta?.height, w > 0, h > 0 else { return nil }
        return min(max(CGFloat(w) / CGFloat(h), 0.55), 2.4)
    }

    var body: some View {
        VStack(alignment: .leading, spacing: 0) {
            ZStack {
                Theme.surfaceSubtle
                if let image {
                    Image(uiImage: image)
                        .resizable()
                        .scaledToFit()
                        .frame(maxWidth: .infinity)
                        .contentShape(Rectangle())
                        .onTapGesture {
                            if let localURL {
                                Haptics.tap()
                                onTap(image, localURL)
                            }
                        }
                } else if failed {
                    Label("图片加载失败", systemImage: "photo.badge.exclamationmark")
                        .font(.footnote)
                        .foregroundStyle(Theme.secondaryInk)
                        .padding(24)
                } else {
                    ProgressView().tint(Theme.accent).padding(36)
                }
            }
            .frame(minHeight: 140)
            .modifier(OptionalAspectRatio(ratio: image == nil ? aspectRatio : nil))

            HStack {
                Text(file.displayTitle)
                    .font(.system(size: 12.5, weight: .medium))
                    .foregroundStyle(Theme.secondaryInk)
                    .lineLimit(1)
                Spacer()
                Text(file.formattedSize)
                    .font(.system(size: 11.5))
                    .foregroundStyle(Theme.tertiaryInk)
            }
            .padding(.horizontal, 12)
            .padding(.vertical, 8)
            .background(Theme.surface)
        }
        .clipShape(RoundedRectangle(cornerRadius: 16, style: .continuous))
        .overlay {
            RoundedRectangle(cornerRadius: 16, style: .continuous)
                .strokeBorder(Theme.hairline, lineWidth: 0.8)
        }
        .task(id: file.id) { await load() }
    }

    private func load() async {
        if let cached = ImageMemoryCache.shared.image(for: file.id) {
            image = cached
        }
        do {
            let url = try await BackendAPI.downloadFile(file, config: settings.config)
            localURL = url
            if image == nil, let data = try? Data(contentsOf: url), let img = UIImage(data: data) {
                ImageMemoryCache.shared.set(img, for: file.id)
                image = img
            }
        } catch {
            failed = (image == nil)
        }
    }
}

struct AuthenticatedImageThumb: View {
    let file: FileAttachment
    let size: CGFloat
    let onTap: (UIImage, URL) -> Void
    @Environment(SettingsStore.self) private var settings

    @State private var image: UIImage?
    @State private var localURL: URL?

    var body: some View {
        ZStack {
            Theme.surfaceSubtle
            if let image {
                Image(uiImage: image)
                    .resizable()
                    .scaledToFill()
                    .frame(width: size, height: size)
                    .clipped()
                    .onTapGesture {
                        if let localURL {
                            Haptics.tap()
                            onTap(image, localURL)
                        }
                    }
            } else {
                ProgressView().controlSize(.small).tint(Theme.accent)
            }
        }
        .frame(width: size, height: size)
        .clipShape(RoundedRectangle(cornerRadius: 14, style: .continuous))
        .overlay {
            RoundedRectangle(cornerRadius: 14, style: .continuous)
                .strokeBorder(Theme.hairline, lineWidth: 0.8)
        }
        .task(id: file.id) {
            if let cached = ImageMemoryCache.shared.image(for: file.id) {
                image = cached
            }
            if let url = try? await BackendAPI.downloadFile(file, config: settings.config) {
                localURL = url
                if image == nil, let data = try? Data(contentsOf: url), let img = UIImage(data: data) {
                    ImageMemoryCache.shared.set(img, for: file.id)
                    image = img
                }
            }
        }
    }
}

private struct OptionalAspectRatio: ViewModifier {
    let ratio: CGFloat?
    func body(content: Content) -> some View {
        if let ratio {
            content.aspectRatio(ratio, contentMode: .fit)
        } else {
            content
        }
    }
}

// MARK: - 原生结构化卡片（指标 / 键值 / 双向同步清单 / 提问与确认表单）

struct NativeCardView: View {
    let card: ArtifactCard
    @Environment(ChatStore.self) private var store
    @Environment(SettingsStore.self) private var settings

    var body: some View {
        if card.type == "form" {
            InteractiveFormCardView(card: card)
        } else {
            standardCardBody
        }
    }

    private var standardCardBody: some View {
        VStack(alignment: .leading, spacing: 10) {
            HStack {
                Text(card.title)
                    .font(.system(size: 13.5, weight: .semibold))
                    .foregroundStyle(Theme.secondaryInk)
                Spacer()
                if card.type == "checklist" && (store.syncedArtifacts.contains(card.id) || (card.stateRev ?? 1) > 1) {
                    Label("已同步", systemImage: "checkmark.icloud")
                        .font(.system(size: 11))
                        .foregroundStyle(Theme.tertiaryInk)
                }
                if card.isAccountScoped {
                    Image(systemName: "pin.fill")
                        .font(.system(size: 11))
                        .foregroundStyle(Theme.accent)
                } else {
                    Button {
                        Haptics.tap()
                        Task {
                            _ = await store.promoteArtifact(id: card.id, title: card.title, config: settings.config)
                        }
                    } label: {
                        if store.promotingArtifacts.contains(card.id) {
                            ProgressView().controlSize(.mini).tint(Theme.accent)
                        } else {
                            Image(systemName: "pin")
                                .font(.system(size: 12, weight: .medium))
                                .foregroundStyle(Theme.tertiaryInk)
                                .padding(4)
                                .contentShape(Rectangle())
                        }
                    }
                    .buttonStyle(.plain)
                    .accessibilityLabel("固定到我的工件")
                }
            }

            switch card.type {
            case "metrics":
                LazyVGrid(columns: [GridItem(.adaptive(minimum: 92), spacing: 8)], spacing: 8) {
                    ForEach(card.items) { item in
                        VStack(alignment: .leading, spacing: 3) {
                            Text(item.label)
                                .font(.system(size: 11.5))
                                .foregroundStyle(Theme.secondaryInk)
                                .lineLimit(1)
                            Text(item.value ?? "-")
                                .font(.system(size: 18, weight: .semibold, design: .rounded))
                                .foregroundStyle(toneColor(item.tone))
                                .lineLimit(1)
                                .minimumScaleFactor(0.75)
                        }
                        .frame(maxWidth: .infinity, alignment: .leading)
                        .padding(10)
                        .background(Theme.surfaceSubtle.opacity(0.65), in: RoundedRectangle(cornerRadius: 11, style: .continuous))
                    }
                }

            case "checklist":
                let checkedMap = card.state?["checked"]?.objectValue ?? [:]
                VStack(alignment: .leading, spacing: 8) {
                    ForEach(card.items) { item in
                        let isOn = checkedMap[item.id]?.boolValue ?? (item.checked ?? false)
                        Button {
                            Haptics.selection()
                            var nextMap = checkedMap
                            for it in card.items where nextMap[it.id] == nil {
                                nextMap[it.id] = .bool(it.checked ?? false)
                            }
                            nextMap[item.id] = .bool(!isOn)
                            store.syncArtifactState(
                                artifactID: card.id,
                                state: ["checked": .object(nextMap)],
                                config: settings.config
                            )
                        } label: {
                            HStack(alignment: .top, spacing: 10) {
                                Image(systemName: isOn ? "checkmark.circle.fill" : "circle")
                                    .font(.system(size: 17))
                                    .foregroundStyle(isOn ? Theme.accent : Theme.tertiaryInk)
                                    .padding(.top, 1)
                                VStack(alignment: .leading, spacing: 2) {
                                    Text(item.label)
                                        .font(.system(size: 14.5))
                                        .foregroundStyle(isOn ? Theme.tertiaryInk : Theme.ink)
                                        .strikethrough(isOn)
                                    if let d = item.detail, !d.isEmpty {
                                        Text(d)
                                            .font(.system(size: 12.5))
                                            .foregroundStyle(Theme.secondaryInk)
                                    }
                                }
                                Spacer(minLength: 0)
                            }
                        }
                        .buttonStyle(.plain)
                    }
                }

            default:
                VStack(spacing: 7) {
                    ForEach(card.items) { item in
                        HStack(alignment: .firstTextBaseline) {
                            Text(item.label)
                                .font(.system(size: 13.5))
                                .foregroundStyle(Theme.secondaryInk)
                            Spacer(minLength: 12)
                            Text(item.value ?? item.detail ?? "")
                                .font(.system(size: 14, weight: .medium))
                                .foregroundStyle(toneColor(item.tone))
                                .multilineTextAlignment(.trailing)
                        }
                    }
                }
            }
        }
        .padding(14)
        .frame(maxWidth: .infinity, alignment: .leading)
        .background(Theme.surface, in: RoundedRectangle(cornerRadius: 16, style: .continuous))
        .overlay {
            RoundedRectangle(cornerRadius: 16, style: .continuous)
                .strokeBorder(Theme.hairline, lineWidth: 0.8)
        }
    }

    private func toneColor(_ tone: String?) -> Color {
        switch tone {
        case "accent": return Theme.accent
        case "positive": return .green
        case "warning": return .orange
        default: return Theme.ink
        }
    }
}

// MARK: - 原生交互式提问 / 确认表单卡片（ask_user Artifact）

struct InteractiveFormCardView: View {
    let card: ArtifactCard
    @Environment(ChatStore.self) private var store
    @Environment(SettingsStore.self) private var settings

    @State private var values: [String: JSONValue] = [:]
    @State private var customText: [String: String] = [:]
    @State private var customSelected: Set<String> = []
    @State private var initialized = false
    @State private var isSeeding = false

    private var fields: [FormField] { card.fields ?? [] }
    private var isSubmitted: Bool { card.isSubmitted }
    private var isSubmitting: Bool { store.submittingArtifacts.contains(card.id) }
    private var isDraftSynced: Bool { store.syncedArtifacts.contains(card.id) }

    private var canSubmit: Bool {
        guard !isSubmitted && !isSubmitting else { return false }
        for f in fields where (f.required ?? false) {
            let v = resolvedValue(for: f)
            switch v {
            case .null: return false
            case .string(let s): if s.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty { return false }
            case .array(let a): if a.isEmpty { return false }
            default: break
            }
        }
        return true
    }

    var body: some View {
        VStack(alignment: .leading, spacing: 14) {
            // 卡片头部：标题 + 状态徽标
            HStack(alignment: .center, spacing: 8) {
                Image(systemName: isSubmitted ? "checkmark.circle.fill" : "questionmark.bubble.fill")
                    .font(.system(size: 15, weight: .medium))
                    .foregroundStyle(isSubmitted ? Theme.secondaryInk : Theme.accent)
                Text(card.title)
                    .font(.system(size: 15, weight: .semibold))
                    .foregroundStyle(Theme.ink)
                Spacer()
                if !isSubmitted && isDraftSynced {
                    HStack(spacing: 3) {
                        Image(systemName: "checkmark.icloud")
                            .font(.system(size: 11))
                        Text("已同步")
                            .font(.system(size: 10.5, weight: .medium))
                    }
                    .foregroundStyle(Theme.tertiaryInk)
                    .transition(.opacity)
                }
                Text(isSubmitted ? "已提交" : "待确认")
                    .font(.system(size: 11, weight: .semibold))
                    .foregroundStyle(isSubmitted ? Theme.secondaryInk : Theme.accent)
                    .padding(.horizontal, 8)
                    .padding(.vertical, 3)
                    .background(isSubmitted ? Theme.surfaceSubtle : Theme.accentSoft, in: Capsule())
            }

            if let desc = card.description, !desc.isEmpty {
                Text(desc)
                    .font(.system(size: 13.5))
                    .foregroundStyle(Theme.secondaryInk)
                    .lineSpacing(3)
            }

            // 表单字段区
            VStack(alignment: .leading, spacing: 14) {
                ForEach(fields) { field in
                    fieldView(field)
                }
            }
            .disabled(isSubmitted || isSubmitting)
            .opacity(isSubmitted ? 0.85 : 1)

            // 底部提交按钮
            if !isSubmitted {
                Button {
                    submitForm()
                } label: {
                    HStack(spacing: 8) {
                        if isSubmitting {
                            ProgressView().controlSize(.small).tint(.white)
                        }
                        Text(isSubmitting ? "正在提交…" : (card.submitLabel ?? "提交并继续"))
                            .font(.system(size: 15, weight: .semibold))
                            .foregroundStyle(.white)
                    }
                    .frame(maxWidth: .infinity)
                    .padding(.vertical, 11)
                    .background(
                        canSubmit ? Theme.accent : Theme.tertiaryInk.opacity(0.45),
                        in: RoundedRectangle(cornerRadius: 13, style: .continuous)
                    )
                }
                .buttonStyle(PressableStyle(scale: 0.98))
                .disabled(!canSubmit)
            }
        }
        .padding(15)
        .frame(maxWidth: .infinity, alignment: .leading)
        .background(Theme.surface, in: RoundedRectangle(cornerRadius: 18, style: .continuous))
        .overlay {
            RoundedRectangle(cornerRadius: 18, style: .continuous)
                .strokeBorder(isSubmitted ? Theme.hairline : Theme.accent.opacity(0.35), lineWidth: 0.9)
        }
        .onAppear { seedInitialValues() }
        .onChange(of: card.state) { _, _ in
            if isSubmitted {
                initialized = false
                seedInitialValues()
            }
        }
        .onChange(of: values) { _, _ in syncDraftIfNeeded() }
        .onChange(of: customText) { _, _ in syncDraftIfNeeded() }
        .onChange(of: customSelected) { _, _ in syncDraftIfNeeded() }
    }

    private func seedInitialValues() {
        guard !initialized else { return }
        isSeeding = true
        defer {
            initialized = true
            isSeeding = false
        }
        var initMap: [String: JSONValue] = [:]
        for f in fields {
            if let existing = card.state?[f.id] {
                if f.type == "single_choice", let s = existing.stringValue,
                   let opts = f.options, !opts.contains(s), !s.isEmpty {
                    initMap[f.id] = existing
                    customSelected.insert(f.id)
                    customText[f.id] = s
                } else if f.type == "multi_choice", let arr = existing.arrayValue {
                    let strs = arr.compactMap(\.stringValue)
                    let opts = Set(f.options ?? [])
                    let known = strs.filter { opts.contains($0) }
                    let extras = strs.filter { !opts.contains($0) && !$0.isEmpty }
                    initMap[f.id] = .array(known.map { .string($0) })
                    if !extras.isEmpty {
                        customSelected.insert(f.id)
                        customText[f.id] = extras.joined(separator: "、")
                    }
                } else {
                    initMap[f.id] = existing
                }
            } else if let def = f.defaultValue {
                initMap[f.id] = def
            } else if f.type == "toggle" {
                initMap[f.id] = .bool(false)
            } else if f.type == "slider" {
                initMap[f.id] = .number(f.min ?? 0)
            } else if f.type == "multi_choice" {
                initMap[f.id] = .array([])
            }
        }
        values = initMap
    }

    private func currentDraftState() -> [String: JSONValue] {
        var out: [String: JSONValue] = [:]
        for f in fields {
            let val = resolvedValue(for: f)
            if val != .null {
                out[f.id] = val
            }
        }
        return out
    }

    private func syncDraftIfNeeded() {
        guard initialized && !isSeeding && !isSubmitted && !isSubmitting else { return }
        store.syncArtifactState(artifactID: card.id, state: currentDraftState(), config: settings.config)
    }

    private func resolvedValue(for f: FormField) -> JSONValue {
        if f.type == "single_choice", customSelected.contains(f.id) {
            return .string((customText[f.id] ?? "").trimmingCharacters(in: .whitespacesAndNewlines))
        }
        if f.type == "multi_choice" {
            var arr = (values[f.id]?.arrayValue ?? []).compactMap(\.stringValue)
            if customSelected.contains(f.id) {
                let extra = (customText[f.id] ?? "").trimmingCharacters(in: .whitespacesAndNewlines)
                if !extra.isEmpty && !arr.contains(extra) { arr.append(extra) }
            }
            return .array(arr.map { .string($0) })
        }
        return values[f.id] ?? .null
    }

    private func submitForm() {
        Haptics.send()
        var finalState: [String: JSONValue] = [:]
        var lines = ["【\(card.title)】"]
        for f in fields {
            let val = resolvedValue(for: f)
            if val == .null { continue }
            finalState[f.id] = val
            let unit = f.unit ?? ""
            let display: String
            switch val {
            case .array(let arr):
                let strs = arr.compactMap(\.stringValue)
                display = strs.isEmpty ? "未选择" : strs.joined(separator: "、")
            case .bool(let b):
                display = b ? "是" : "否"
            case .number(let d):
                display = (d.rounded() == d ? "\(Int(d))" : String(format: "%.1f", d)) + unit
            case .string(let s):
                display = s + unit
            default:
                display = "-"
            }
            lines.append("- \(f.label)：\(display)")
        }
        store.submitArtifact(
            artifactID: card.id,
            title: card.title,
            state: finalState,
            summary: lines.joined(separator: "\n"),
            config: settings.config
        )
    }

    @ViewBuilder
    private func fieldView(_ f: FormField) -> some View {
        VStack(alignment: .leading, spacing: 7) {
            if f.type != "toggle" {
                HStack(spacing: 4) {
                    Text(f.label)
                        .font(.system(size: 13.5, weight: .medium))
                        .foregroundStyle(Theme.ink)
                    if (f.required ?? false) && !isSubmitted {
                        Text("*")
                            .font(.system(size: 13, weight: .semibold))
                            .foregroundStyle(Theme.accent)
                    }
                    if f.type == "slider" {
                        Spacer()
                        let cur = values[f.id]?.doubleValue ?? f.min ?? 0
                        let txt = cur.rounded() == cur ? "\(Int(cur))" : String(format: "%.1f", cur)
                        Text(txt + (f.unit ?? ""))
                            .font(.system(size: 13.5, weight: .semibold, design: .rounded))
                            .foregroundStyle(Theme.accent)
                            .monospacedDigit()
                    }
                }
            }

            switch f.type {
            case "single_choice":
                singleChoiceView(f)
            case "multi_choice":
                multiChoiceView(f)
            case "toggle":
                Toggle(isOn: Binding(
                    get: { values[f.id]?.boolValue ?? false },
                    set: {
                        Haptics.selection()
                        values[f.id] = .bool($0)
                    }
                )) {
                    Text(f.label)
                        .font(.system(size: 14, weight: .medium))
                        .foregroundStyle(Theme.ink)
                }
                .tint(Theme.accent)
            case "slider":
                let lo = f.min ?? 0
                let hi = max(f.max ?? 100, lo + 1)
                let step = f.step ?? 1
                Slider(
                    value: Binding(
                        get: { values[f.id]?.doubleValue ?? lo },
                        set: { values[f.id] = .number($0) }
                    ),
                    in: lo...hi,
                    step: step
                )
                .tint(Theme.accent)
            default:
                TextField(f.placeholder ?? "请输入…", text: Binding(
                    get: { values[f.id]?.stringValue ?? "" },
                    set: { values[f.id] = .string($0) }
                ), axis: .vertical)
                .font(.system(size: 14.5))
                .foregroundStyle(Theme.ink)
                .tint(Theme.accent)
                .lineLimit(1...4)
                .padding(.horizontal, 11)
                .padding(.vertical, 9)
                .background(Theme.surfaceSubtle.opacity(0.7), in: RoundedRectangle(cornerRadius: 11, style: .continuous))
                .overlay {
                    RoundedRectangle(cornerRadius: 11, style: .continuous)
                        .strokeBorder(Theme.hairline, lineWidth: 0.7)
                }
            }
        }
    }

    private func singleChoiceView(_ f: FormField) -> some View {
        let opts = f.options ?? []
        let selected = customSelected.contains(f.id) ? nil : values[f.id]?.stringValue
        return VStack(alignment: .leading, spacing: 7) {
            LazyVGrid(columns: [GridItem(.adaptive(minimum: 115), spacing: 7)], spacing: 7) {
                ForEach(opts, id: \.self) { opt in
                    let isSel = (selected == opt)
                    Button {
                        Haptics.selection()
                        customSelected.remove(f.id)
                        values[f.id] = .string(opt)
                    } label: {
                        HStack(spacing: 6) {
                            Image(systemName: isSel ? "checkmark.circle.fill" : "circle")
                                .font(.system(size: 13.5))
                                .foregroundStyle(isSel ? Theme.accent : Theme.tertiaryInk)
                            Text(opt)
                                .font(.system(size: 13.5, weight: isSel ? .semibold : .regular))
                                .foregroundStyle(Theme.ink)
                                .lineLimit(2)
                                .multilineTextAlignment(.leading)
                            Spacer(minLength: 0)
                        }
                        .padding(.horizontal, 10)
                        .padding(.vertical, 9)
                        .background(
                            isSel ? Theme.accentSoft : Theme.surfaceSubtle.opacity(0.65),
                            in: RoundedRectangle(cornerRadius: 11, style: .continuous)
                        )
                        .overlay {
                            RoundedRectangle(cornerRadius: 11, style: .continuous)
                                .strokeBorder(isSel ? Theme.accent.opacity(0.6) : Theme.hairline, lineWidth: 0.8)
                        }
                    }
                    .buttonStyle(.plain)
                }

                if f.allowCustom ?? false {
                    let isOther = customSelected.contains(f.id)
                    Button {
                        Haptics.selection()
                        customSelected.insert(f.id)
                    } label: {
                        HStack(spacing: 6) {
                            Image(systemName: isOther ? "checkmark.circle.fill" : "pencil.circle")
                                .font(.system(size: 13.5))
                                .foregroundStyle(isOther ? Theme.accent : Theme.tertiaryInk)
                            Text("其他")
                                .font(.system(size: 13.5, weight: isOther ? .semibold : .regular))
                                .foregroundStyle(Theme.ink)
                            Spacer(minLength: 0)
                        }
                        .padding(.horizontal, 10)
                        .padding(.vertical, 9)
                        .background(
                            isOther ? Theme.accentSoft : Theme.surfaceSubtle.opacity(0.65),
                            in: RoundedRectangle(cornerRadius: 11, style: .continuous)
                        )
                        .overlay {
                            RoundedRectangle(cornerRadius: 11, style: .continuous)
                                .strokeBorder(isOther ? Theme.accent.opacity(0.6) : Theme.hairline, lineWidth: 0.8)
                        }
                    }
                    .buttonStyle(.plain)
                }
            }

            if (f.allowCustom ?? false) && customSelected.contains(f.id) {
                TextField(f.placeholder ?? "输入自定义选项…", text: Binding(
                    get: { customText[f.id] ?? "" },
                    set: { customText[f.id] = $0 }
                ))
                .font(.system(size: 14))
                .foregroundStyle(Theme.ink)
                .tint(Theme.accent)
                .padding(.horizontal, 11)
                .padding(.vertical, 8)
                .background(Theme.surfaceSubtle.opacity(0.7), in: RoundedRectangle(cornerRadius: 10, style: .continuous))
            }
        }
    }

    private func multiChoiceView(_ f: FormField) -> some View {
        let opts = f.options ?? []
        let chosen = Set((values[f.id]?.arrayValue ?? []).compactMap(\.stringValue))
        return VStack(alignment: .leading, spacing: 7) {
            LazyVGrid(columns: [GridItem(.adaptive(minimum: 115), spacing: 7)], spacing: 7) {
                ForEach(opts, id: \.self) { opt in
                    let isSel = chosen.contains(opt)
                    Button {
                        Haptics.selection()
                        var arr = (values[f.id]?.arrayValue ?? []).compactMap(\.stringValue)
                        if let idx = arr.firstIndex(of: opt) {
                            arr.remove(at: idx)
                        } else {
                            arr.append(opt)
                        }
                        values[f.id] = .array(arr.map { .string($0) })
                    } label: {
                        HStack(spacing: 6) {
                            Image(systemName: isSel ? "checkmark.square.fill" : "square")
                                .font(.system(size: 13.5))
                                .foregroundStyle(isSel ? Theme.accent : Theme.tertiaryInk)
                            Text(opt)
                                .font(.system(size: 13.5, weight: isSel ? .semibold : .regular))
                                .foregroundStyle(Theme.ink)
                                .lineLimit(2)
                                .multilineTextAlignment(.leading)
                            Spacer(minLength: 0)
                        }
                        .padding(.horizontal, 10)
                        .padding(.vertical, 9)
                        .background(
                            isSel ? Theme.accentSoft : Theme.surfaceSubtle.opacity(0.65),
                            in: RoundedRectangle(cornerRadius: 11, style: .continuous)
                        )
                        .overlay {
                            RoundedRectangle(cornerRadius: 11, style: .continuous)
                                .strokeBorder(isSel ? Theme.accent.opacity(0.6) : Theme.hairline, lineWidth: 0.8)
                        }
                    }
                    .buttonStyle(.plain)
                }

                if f.allowCustom ?? false {
                    let isOther = customSelected.contains(f.id)
                    Button {
                        Haptics.selection()
                        if isOther { customSelected.remove(f.id) } else { customSelected.insert(f.id) }
                    } label: {
                        HStack(spacing: 6) {
                            Image(systemName: isOther ? "checkmark.square.fill" : "square")
                                .font(.system(size: 13.5))
                                .foregroundStyle(isOther ? Theme.accent : Theme.tertiaryInk)
                            Text("补充其他")
                                .font(.system(size: 13.5, weight: isOther ? .semibold : .regular))
                                .foregroundStyle(Theme.ink)
                            Spacer(minLength: 0)
                        }
                        .padding(.horizontal, 10)
                        .padding(.vertical, 9)
                        .background(
                            isOther ? Theme.accentSoft : Theme.surfaceSubtle.opacity(0.65),
                            in: RoundedRectangle(cornerRadius: 11, style: .continuous)
                        )
                        .overlay {
                            RoundedRectangle(cornerRadius: 11, style: .continuous)
                                .strokeBorder(isOther ? Theme.accent.opacity(0.6) : Theme.hairline, lineWidth: 0.8)
                        }
                    }
                    .buttonStyle(.plain)
                }
            }

            if (f.allowCustom ?? false) && customSelected.contains(f.id) {
                TextField(f.placeholder ?? "输入补充项…", text: Binding(
                    get: { customText[f.id] ?? "" },
                    set: { customText[f.id] = $0 }
                ))
                .font(.system(size: 14))
                .foregroundStyle(Theme.ink)
                .tint(Theme.accent)
                .padding(.horizontal, 11)
                .padding(.vertical, 8)
                .background(Theme.surfaceSubtle.opacity(0.7), in: RoundedRectangle(cornerRadius: 10, style: .continuous))
            }
        }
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

    private var activeAccountArtifact: AccountArtifact? {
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
        activeAccountArtifact != nil || (artifact?.isAccountScoped ?? false)
    }

    var body: some View {
        NavigationStack {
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
            .ignoresSafeArea(edges: .bottom)
            .navigationTitle(title)
            .navigationBarTitleDisplayMode(.inline)
            .toolbar {
                ToolbarItem(placement: .topBarLeading) {
                    HStack(spacing: 12) {
                        ShareLink(item: fileURL) {
                            Image(systemName: "square.and.arrow.up")
                        }
                        if let artID = accountArtifact?.id ?? artifact?.id {
                            if isPinned {
                                Image(systemName: "pin.fill")
                                    .font(.system(size: 14))
                                    .foregroundStyle(Theme.accent)
                                    .accessibilityLabel("已固定到我的工件")
                            } else {
                                Button {
                                    Haptics.tap()
                                    Task {
                                        if let p = await store.promoteArtifact(id: artID, title: title, config: settings.config) {
                                            promotedItem = p
                                        }
                                    }
                                } label: {
                                    if store.promotingArtifacts.contains(artID) {
                                        ProgressView().controlSize(.mini).tint(Theme.accent)
                                    } else {
                                        Image(systemName: "pin")
                                    }
                                }
                                .accessibilityLabel("固定到我的工件")
                            }
                        }
                        if let acc = activeAccountArtifact, let onChat = onChatWithArtifact {
                            Button {
                                Haptics.selection()
                                onChat(acc)
                            } label: {
                                Image(systemName: "bubble.left.and.sparkles")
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
                ToolbarItem(placement: .confirmationAction) {
                    Button("完成") { dismiss() }
                }
            }
        }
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
            background: var(--xuyu-bg, #FAF9F5);
            color: var(--xuyu-ink, #191816);
          }
          @media (prefers-color-scheme: dark) {
            html:not([data-theme="light"]), html:not([data-theme="light"]) body {
              background: var(--xuyu-bg, #262624);
              color: var(--xuyu-ink, #EDEBE6);
            }
          }
          html[data-theme="dark"], html[data-theme="dark"] body {
            background: var(--xuyu-bg, #262624);
            color: var(--xuyu-ink, #EDEBE6);
          }
          svg { max-width: 100%; height: auto; display: block; }
        </style>
        </head>
        <body>\(svg)</body>
        </html>
        """
    }

    var body: some View {
        NavigationStack {
            LocalWebContentView(
                fileURL: nil,
                inlineHTML: isSVG ? Self.wrapSVG(code) : code,
                artifact: nil,
                onStateChange: { _ in },
                onSubmit: { _, _ in }
            )
            .background(Theme.background)
            .ignoresSafeArea(edges: .bottom)
            .navigationTitle(title)
            .navigationBarTitleDisplayMode(.inline)
            .toolbar {
                ToolbarItem(placement: .confirmationAction) {
                    Button("完成") { dismiss() }
                }
            }
        }
        .preferredColorScheme(settings.appearanceMode.colorScheme)
    }
}

private final class WeakScriptMessageHandler: NSObject, WKScriptMessageHandler {
    weak var target: WKScriptMessageHandler?
    init(target: WKScriptMessageHandler) { self.target = target }
    func userContentController(_ userContentController: WKUserContentController, didReceive message: WKScriptMessage) {
        target?.userContentController(userContentController, didReceive: message)
    }
}

private struct LocalWebContentView: UIViewRepresentable {
    let fileURL: URL?
    let inlineHTML: String?
    let artifact: FileAttachment?
    var inlineMode: Bool = false
    var onHeightChange: ((CGFloat) -> Void)? = nil
    let onStateChange: ([String: JSONValue]) -> Void
    let onSubmit: ([String: JSONValue], String?) -> Void

    @Environment(\.colorScheme) private var colorScheme

    private var themeName: String { colorScheme == .dark ? "dark" : "light" }
    private var uiStyle: UIUserInterfaceStyle { colorScheme == .dark ? .dark : .light }

    func makeCoordinator() -> Coordinator {
        Coordinator(initialTheme: themeName, onHeightChange: onHeightChange, onStateChange: onStateChange, onSubmit: onSubmit)
    }

    func makeUIView(context: Context) -> WKWebView {
        let cfg = WKWebViewConfiguration()
        cfg.allowsInlineMediaPlayback = true
        let ucc = WKUserContentController()

        if artifact != nil || inlineMode {
            ucc.add(WeakScriptMessageHandler(target: context.coordinator), name: "xuyuBridge")
        }

        // 1. 全量注入絮语浅色/深色主题桥接（同步软件外观、CSS 变量、data-theme 与 window.xuyu.theme）
        let themeJS = """
        (function() {
          var currentTheme = \(Self.jsString(themeName));
          var themeListeners = [];

          function ensureThemeBase() {
            var root = document.documentElement;
            if (!root) return;
            var host = document.head || root;
            if (!document.querySelector('meta[name="color-scheme"]')) {
              var m = document.createElement('meta');
              m.name = 'color-scheme';
              m.content = 'light dark';
              host.appendChild(m);
            }
            if (!document.getElementById('xuyu-theme-base')) {
              var st = document.createElement('style');
              st.id = 'xuyu-theme-base';
              st.textContent = [
                ':root, html[data-theme="light"] {',
                '  color-scheme: light;',
                '  --xuyu-bg: #FAF9F5;',
                '  --xuyu-surface: #FFFFFF;',
                '  --xuyu-surface-subtle: #F0EEE6;',
                '  --xuyu-ink: #191816;',
                '  --xuyu-secondary-ink: #6B6964;',
                '  --xuyu-tertiary-ink: #9C9992;',
                '  --xuyu-border: rgba(0, 0, 0, 0.09);',
                '  --xuyu-accent: #D97757;',
                '  --xuyu-accent-soft: #F7EAE4;',
                '}',
                'html[data-theme="dark"] {',
                '  color-scheme: dark;',
                '  --xuyu-bg: #262624;',
                '  --xuyu-surface: #30302E;',
                '  --xuyu-surface-subtle: #2D2D2B;',
                '  --xuyu-ink: #EDEBE6;',
                '  --xuyu-secondary-ink: #A6A39C;',
                '  --xuyu-tertiary-ink: #777570;',
                '  --xuyu-border: rgba(255, 255, 255, 0.11);',
                '  --xuyu-accent: #D97757;',
                '  --xuyu-accent-soft: #48342D;',
                '}',
                ':where(html, body) {',
                '  background-color: var(--xuyu-bg);',
                '  color: var(--xuyu-ink);',
                '}'
              ].join('\\n');
              host.insertBefore(st, host.firstChild);
            }
          }

          function applyTheme(next) {
            var t = (next === 'dark') ? 'dark' : 'light';
            var changed = (currentTheme !== t);
            currentTheme = t;
            ensureThemeBase();
            var root = document.documentElement;
            if (root) {
              root.setAttribute('data-theme', t);
              root.style.colorScheme = t;
              root.classList.toggle('dark', t === 'dark');
              root.classList.toggle('light', t === 'light');
            }
            if (window.xuyu) {
              window.xuyu.theme = t;
            }
            if (changed) {
              for (var i = 0; i < themeListeners.length; i++) {
                try { themeListeners[i](t); } catch (e) {}
              }
              try {
                window.dispatchEvent(new CustomEvent('xuyu:themechange', { detail: { theme: t } }));
              } catch (e) {}
            }
          }

          window.xuyu = Object.assign(window.xuyu || {}, {
            theme: currentTheme,
            onThemeChange: function(fn) {
              if (typeof fn === 'function') themeListeners.push(fn);
            }
          });
          window.__xuyuApplyTheme = applyTheme;

          applyTheme(currentTheme);
          document.addEventListener('DOMContentLoaded', function() { applyTheme(currentTheme); }, { once: true });
        })();
        """
        ucc.addUserScript(WKUserScript(source: themeJS, injectionTime: .atDocumentStart, forMainFrameOnly: true))

        // 2. 双向状态 Artifact 桥接与自动 DOM 采集（仅带 artifact 元数据时启用）
        if let art = artifact {
            let initJSON = JSONValue.encodeDictToJSONString(art.state ?? [:])
            let mode = art.mode ?? "synced"
            let status = art.status ?? "open"
            let js = """
            (function() {
              var initialState = \(initJSON);
              var lastManualAt = 0;
              var autoTimer = null;

              function postState(st) {
                try {
                  window.webkit.messageHandlers.xuyuBridge.postMessage({ type: 'setState', state: st });
                } catch (e) {}
              }

              window.xuyu = Object.assign(window.xuyu || {}, {
                artifactId: \(Self.jsString(art.id)),
                mode: \(Self.jsString(mode)),
                status: \(Self.jsString(status)),
                state: (initialState && typeof initialState === 'object' && !Array.isArray(initialState)) ? Object.assign({}, initialState) : {},
                _listeners: [],
                setState: function(next) {
                  if (!next || typeof next !== 'object' || Array.isArray(next)) return;
                  lastManualAt = Date.now();
                  this.state = Object.assign({}, next);
                  postState(this.state);
                  for (var i = 0; i < this._listeners.length; i++) {
                    try { this._listeners[i](this.state); } catch (e) {}
                  }
                },
                submit: function(payload, summary) {
                  var data = (payload && typeof payload === 'object' && !Array.isArray(payload)) ? payload : this.state;
                  this.state = Object.assign({}, data);
                  this.status = 'submitted';
                  try {
                    window.webkit.messageHandlers.xuyuBridge.postMessage({
                      type: 'submit',
                      state: this.state,
                      summary: (typeof summary === 'string') ? summary : ''
                    });
                  } catch (e) {}
                },
                onStateChange: function(fn) {
                  if (typeof fn === 'function') this._listeners.push(fn);
                }
              });

              function fieldKey(el) {
                if (!el || !el.tagName) return null;
                var tag = el.tagName.toLowerCase();
                if (tag !== 'input' && tag !== 'textarea' && tag !== 'select') return null;
                if (el.type === 'password' || el.type === 'file' || el.type === 'submit' || el.type === 'button') return null;
                return el.getAttribute('data-xuyu-key') || el.name || el.id || null;
              }

              function readControlValue(el) {
                var tag = el.tagName.toLowerCase();
                if (tag === 'select') {
                  if (el.multiple) {
                    return Array.prototype.slice.call(el.selectedOptions || []).map(function(o) { return o.value; });
                  }
                  return el.value;
                }
                if (el.type === 'checkbox') {
                  if (el.name) {
                    var peers = document.querySelectorAll('input[type="checkbox"][name="' + CSS.escape(el.name) + '"]');
                    if (peers.length > 1) {
                      return Array.prototype.slice.call(peers).filter(function(p) { return p.checked; }).map(function(p) { return p.value || 'on'; });
                    }
                  }
                  return !!el.checked;
                }
                if (el.type === 'radio') {
                  return el.checked ? el.value : undefined;
                }
                if (el.type === 'range' || el.type === 'number') {
                  var num = Number(el.value);
                  return isNaN(num) ? el.value : num;
                }
                return el.value;
              }

              function hydrateDOM() {
                var st = window.xuyu.state || {};
                var keys = Object.keys(st);
                if (!keys.length) return;
                var controls = document.querySelectorAll('input, textarea, select');
                for (var i = 0; i < controls.length; i++) {
                  var el = controls[i];
                  var k = fieldKey(el);
                  if (!k || !(k in st)) continue;
                  var val = st[k];
                  var tag = el.tagName.toLowerCase();
                  try {
                    if (el.type === 'checkbox') {
                      if (Array.isArray(val)) {
                        el.checked = val.indexOf(el.value) !== -1;
                      } else {
                        el.checked = !!val;
                      }
                    } else if (el.type === 'radio') {
                      el.checked = (String(el.value) === String(val));
                    } else if (tag === 'select' && el.multiple && Array.isArray(val)) {
                      for (var j = 0; j < el.options.length; j++) {
                        el.options[j].selected = val.indexOf(el.options[j].value) !== -1;
                      }
                    } else if (val !== null && val !== undefined) {
                      el.value = String(val);
                    }
                  } catch (e) {}
                }
              }

              function onAutoChange(ev) {
                var el = ev.target;
                var k = fieldKey(el);
                if (!k) return;
                var val = readControlValue(el);
                if (val === undefined) return;
                if (autoTimer) clearTimeout(autoTimer);
                autoTimer = setTimeout(function() {
                  if (Date.now() - lastManualAt < 120) return;
                  var next = Object.assign({}, window.xuyu.state || {});
                  next[k] = val;
                  window.xuyu.state = next;
                  postState(next);
                }, 220);
              }

              document.addEventListener('DOMContentLoaded', hydrateDOM, { once: true });
              document.addEventListener('input', onAutoChange, true);
              document.addEventListener('change', onAutoChange, true);
            })();
            """
            ucc.addUserScript(WKUserScript(source: js, injectionTime: .atDocumentStart, forMainFrameOnly: true))
        }
        // 3. 内联模式高度自适应监测（通知 SwiftUI 动态撑开或显示超长渐隐）
        if inlineMode {
            let resizeJS = """
            (function() {
              var lastH = 0;
              var timer = null;
              function report() {
                try {
                  var body = document.body;
                  var doc = document.documentElement;
                  if (!body || !doc) return;
                  var h = Math.max(body.scrollHeight || 0, body.offsetHeight || 0, doc.scrollHeight || 0);
                  if (h > 20 && Math.abs(h - lastH) > 4) {
                    lastH = h;
                    window.webkit.messageHandlers.xuyuBridge.postMessage({ type: 'resize', height: h });
                  }
                } catch (e) {}
              }
              function schedule() {
                if (timer) clearTimeout(timer);
                timer = setTimeout(report, 140);
              }
              window.addEventListener('DOMContentLoaded', function() {
                report();
                setTimeout(report, 260);
                setTimeout(report, 700);
                if (typeof ResizeObserver !== 'undefined' && document.body) {
                  try { new ResizeObserver(schedule).observe(document.body); } catch (e) {}
                }
                if (typeof MutationObserver !== 'undefined' && document.body) {
                  try { new MutationObserver(schedule).observe(document.body, { childList: true, subtree: true, attributes: true }); } catch (e) {}
                }
              });
              window.addEventListener('load', schedule);
            })();
            """
            ucc.addUserScript(WKUserScript(source: resizeJS, injectionTime: .atDocumentStart, forMainFrameOnly: true))
        }
        cfg.userContentController = ucc

        let web = WKWebView(frame: .zero, configuration: cfg)
        web.navigationDelegate = context.coordinator
        web.overrideUserInterfaceStyle = uiStyle
        web.isOpaque = false
        let bg = UIColor(Theme.background)
        web.backgroundColor = bg
        web.scrollView.backgroundColor = bg
        if inlineMode {
            web.scrollView.isScrollEnabled = false
            web.scrollView.bounces = false
        }
        if let html = inlineHTML {
            web.loadHTMLString(html, baseURL: fileURL?.deletingLastPathComponent())
        } else if let url = fileURL {
            web.loadFileURL(url, allowingReadAccessTo: url.deletingLastPathComponent())
        }
        return web
    }

    func updateUIView(_ uiView: WKWebView, context: Context) {
        context.coordinator.onHeightChange = onHeightChange
        context.coordinator.onStateChange = onStateChange
        context.coordinator.onSubmit = onSubmit
        uiView.overrideUserInterfaceStyle = uiStyle
        let bg = UIColor(Theme.background)
        uiView.backgroundColor = bg
        uiView.scrollView.backgroundColor = bg
        if inlineMode {
            uiView.scrollView.isScrollEnabled = false
            uiView.scrollView.bounces = false
        }
        if context.coordinator.lastTheme != themeName {
            context.coordinator.lastTheme = themeName
            uiView.evaluateJavaScript("window.__xuyuApplyTheme && window.__xuyuApplyTheme('\(themeName)');", completionHandler: nil)
        }
    }

    private static func jsString(_ s: String) -> String {
        let escaped = s
            .replacingOccurrences(of: "\\", with: "\\\\")
            .replacingOccurrences(of: "\"", with: "\\\"")
            .replacingOccurrences(of: "\n", with: "\\n")
        return "\"\(escaped)\""
    }

    final class Coordinator: NSObject, WKScriptMessageHandler, WKNavigationDelegate {
        var lastTheme: String
        var onHeightChange: ((CGFloat) -> Void)?
        var onStateChange: ([String: JSONValue]) -> Void
        var onSubmit: ([String: JSONValue], String?) -> Void

        init(initialTheme: String,
             onHeightChange: ((CGFloat) -> Void)?,
             onStateChange: @escaping ([String: JSONValue]) -> Void,
             onSubmit: @escaping ([String: JSONValue], String?) -> Void) {
            self.lastTheme = initialTheme
            self.onHeightChange = onHeightChange
            self.onStateChange = onStateChange
            self.onSubmit = onSubmit
        }

        func webView(_ webView: WKWebView, didFinish navigation: WKNavigation!) {
            webView.evaluateJavaScript("window.__xuyuApplyTheme && window.__xuyuApplyTheme('\(lastTheme)');", completionHandler: nil)
        }

        func userContentController(_ userContentController: WKUserContentController, didReceive message: WKScriptMessage) {
            guard message.name == "xuyuBridge",
                  let body = message.body as? [String: Any],
                  let type = body["type"] as? String else { return }
            if type == "resize" {
                let rawH = (body["height"] as? NSNumber)?.doubleValue ?? 0
                if rawH > 0 {
                    DispatchQueue.main.async { [weak self] in
                        self?.onHeightChange?(CGFloat(rawH))
                    }
                }
                return
            }
            let rawState = body["state"] as? [String: Any] ?? [:]
            let mapped = rawState.mapValues { JSONValue.fromAny($0) }
            if type == "setState" {
                DispatchQueue.main.async { [weak self] in
                    self?.onStateChange(mapped)
                }
            } else if type == "submit" {
                let summary = (body["summary"] as? String)?.trimmingCharacters(in: .whitespacesAndNewlines)
                DispatchQueue.main.async { [weak self] in
                    self?.onSubmit(mapped, (summary?.isEmpty ?? true) ? nil : summary)
                }
            }
        }
    }
}

// MARK: - 全屏缩放图片查看器

struct ImageDetailSheet: View {
    let image: UIImage
    let fileURL: URL
    @Environment(\.dismiss) private var dismiss
    @State private var scale: CGFloat = 1

    var body: some View {
        NavigationStack {
            ZStack {
                Color.black.ignoresSafeArea()
                Image(uiImage: image)
                    .resizable()
                    .scaledToFit()
                    .scaleEffect(scale)
                    .gesture(
                        MagnifyGesture()
                            .onChanged { value in
                                scale = min(max(value.magnification, 1), 4)
                            }
                            .onEnded { _ in
                                if scale < 1.05 {
                                    withAnimation(.snappy) { scale = 1 }
                                }
                            }
                    )
                    .onTapGesture(count: 2) {
                        withAnimation(.snappy) { scale = scale > 1 ? 1 : 2.2 }
                    }
            }
            .toolbar {
                ToolbarItem(placement: .topBarLeading) {
                    ShareLink(item: fileURL) {
                        Image(systemName: "square.and.arrow.up")
                            .foregroundStyle(.white)
                    }
                }
                ToolbarItem(placement: .confirmationAction) {
                    Button("完成") { dismiss() }
                }
            }
            .toolbarBackground(.hidden, for: .navigationBar)
        }
    }
}
