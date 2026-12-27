import QuickLook
import SwiftUI
import UIKit

/// An actual layout row, not a navigation-bar item controlled by the preview.
struct FilePreviewHeader<Actions: View>: View {
    let title: String
    let onClose: () -> Void
    @ViewBuilder var actions: () -> Actions

    var body: some View {
        HStack(spacing: 10) {
            Text(title)
                .font(.system(size: 15, weight: .semibold))
                .foregroundStyle(Theme.ink)
                .lineLimit(1)
                .frame(maxWidth: .infinity, alignment: .leading)
            actions()
                .foregroundStyle(Theme.ink)
            Button(action: onClose) {
                Image(systemName: "xmark")
                    .font(.system(size: 15, weight: .semibold))
                    .foregroundStyle(Theme.ink)
                    .frame(width: 40, height: 40)
                    .background(Theme.surfaceSubtle, in: Circle())
            }
            .buttonStyle(.plain)
            .accessibilityLabel("关闭预览")
            .fixedSize()
        }
        .padding(.leading, 16)
        .padding(.trailing, 12)
        .padding(.vertical, 6)
        .background(Theme.background)
        .overlay(alignment: .bottom) {
            Rectangle().fill(Theme.hairline).frame(height: 0.5)
        }
    }
}

/// Presents the loading page immediately. Dismissing it cancels the UI wait
/// only. A later open reuses the same in-flight transfer or completed cache.
struct ManagedFilePreview<Content: View>: View {
    let spec: FileDownloadSpec
    @ViewBuilder var content: (URL) -> Content

    @Environment(SettingsStore.self) private var settings
    @Environment(\.dismiss) private var dismiss
    @State private var manager = FileDownloadManager.shared
    @State private var localURL: URL?
    @State private var error: String?
    @State private var attempt = 0

    var body: some View {
        Group {
            if let url = localURL {
                content(url)
            } else {
                VStack(spacing: 0) {
                    FilePreviewHeader(title: spec.title, onClose: { dismiss() }) { EmptyView() }
                    Spacer()
                    VStack(spacing: 14) {
                        Image(systemName: error == nil ? "arrow.down.doc" : "exclamationmark.triangle")
                            .font(.system(size: 36, weight: .light))
                            .foregroundStyle(Theme.secondaryInk)
                        Text(spec.title)
                            .font(.headline)
                            .foregroundStyle(Theme.ink)
                            .multilineTextAlignment(.center)
                        if let error {
                            Text(error)
                                .font(.footnote)
                                .foregroundStyle(Theme.secondaryInk)
                                .multilineTextAlignment(.center)
                            Button("重新下载") { attempt += 1 }
                                .buttonStyle(.borderedProminent)
                        } else {
                            if let record = manager.status(spec), record.phase == .downloading {
                                DownloadProgressLine(record: record)
                            } else {
                                ProgressView().tint(Theme.accent)
                            }
                            Text("下载会在后台继续，可以先关闭预览。")
                                .font(.footnote)
                                .foregroundStyle(Theme.secondaryInk)
                        }
                    }
                    .padding(28)
                    .frame(maxWidth: 420)
                    Spacer()
                }
                .frame(maxWidth: .infinity, maxHeight: .infinity)
                .background(Theme.background)
            }
        }
        .task(id: "\(spec.id)-\(attempt)") {
            error = nil
            do {
                let url = try await manager.download(spec, config: settings.config)
                try Task.checkCancellation()
                localURL = url
            } catch is CancellationError {
                // The shared download is still running.
            } catch {
                if !Task.isCancelled { self.error = error.localizedDescription }
            }
        }
        .presentationDragIndicator(.visible)
    }
}

struct AttachmentDownloadSheet: View {
    let file: FileAttachment
    var interactive = false
    var accountArtifact: AccountArtifact? = nil
    var onChatWithArtifact: ((AccountArtifact) -> Void)? = nil

    @Environment(SettingsStore.self) private var settings

    var body: some View {
        ManagedFilePreview(spec: .attachment(file, config: settings.config)) { url in
            if file.isWebPreviewable {
                HTMLPreviewSheet(title: accountArtifact?.title ?? file.displayTitle,
                    fileURL: url, isSVG: file.isSVG,
                    artifact: interactive && file.isInteractive ? file : nil,
                    accountArtifact: accountArtifact, onChatWithArtifact: onChatWithArtifact)
            } else {
                LocalFilePreviewSheet(url: url, title: accountArtifact?.title ?? file.displayTitle)
            }
        }
    }
}

struct LocalFilePreviewSheet: View {
    let url: URL
    var title: String? = nil
    @Environment(\.dismiss) private var dismiss

    var body: some View {
        VStack(spacing: 0) {
            FilePreviewHeader(title: title ?? url.lastPathComponent, onClose: { dismiss() }) {
                ShareLink(item: url) {
                    Image(systemName: "square.and.arrow.up").frame(width: 36, height: 40)
                }
                .accessibilityLabel("分享文件")
            }
            if QLPreviewController.canPreview(url as NSURL) {
                NativeFileQuickLook(url: url)
                    .id(url)
                    .frame(maxWidth: .infinity, maxHeight: .infinity)
            } else {
                Spacer()
                Image(systemName: "doc")
                    .font(.system(size: 44, weight: .light))
                    .foregroundStyle(Theme.secondaryInk)
                Text("此格式无法直接预览")
                    .font(.headline)
                ShareLink(item: url) { Label("在其他 App 中打开", systemImage: "square.and.arrow.up") }
                    .padding()
                Spacer()
            }
        }
        .frame(maxWidth: .infinity, maxHeight: .infinity)
        .background(Theme.background)
        .presentationDragIndicator(.visible)
    }
}

private struct NativeFileQuickLook: UIViewControllerRepresentable {
    let url: URL

    func makeCoordinator() -> Coordinator { Coordinator(url: url) }

    func makeUIViewController(context: Context) -> QLPreviewController {
        let controller = QLPreviewController()
        controller.dataSource = context.coordinator
        return controller
    }

    func updateUIViewController(_ controller: QLPreviewController, context: Context) {
        if context.coordinator.url != url {
            context.coordinator.url = url
            controller.reloadData()
        }
    }

    final class Coordinator: NSObject, QLPreviewControllerDataSource {
        var url: URL
        init(url: URL) { self.url = url }
        func numberOfPreviewItems(in controller: QLPreviewController) -> Int { 1 }
        func previewController(_ controller: QLPreviewController, previewItemAt index: Int) -> QLPreviewItem {
            url as NSURL
        }
    }
}

private struct LocalPreviewItem: Identifiable {
    let url: URL
    var id: URL { url }
}

extension View {
    /// Replaces QuickLook's potentially disappearing native nav-bar close button.
    func stableFilePreview(_ url: Binding<URL?>) -> some View {
        sheet(item: Binding<LocalPreviewItem?>(
            get: { url.wrappedValue.map { LocalPreviewItem(url: $0) } },
            set: { url.wrappedValue = $0?.url }
        )) { item in
            LocalFilePreviewSheet(url: item.url)
        }
    }
}
