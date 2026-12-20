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
}

// MARK: - 用户消息附件条（图片缩略图 + 任意文件胶囊）

struct UserAttachmentsView: View {
    let attachments: [FileAttachment]
    @Environment(SettingsStore.self) private var settings

    @State private var quickLookURL: URL?
    @State private var webPreview: (title: String, url: URL, isSVG: Bool)?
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
                HTMLPreviewSheet(title: item.title, fileURL: item.url, isSVG: item.isSVG)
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
                    webPreview = (file.displayTitle, url, file.isSVG)
                } else {
                    quickLookURL = url
                }
            }
        }
    }
}

// MARK: - 智能体产物列表（内嵌位图 / HTML & SVG 交互预览卡 / 原生 QuickLook 文件卡）

struct ArtifactsListView: View {
    let artifacts: [FileAttachment]
    @Environment(SettingsStore.self) private var settings

    @State private var quickLookURL: URL?
    @State private var webPreview: (title: String, url: URL, isSVG: Bool)?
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
                } else {
                    artifactCard(item)
                }
            }
        }
        .quickLookPreview($quickLookURL)
        .sheet(isPresented: Binding(get: { webPreview != nil }, set: { if !$0 { webPreview = nil } })) {
            if let item = webPreview {
                HTMLPreviewSheet(title: item.title, fileURL: item.url, isSVG: item.isSVG)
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
                    Text(item.displayTitle)
                        .font(.system(size: 14.5, weight: .medium))
                        .foregroundStyle(Theme.ink)
                        .lineLimit(1)
                    Text(subtitle(for: item))
                        .font(.system(size: 12))
                        .foregroundStyle(Theme.secondaryInk)
                }

                Spacer(minLength: 8)

                if loadingID == item.id {
                    ProgressView().controlSize(.small).tint(Theme.accent)
                } else {
                    Text(item.isWebPreviewable ? "打开" : "预览")
                        .font(.system(size: 12.5, weight: .semibold))
                        .foregroundStyle(Theme.accent)
                        .padding(.horizontal, 10)
                        .padding(.vertical, 5)
                        .background(Theme.accentSoft, in: Capsule())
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
    }

    private func subtitle(for item: FileAttachment) -> String {
        if item.isSVG { return "矢量图预览 · \(item.formattedSize)" }
        if item.isHTML { return "交互式预览 · \(item.formattedSize)" }
        return "\(item.fileExtension) · \(item.formattedSize)"
    }

    private func openArtifact(_ item: FileAttachment) {
        Haptics.tap()
        loadingID = item.id
        Task {
            defer { loadingID = nil }
            do {
                let localURL = try await BackendAPI.downloadFile(item, config: settings.config)
                if item.isWebPreviewable {
                    webPreview = (item.displayTitle, localURL, item.isSVG)
                } else {
                    quickLookURL = localURL
                }
            } catch {
                errorTip = error.localizedDescription
            }
        }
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

// MARK: - 原生结构化卡片（指标 / 键值 / 清单）

struct NativeCardView: View {
    let card: ArtifactCard
    @State private var checkedState: [String: Bool] = [:]

    var body: some View {
        VStack(alignment: .leading, spacing: 10) {
            Text(card.title)
                .font(.system(size: 13.5, weight: .semibold))
                .foregroundStyle(Theme.secondaryInk)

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
                VStack(alignment: .leading, spacing: 8) {
                    ForEach(card.items) { item in
                        let isOn = checkedState[item.id] ?? (item.checked ?? false)
                        Button {
                            Haptics.selection()
                            checkedState[item.id] = !isOn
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

// MARK: - 交互式 HTML & SVG 产物预览（类 Claude Artifacts）

struct HTMLPreviewSheet: View {
    let title: String
    let fileURL: URL
    var isSVG: Bool = false
    @Environment(\.dismiss) private var dismiss

    var body: some View {
        NavigationStack {
            LocalWebContentView(fileURL: fileURL, inlineHTML: isSVG ? svgWrappedHTML() : nil)
                .ignoresSafeArea(edges: .bottom)
                .navigationTitle(title)
                .navigationBarTitleDisplayMode(.inline)
                .toolbar {
                    ToolbarItem(placement: .topBarLeading) {
                        ShareLink(item: fileURL) {
                            Image(systemName: "square.and.arrow.up")
                        }
                    }
                    ToolbarItem(placement: .confirmationAction) {
                        Button("完成") { dismiss() }
                    }
                }
        }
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
    @Environment(\.dismiss) private var dismiss

    static func wrapSVG(_ svg: String) -> String {
        """
        <!doctype html>
        <html>
        <head>
        <meta name="viewport" content="width=device-width, initial-scale=1.0, maximum-scale=5.0, user-scalable=yes">
        <style>
          html, body {
            margin: 0; padding: 16px; min-height: 100vh; box-sizing: border-box;
            display: flex; align-items: center; justify-content: center;
            background: #FAF9F5;
          }
          @media (prefers-color-scheme: dark) {
            html, body { background: #262624; }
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
            LocalWebContentView(fileURL: nil, inlineHTML: isSVG ? Self.wrapSVG(code) : code)
                .ignoresSafeArea(edges: .bottom)
                .navigationTitle(title)
                .navigationBarTitleDisplayMode(.inline)
                .toolbar {
                    ToolbarItem(placement: .confirmationAction) {
                        Button("完成") { dismiss() }
                    }
                }
        }
    }
}

private struct LocalWebContentView: UIViewRepresentable {
    let fileURL: URL?
    let inlineHTML: String?

    func makeUIView(context: Context) -> WKWebView {
        let cfg = WKWebViewConfiguration()
        cfg.allowsInlineMediaPlayback = true
        let web = WKWebView(frame: .zero, configuration: cfg)
        web.isOpaque = false
        web.backgroundColor = .clear
        if let html = inlineHTML {
            web.loadHTMLString(html, baseURL: fileURL?.deletingLastPathComponent())
        } else if let url = fileURL {
            web.loadFileURL(url, allowingReadAccessTo: url.deletingLastPathComponent())
        }
        return web
    }

    func updateUIView(_ uiView: WKWebView, context: Context) {}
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
