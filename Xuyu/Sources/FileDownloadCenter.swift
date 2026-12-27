import SwiftUI

struct FileDownloadCenter: View {
    @Environment(SettingsStore.self) private var settings
    @State private var manager = FileDownloadManager.shared
    @State private var cacheBytes: Int64 = 0
    @State private var confirmClear = false
    @State private var previewURL: URL?
    @State private var error: String?

    private var records: [FileDownloadRecord] { manager.records(for: settings.config) }
    private var readyCount: Int { records.filter { $0.phase == .ready }.count }
    private var activeCount: Int { records.filter { $0.phase == .downloading }.count }

    var body: some View {
        List {
            Section {
                HStack {
                    Label("本地缓存", systemImage: "internaldrive")
                    Spacer()
                    Text(ByteCountFormatter.string(fromByteCount: cacheBytes, countStyle: .file))
                        .foregroundStyle(Theme.secondaryInk)
                        .monospacedDigit()
                }
                Button(role: .destructive) {
                    confirmClear = true
                } label: {
                    Label("清理已下载缓存", systemImage: "trash")
                }
                .disabled(cacheBytes == 0)
            } footer: {
                Text("文件按登录账号和版本隔离保存；清理缓存不会删除服务器文件，也不会中断正在下载的任务。")
            }

            Section("下载任务（\(activeCount) 个进行中）") {
                if records.isEmpty {
                    Text("暂无下载任务。在对话或工件中打开文件即可开始下载。")
                        .font(.footnote)
                        .foregroundStyle(Theme.secondaryInk)
                }
                ForEach(records) { record in
                    VStack(alignment: .leading, spacing: 8) {
                        HStack {
                            Text(record.spec.title).font(.subheadline.weight(.medium)).lineLimit(2)
                            Spacer(minLength: 8)
                            switch record.phase {
                            case .downloading:
                                Text("下载中").font(.caption).foregroundStyle(Theme.secondaryInk)
                            case .ready:
                                Button("打开") {
                                    previewURL = FileDownloadManager.cachedURL(record.spec)
                                }
                                .font(.caption.weight(.semibold))
                                .buttonStyle(.borderless)
                            case .failed:
                                Button("重试") { retry(record.spec) }
                                    .font(.caption.weight(.semibold))
                                    .buttonStyle(.borderless)
                            }
                        }
                        switch record.phase {
                        case .downloading:
                            DownloadProgressLine(record: record)
                        case .ready:
                            Label(ByteCountFormatter.string(fromByteCount: record.total, countStyle: .file) + " · 已缓存",
                                  systemImage: "checkmark.circle")
                                .font(.caption)
                                .foregroundStyle(Theme.secondaryInk)
                        case .failed:
                            Text(record.error ?? "下载失败")
                                .font(.caption)
                                .foregroundStyle(Theme.destructive)
                        }
                    }
                    .padding(.vertical, 4)
                }
            }
        }
        .navigationTitle("文件下载与缓存")
        .navigationBarTitleDisplayMode(.inline)
        .task(id: "\(FileDownloadSpec.accountScope(settings.config))-\(readyCount)") {
            manager.activate()
            await manager.restoreCachedRecords(config: settings.config)
            let scope = FileDownloadSpec.accountScope(settings.config)
            cacheBytes = await Task.detached(priority: .utility) {
                FileDownloadManager.cacheBytes(scope: scope)
            }.value
        }
        .confirmationDialog("清理本地文件缓存？", isPresented: $confirmClear, titleVisibility: .visible) {
            Button("清理当前账号缓存", role: .destructive) {
                do {
                    try manager.clearCache(config: settings.config)
                    cacheBytes = 0
                } catch {
                    self.error = error.localizedDescription
                }
            }
            Button("取消", role: .cancel) {}
        } message: {
            Text("下载中的文件不会被清理，服务器文件将保留。")
        }
        .stableFilePreview($previewURL)
        .alert("下载提示", isPresented: Binding(get: { error != nil }, set: { if !$0 { error = nil } })) {
            Button("好", role: .cancel) {}
        } message: {
            Text(error ?? "")
        }
    }

    private func retry(_ spec: FileDownloadSpec) {
        let config = settings.config
        Task {
            do { _ = try await manager.download(spec, config: config) }
            catch { self.error = error.localizedDescription }
        }
    }
}
