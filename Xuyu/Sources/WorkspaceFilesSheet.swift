import QuickLook
import SwiftUI

private struct WorkspacePreviewItem: Identifiable {
    var id: String { url.path }
    let url: URL
}

/// 可嵌入右侧抽屉「文件」标签页的本对话文件与产物浏览器：
/// 上半部分展示本对话已生成的产物（点击复用原生图片/网页/QuickLook 预览），
/// 下半部分展示本对话工作区文件（outbox / scratch / inbox）。
struct WorkspaceFilesTabView: View {
    @Environment(SettingsStore.self) private var settings

    let conversationID: String?
    let artifacts: [FileAttachment]

    @State private var files: [WorkspaceFileItem] = []
    @State private var loading = false
    @State private var downloadingPath: String?
    @State private var previewItem: WorkspacePreviewItem?
    @State private var errorMsg: String?

    private var grouped: [(String, String, [WorkspaceFileItem])] {
        let order = [("outbox", "输出产物"), ("scratch", "工作区文件"), ("inbox", "上传文件")]
        return order.compactMap { key, title in
            let subset = files.filter { $0.folder == key }
            return subset.isEmpty ? nil : (key, title, subset)
        }
    }

    var body: some View {
        ScrollView {
            VStack(alignment: .leading, spacing: 14) {
                if !artifacts.isEmpty {
                    VStack(alignment: .leading, spacing: 8) {
                        Text("本对话产物（\(artifacts.count)）")
                            .font(.system(size: 11.5, weight: .semibold))
                            .foregroundStyle(Theme.tertiaryInk)
                            .padding(.horizontal, 4)

                        ArtifactsListView(artifacts: artifacts)
                    }
                }

                VStack(alignment: .leading, spacing: 8) {
                    HStack {
                        Text("工作区文件")
                            .font(.system(size: 11.5, weight: .semibold))
                            .foregroundStyle(Theme.tertiaryInk)
                        Spacer()
                        if loading {
                            ProgressView()
                                .controlSize(.mini)
                                .tint(Theme.accent)
                        } else if conversationID != nil {
                            Button {
                                Haptics.selection()
                                Task { await reload() }
                            } label: {
                                Image(systemName: "arrow.clockwise")
                                    .font(.system(size: 11.5, weight: .medium))
                                    .foregroundStyle(Theme.secondaryInk)
                                    .frame(width: 24, height: 24)
                            }
                            .buttonStyle(.plain)
                            .accessibilityLabel("刷新文件列表")
                        }
                    }
                    .padding(.horizontal, 4)

                    if conversationID == nil {
                        emptyCard(text: "发送首条消息后，这里会自动同步对话文件与产物。")
                    } else if grouped.isEmpty && !loading {
                        emptyCard(text: "工作区暂无文件，智能体生成的脚本、表格与上传文件会出现在这里。")
                    } else {
                        ForEach(grouped, id: \.0) { _, title, items in
                            VStack(alignment: .leading, spacing: 6) {
                                Text(title)
                                    .font(.system(size: 11, weight: .medium))
                                    .foregroundStyle(Theme.tertiaryInk)
                                    .padding(.horizontal, 4)

                                VStack(spacing: 0) {
                                    ForEach(Array(items.enumerated()), id: \.element.id) { idx, file in
                                        if idx > 0 {
                                            Rectangle()
                                                .fill(Theme.hairline)
                                                .frame(height: 0.5)
                                                .padding(.leading, 50)
                                        }
                                        Button {
                                            openFile(file)
                                        } label: {
                                            HStack(spacing: 10) {
                                                Image(systemName: file.iconName)
                                                    .font(.system(size: 14.5, weight: .medium))
                                                    .foregroundStyle(Theme.ink)
                                                    .frame(width: 28, height: 28)
                                                    .background(Theme.surfaceSubtle, in: RoundedRectangle(cornerRadius: 8, style: .continuous))

                                                VStack(alignment: .leading, spacing: 2) {
                                                    Text(file.name)
                                                        .font(.system(size: 13.5, weight: .medium))
                                                        .foregroundStyle(Theme.ink)
                                                        .lineLimit(1)
                                                    Text("\(file.formattedSize) · \(relativeTime(file.modifiedDate))")
                                                        .font(.system(size: 11))
                                                        .foregroundStyle(Theme.tertiaryInk)
                                                }
                                                Spacer(minLength: 4)
                                                if downloadingPath == file.path {
                                                    ProgressView()
                                                        .controlSize(.mini)
                                                        .tint(Theme.accent)
                                                } else {
                                                    Image(systemName: "chevron.right")
                                                        .font(.system(size: 10.5, weight: .semibold))
                                                        .foregroundStyle(Theme.tertiaryInk)
                                                }
                                            }
                                            .padding(.horizontal, 11)
                                            .padding(.vertical, 9)
                                            .contentShape(Rectangle())
                                        }
                                        .buttonStyle(.plain)
                                    }
                                }
                                .background(Theme.surface, in: RoundedRectangle(cornerRadius: 14, style: .continuous))
                                .overlay {
                                    RoundedRectangle(cornerRadius: 14, style: .continuous)
                                        .strokeBorder(Theme.hairline, lineWidth: 0.7)
                                }
                            }
                        }
                    }
                }
            }
            .padding(.horizontal, 14)
            .padding(.vertical, 12)
        }
        .refreshable {
            await reload()
        }
        .task(id: conversationID) {
            await reload()
        }
        .sheet(item: $previewItem) { item in
            WorkspaceQuickLookSheet(url: item.url)
                .ignoresSafeArea()
                .preferredColorScheme(settings.appearanceMode.colorScheme)
        }
        .alert("无法打开文件", isPresented: Binding(get: { errorMsg != nil }, set: { if !$0 { errorMsg = nil } })) {
            Button("好", role: .cancel) {}
        } message: {
            Text(errorMsg ?? "")
        }
    }

