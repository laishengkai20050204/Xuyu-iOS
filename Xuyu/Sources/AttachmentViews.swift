import ImageIO
import QuickLook
import SwiftUI
import UIKit

// MARK: - 内存图片缓存，避免滚动重绘时重复解码磁盘文件

@MainActor
final class ImageMemoryCache {
    static let shared = ImageMemoryCache()
    private let cache = NSCache<NSString, UIImage>()

    private init() {
        cache.countLimit = 80
        cache.totalCostLimit = 64 * 1024 * 1024
    }

    func image(for key: String) -> UIImage? {
        cache.object(forKey: key as NSString)
    }

    func set(_ img: UIImage, for key: String) {
        let cost = img.cgImage.map { $0.bytesPerRow * $0.height }
            ?? Int(img.size.width * img.size.height * img.scale * img.scale * 4)
        cache.setObject(img, forKey: key as NSString, cost: cost)
    }

    nonisolated static func decodeDownsampled(url: URL, maxPixelSize: Int) -> UIImage? {
        let sourceOpts: [CFString: Any] = [kCGImageSourceShouldCache: false]
        if let src = CGImageSourceCreateWithURL(url as CFURL, sourceOpts as CFDictionary) {
            let thumbOpts: [CFString: Any] = [
                kCGImageSourceCreateThumbnailFromImageAlways: true,
                kCGImageSourceCreateThumbnailWithTransform: true,
                kCGImageSourceThumbnailMaxPixelSize: max(64, maxPixelSize),
                kCGImageSourceShouldCacheImmediately: true
            ]
            if let cg = CGImageSourceCreateThumbnailAtIndex(src, 0, thumbOpts as CFDictionary) {
                return UIImage(cgImage: cg)
            }
        }
        return UIImage(contentsOfFile: url.path)
    }

    func loadThumbnail(id: String, url: URL, maxPixelSize: Int) async -> UIImage? {
        let key = "\(id)@\(maxPixelSize)"
        if let cached = image(for: key) {
            return cached
        }
        let img = await Task.detached(priority: .userInitiated) {
            Self.decodeDownsampled(url: url, maxPixelSize: maxPixelSize)
        }.value
        if let img {
            set(img, for: key)
        }
        return img
    }

    func clear() {
        cache.removeAllObjects()
    }
}

private struct AttachmentWebPreviewItem: Identifiable {
    var id: String { "\(file.id)-\(url.path)" }
    let file: FileAttachment
    let url: URL
}

private struct AttachmentImagePreviewItem: Identifiable {
    let id = UUID()
    let image: UIImage
    let url: URL
}

// MARK: - 用户消息附件条（图片缩略图 + 任意文件胶囊）

struct UserAttachmentsView: View {
    let attachments: [FileAttachment]
    @Environment(SettingsStore.self) private var settings

    @State private var selectedFile: FileAttachment?
    @State private var fullImage: AttachmentImagePreviewItem?

