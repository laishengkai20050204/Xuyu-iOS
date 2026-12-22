import QuickLook
import SwiftUI

/// 本对话工作区文件浏览器（outbox / scratch / inbox），原生 QuickLook 预览 + 分享/保存。
struct WorkspaceFilesSheet: View {
    @Environment(SettingsStore.self) private var settings
    @Environment(\.dismiss) private var dismiss

    let conversationID: String

    @State private var files: [WorkspaceFileItem] = []
    @State private var loading = false
    @State private var downloadingPath: String?
    @State private var previewURL: URL?
    @State private var errorMsg: String?

    private var grouped: [(String, String, [WorkspaceFileItem])] {
        let order = [("outbox", "输出产物"), ("scratch", "工作区文件"), ("inbox", "上传文件")]
        return order.compactMap { key, title in
            let subset = files.filter { $0.folder == key }
            return subset.isEmpty ? nil : (key, title, subset)
        }
    }

    var body: some View {
        NavigationStack {
            Group {
                if loading && files.isEmpty {
                    ProgressView()
                        .tint(Theme.accent)
                        .frame(maxWidth: .infinity, maxHeight: .infinity)
                } else if files.isEmpty {
                    VStack(spacing: 10) {
                        Image(systemName: "folder")
                            .font(.system(size: 32, weight: .light))
                            .foregroundStyle(Theme.tertiaryInk)
                        Text("工作区暂无文件")
                            .font(.headline)
                            .foregroundStyle(Theme.ink)
                        Text("智能体生成的脚本、表格和导出文件会出现在这里。")
                            .font(.subheadline)
                            .foregroundStyle(Theme.secondaryInk)
                            .multilineTextAlignment(.center)
                            .padding(.horizontal, 36)
                    }
                    .frame(maxWidth: .infinity, maxHeight: .infinity)
                } else {
                    List {
                        ForEach(grouped, id: \.0) { _, title, items in
                            Section(title) {
                                ForEach(items) { file in
                                    Button {
                                        openFile(file)
                                    } label: {
                                        HStack(spacing: 12) {
                                            Image(systemName: file.iconName)
                                                .font(.system(size: 16, weight: .medium))
                                                .foregroundStyle(Theme.accent)
                                                .frame(width: 30, height: 30)
                                                .background(Theme.surfaceSubtle, in: RoundedRectangle(cornerRadius: 8, style: .continuous))

                                            VStack(alignment: .leading, spacing: 3) {
                                                Text(file.name)
                                                    .font(.system(size: 14.5, weight: .medium))
                                                    .foregroundStyle(Theme.ink)
                                                    .lineLimit(1)
                                                Text("\(file.formattedSize) · \(relativeTime(file.modifiedDate))")
                                                    .font(.system(size: 12))
                                                    .foregroundStyle(Theme.tertiaryInk)
                                            }
                                            Spacer(minLength: 6)
                                            if downloadingPath == file.path {
                                                ProgressView()
                                                    .controlSize(.small)
                                                    .tint(Theme.accent)
                                            } else {
                                                Image(systemName: "chevron.right")
                                                    .font(.system(size: 11, weight: .semibold))
                                                    .foregroundStyle(Theme.tertiaryInk)
                                            }
                                        }
                                        .contentShape(Rectangle())
                                    }
                                    .buttonStyle(.plain)
                                    .listRowBackground(Theme.surface)
                                }
                            }
                        }
                    }
                    .scrollContentBackground(.hidden)
                    .refreshable { await reload() }
                }
            }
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
        .task { await reload() }
        .sheet(isPresented: Binding(get: { previewURL != nil }, set: { if !$0 { previewURL = nil } })) {
            if let url = previewURL {
                WorkspaceQuickLookSheet(url: url)
                    .ignoresSafeArea()
            }
        }
        .alert("无法打开文件", isPresented: Binding(get: { errorMsg != nil }, set: { if !$0 { errorMsg = nil } })) {
            Button("好", role: .cancel) {}
        } message: {
            Text(errorMsg ?? "")
        }
    }

    private func reload() async {
        loading = true
        defer { loading = false }
        do {
            files = try await BackendAPI.listWorkspaceFiles(conversationID: conversationID, config: settings.config)
        } catch {
            errorMsg = error.localizedDescription
        }
    }

    private func openFile(_ file: WorkspaceFileItem) {
        guard downloadingPath == nil else { return }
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
                previewURL = localURL
            } catch {
                errorMsg = error.localizedDescription
            }
        }
    }

    private func relativeTime(_ date: Date) -> String {
        let fmt = RelativeDateTimeFormatter()
        fmt.locale = Locale(identifier: "zh_CN")
        fmt.unitsStyle = .short
        return fmt.localizedString(for: date, relativeTo: Date())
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