    private func emptyCard(text: String) -> some View {
        Text(text)
            .font(.system(size: 12.5))
            .foregroundStyle(Theme.tertiaryInk)
            .multilineTextAlignment(.center)
            .frame(maxWidth: .infinity)
            .padding(.vertical, 20)
            .padding(.horizontal, 16)
            .background(Theme.surface, in: RoundedRectangle(cornerRadius: 14, style: .continuous))
            .overlay {
                RoundedRectangle(cornerRadius: 14, style: .continuous)
                    .strokeBorder(Theme.hairline, lineWidth: 0.7)
            }
    }

    private func reload() async {
        guard let conversationID, !conversationID.isEmpty else {
            files = []
            return
        }
        loading = true
        defer { loading = false }
        do {
            files = try await BackendAPI.listWorkspaceFiles(conversationID: conversationID, config: settings.config)
        } catch {
            errorMsg = error.localizedDescription
        }
    }

    private func openFile(_ file: WorkspaceFileItem) {
        guard let conversationID, downloadingPath == nil else { return }
        Haptics.tap()
        downloadingPath = file.path
        Task {
            defer { downloadingPath = nil }
            do {
                let localURL = try await BackendAPI.downloadWorkspaceFile(
                    conversationID: conversationID,
                    path: file.path,
                    name: file.name,
                    config: settings.config
                )
                previewItem = WorkspacePreviewItem(url: localURL)
            } catch {
                errorMsg = error.localizedDescription
            }
        }
    }

    private func relativeTime(_ date: Date) -> String {
        XuyuDateFormatters.relativeString(for: date)
    }
}

/// 兼容弹窗入口（复用 `WorkspaceFilesTabView`）。
struct WorkspaceFilesSheet: View {
    @Environment(SettingsStore.self) private var settings
    @Environment(\.dismiss) private var dismiss

    let conversationID: String
    var artifacts: [FileAttachment] = []

    var body: some View {
        NavigationStack {
            WorkspaceFilesTabView(conversationID: conversationID, artifacts: artifacts)
                .environment(settings)
                .background(Theme.background.ignoresSafeArea())
                .navigationTitle("本对话文件")
                .navigationBarTitleDisplayMode(.inline)
                .toolbar {
                    ToolbarItem(placement: .topBarTrailing) {
                        Button("完成") { dismiss() }
                            .font(.system(size: 15, weight: .semibold))
                    }
                }
        }
    }
}

private struct WorkspaceQuickLookSheet: UIViewControllerRepresentable {
    let url: URL

    func makeCoordinator() -> Coordinator { Coordinator(url: url) }

    func makeUIViewController(context: Context) -> UINavigationController {
        let ql = QLPreviewController()
        ql.dataSource = context.coordinator
        return UINavigationController(rootViewController: ql)
    }

    func updateUIViewController(_ uiViewController: UINavigationController, context: Context) {}

    final class Coordinator: NSObject, QLPreviewControllerDataSource {
        let url: URL
        init(url: URL) { self.url = url }

        func numberOfPreviewItems(in controller: QLPreviewController) -> Int { 1 }
        func previewController(_ controller: QLPreviewController, previewItemAt index: Int) -> QLPreviewItem {
            url as NSURL
        }
    }
}