    var body: some View {
        VStack(alignment: .trailing, spacing: 6) {
            let images = attachments.filter(\.isImage)
            let files = attachments.filter { !$0.isImage }

            if !images.isEmpty {
                HStack(spacing: 6) {
                    ForEach(images) { img in
                        AuthenticatedImageThumb(file: img, size: 118) { uiImg, url in
                            fullImage = AttachmentImagePreviewItem(image: uiImg, url: url)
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
                            DownloadCardStatus(spec: .attachment(file, config: settings.config))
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
        .sheet(item: $selectedFile) { file in
            AttachmentDownloadSheet(file: file)
                .environment(settings)
        }
        .fullScreenCover(item: $fullImage) { item in
            ImageDetailSheet(image: item.image, fileURL: item.url)
                .preferredColorScheme(settings.appearanceMode.colorScheme)
        }
    }

    private func openFile(_ file: FileAttachment) {
        Haptics.tap()
        selectedFile = file
    }

}

// MARK: - 智能体产物列表（内嵌位图 / 双向同步 HTML & SVG 预览卡 / 原生 QuickLook 文件卡）

struct ArtifactsListView: View {
    let artifacts: [FileAttachment]
    @Environment(ChatStore.self) private var store
    @Environment(SettingsStore.self) private var settings

    @State private var selectedFile: FileAttachment?
    @State private var webPreview: AttachmentWebPreviewItem?
    @State private var fullImage: AttachmentImagePreviewItem?

    var body: some View {
        VStack(alignment: .leading, spacing: 10) {
            ForEach(artifacts) { item in
                if item.isImage {
                    AuthenticatedImageBlock(file: item) { img, url in
                        fullImage = AttachmentImagePreviewItem(image: img, url: url)
                    }
                } else if item.isWebPreviewable {
                    InlineWebArtifactCard(file: item) { localURL in
                        webPreview = AttachmentWebPreviewItem(file: item, url: localURL)
                    }
                } else {
                    artifactCard(item)
                }
            }
        }
        .sheet(item: $selectedFile) { file in
            AttachmentDownloadSheet(file: file, interactive: true)
                .environment(store)
                .environment(settings)
        }
        .sheet(item: $webPreview) { item in
            HTMLPreviewSheet(
                title: item.file.displayTitle,
                fileURL: item.url,
                isSVG: item.file.isSVG,
                artifact: item.file.isInteractive ? item.file : nil
            )
            .environment(store)
            .environment(settings)
            .tint(Theme.accent)
            .preferredColorScheme(settings.appearanceMode.colorScheme)
        }
        .fullScreenCover(item: $fullImage) { item in
            ImageDetailSheet(image: item.image, fileURL: item.url)
                .preferredColorScheme(settings.appearanceMode.colorScheme)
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
                            Image(systemName: "bookmark.fill")
                                .font(.system(size: 10))
                                .foregroundStyle(Theme.accent)
                        }
                    }
                    Text(subtitle(for: item))
                        .font(.system(size: 12))
                        .foregroundStyle(Theme.secondaryInk)
                    DownloadCardStatus(spec: .attachment(item, config: settings.config))
                }

                Spacer(minLength: 8)

                Text(actionBadge(for: item))
                    .font(.system(size: 12.5, weight: .semibold))
                    .foregroundStyle(item.isSubmitted ? Theme.secondaryInk : Theme.accent)
                    .padding(.horizontal, 10)
                    .padding(.vertical, 5)
                    .background((item.isSubmitted ? Theme.surfaceSubtle : Theme.accentSoft), in: Capsule())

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
                Button {
                    Task {
                        _ = await store.unpromoteArtifact(id: item.id, config: settings.config)
                    }
                } label: {
                    Label("从「我的工件」移除", systemImage: "bookmark.slash")
                }
            } else {
                Button {
                    Task {
                        _ = await store.promoteArtifact(id: item.id, title: item.displayTitle, config: settings.config)
                    }
                } label: {
                    Label("保存到「我的工件」", systemImage: "bookmark")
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
        selectedFile = item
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
    @State private var retry = 0
    @State private var downloads = FileDownloadManager.shared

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
                            if let localURL, FileManager.default.fileExists(atPath: localURL.path) {
                                Haptics.tap()
                                onTap(image, localURL)
                            } else {
                                retry += 1
                            }
                        }
                } else if failed {
                    Button { retry += 1 } label: {
                        Label("图片加载失败，重试", systemImage: "photo.badge.exclamationmark")
                            .font(.footnote)
                            .foregroundStyle(Theme.secondaryInk)
                            .padding(24)
                    }
                } else if let record = downloads.status(.attachment(file, config: settings.config)), record.phase == .downloading {
                    DownloadProgressLine(record: record).padding(24)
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
        .task(id: FileDownloadSpec.attachment(file, config: settings.config).id + "-\(retry)") {
            image = nil
            localURL = nil
            failed = false
            await load()
        }
    }

    private func load() async {
        let maxPx = 1200
        let fileKey = FileDownloadSpec.attachment(file, config: settings.config).id
        let cacheKey = "\(fileKey)@\(maxPx)"
        if let cached = ImageMemoryCache.shared.image(for: cacheKey) {
            image = cached
        }
        do {
            let url = try await BackendAPI.downloadFile(file, config: settings.config)
            try Task.checkCancellation()
            localURL = url
            if image == nil {
                let thumbnail = await ImageMemoryCache.shared.loadThumbnail(id: fileKey, url: url, maxPixelSize: maxPx)
                if !Task.isCancelled { image = thumbnail }
            }
        } catch {
            if !Task.isCancelled { failed = (image == nil) }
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
    @State private var failed = false
    @State private var retry = 0
    @State private var downloads = FileDownloadManager.shared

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
            } else if failed {
                Button { retry += 1 } label: {
                    Image(systemName: "arrow.clockwise").foregroundStyle(Theme.secondaryInk)
                }
                .accessibilityLabel("重试图片下载")
            } else if let record = downloads.status(.attachment(file, config: settings.config)), record.phase == .downloading {
                DownloadProgressLine(record: record, compact: true).padding(8)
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
        .task(id: FileDownloadSpec.attachment(file, config: settings.config).id + "-\(retry)") {
            image = nil
            localURL = nil
            failed = false
            let maxPx = Int(ceil(size * 3))
            let fileKey = FileDownloadSpec.attachment(file, config: settings.config).id
            let cacheKey = "\(fileKey)@\(maxPx)"
            if let cached = ImageMemoryCache.shared.image(for: cacheKey) { image = cached }
            do {
                let url = try await BackendAPI.downloadFile(file, config: settings.config)
                try Task.checkCancellation()
                localURL = url
                if image == nil {
                    let thumbnail = await ImageMemoryCache.shared.loadThumbnail(id: fileKey, url: url, maxPixelSize: maxPx)
                if !Task.isCancelled { image = thumbnail }
                }
            } catch {
                if !Task.isCancelled { failed = (image == nil) }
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

// MARK: - 全屏缩放图片查看器

struct ImageDetailSheet: View {
    let image: UIImage
    let fileURL: URL
    @Environment(\.dismiss) private var dismiss
    @State private var scale: CGFloat = 1
    @State private var displayImage: UIImage?

    var body: some View {
        VStack(spacing: 0) {
            FilePreviewHeader(title: fileURL.lastPathComponent, onClose: { dismiss() }) {
                ShareLink(item: fileURL) {
                    Image(systemName: "square.and.arrow.up").frame(width: 36, height: 40)
                }
                .accessibilityLabel("分享图片")
            }
            .environment(\.colorScheme, .dark)
            ZStack {
                Color.black
                Image(uiImage: displayImage ?? image)
                    .resizable()
                    .scaledToFit()
                    .scaleEffect(scale)
                    .gesture(
                        MagnifyGesture()
                            .onChanged { value in scale = min(max(value.magnification, 1), 4) }
                            .onEnded { _ in
                                if scale < 1.05 { withAnimation(.snappy) { scale = 1 } }
                            }
                    )
                    .onTapGesture(count: 2) {
                        withAnimation(.snappy) { scale = scale > 1 ? 1 : 2.2 }
                    }
            }
            .frame(maxWidth: .infinity, maxHeight: .infinity)
            .clipped()
            .task(id: fileURL) {
                let url = fileURL
                if let hiRes = await Task.detached(priority: .userInitiated, operation: {
                    ImageMemoryCache.decodeDownsampled(url: url, maxPixelSize: 2400)
                }).value, !Task.isCancelled {
                    displayImage = hiRes
                }
            }
        }
        .background(Color.black.ignoresSafeArea())

    }
}
