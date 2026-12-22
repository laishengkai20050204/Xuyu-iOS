import AuthenticationServices
import SwiftUI

// MARK: - 自定义 MCP 服务管理页（按账号隔离，支持 HTTP / SSE / Stdio、连通测试与 JSON 一键导入）

struct MCPSettingsView: View {
    @Environment(SettingsStore.self) private var settings

    @Binding var servers: [MCPServerItem]
    @Binding var allowStdio: Bool

    @State private var loading = false
    @State private var testingIDs: Set<String> = []
    @State private var authorizingIDs: Set<String> = []
    @State private var testResults: [String: MCPTestResult] = [:]
    @State private var testErrors: [String: String] = [:]
    @State private var editingServer: MCPServerItem?
    @State private var showNewEditor = false
    @State private var showImportSheet = false
    @State private var alertMsg: String?

    var body: some View {
        ScrollView {
            VStack(alignment: .leading, spacing: 14) {
                if loading && servers.isEmpty {
                    ProgressView()
                        .tint(Theme.accent)
                        .frame(maxWidth: .infinity)
                        .padding(.vertical, 40)
                } else if servers.isEmpty {
                    emptyView
                } else {
                    VStack(spacing: 12) {
                        ForEach(servers) { item in
                            serverCard(item)
                        }
                    }
                }
            }
            .padding(.horizontal, 16)
            .padding(.vertical, 14)
        }
        .background(Theme.background)
        .navigationTitle("自定义 MCP")
        .navigationBarTitleDisplayMode(.inline)
        .toolbar {
            ToolbarItem(placement: .topBarTrailing) {
                Menu {
                    Button {
                        showNewEditor = true
                    } label: {
                        Label("新建 MCP 服务", systemImage: "plus.circle")
                    }
                    Button {
                        showImportSheet = true
                    } label: {
                        Label("粘贴 JSON 导入", systemImage: "doc.on.clipboard")
                    }
                } label: {
                    Image(systemName: "plus")
                        .font(.system(size: 16, weight: .semibold))
                }
            }
        }
        .refreshable { await reload() }
        .task { await reload() }
        .sheet(isPresented: $showNewEditor) {
            MCPEditorSheet(existing: nil, allowStdio: allowStdio) { saved in
                upsertLocal(saved)
            }
            .environment(settings)
            .tint(Theme.accent)
            .preferredColorScheme(settings.appearanceMode.colorScheme)
        }
        .sheet(item: $editingServer) { target in
            MCPEditorSheet(existing: target, allowStdio: allowStdio) { saved in
                upsertLocal(saved)
            }
            .environment(settings)
            .tint(Theme.accent)
            .preferredColorScheme(settings.appearanceMode.colorScheme)
        }
        .sheet(isPresented: $showImportSheet) {
            MCPImportSheet { list in
                servers = list
            }
            .environment(settings)
            .tint(Theme.accent)
            .preferredColorScheme(settings.appearanceMode.colorScheme)
        }
        .alert("操作提示", isPresented: Binding(get: { alertMsg != nil }, set: { if !$0 { alertMsg = nil } })) {
            Button("好", role: .cancel) {}
        } message: {
            Text(alertMsg ?? "")
        }
    }

    private var emptyView: some View {
        VStack(spacing: 14) {
            ZStack {
                Circle()
                    .fill(Theme.accentSoft)
                    .frame(width: 56, height: 56)
                Image(systemName: "puzzlepiece.extension")
                    .font(.system(size: 24))
                    .foregroundStyle(Theme.accent)
            }
            Text("还没有自定义 MCP")
                .font(.headline)
                .foregroundStyle(Theme.ink)

            HStack(spacing: 10) {
                Button {
                    showNewEditor = true
                } label: {
                    Label("新建 MCP", systemImage: "plus")
                        .font(.subheadline.weight(.semibold))
                        .foregroundStyle(Theme.onAccent)
                        .padding(.horizontal, 16)
                        .padding(.vertical, 10)
                        .background(Theme.accent, in: Capsule())
                }
                .buttonStyle(PressableStyle(scale: 0.96))

                Button {
                    showImportSheet = true
                } label: {
                    Label("导入 JSON", systemImage: "doc.on.clipboard")
                        .font(.subheadline.weight(.semibold))
                        .foregroundStyle(Theme.ink)
                        .padding(.horizontal, 16)
                        .padding(.vertical, 10)
                        .background(Theme.surface, in: Capsule())
                        .overlay {
                            Capsule().strokeBorder(Theme.hairline, lineWidth: 0.8)
                        }
                }
                .buttonStyle(PressableStyle(scale: 0.96))
            }
            .padding(.top, 4)
        }
        .frame(maxWidth: .infinity)
        .padding(.vertical, 36)
        .padding(.horizontal, 12)
    }

    private func serverCard(_ item: MCPServerItem) -> some View {
        let testing = testingIDs.contains(item.id)
        let testRes = testResults[item.id]
        let testErr = testErrors[item.id]

        return VStack(alignment: .leading, spacing: 10) {
            HStack(alignment: .center, spacing: 10) {
                VStack(alignment: .leading, spacing: 4) {
                    HStack(spacing: 7) {
                        Text(item.name)
                            .font(.system(size: 15.5, weight: .semibold))
                            .foregroundStyle(Theme.ink)
                            .lineLimit(1)
                        Text(item.transportBadge)
                            .font(.system(size: 10.5, weight: .semibold, design: .monospaced))
                            .foregroundStyle(item.transport == "stdio" ? Theme.secondaryInk : Theme.accent)
                            .padding(.horizontal, 7)
                            .padding(.vertical, 2)
                            .background(
                                item.transport == "stdio" ? Theme.surfaceSubtle : Theme.accentSoft,
                                in: Capsule()
                            )
                        if !item.allowed {
                            Text("权限受限")
                                .font(.system(size: 10.5, weight: .medium))
                                .foregroundStyle(Theme.warning)
                        } else if item.transport != "stdio" {
                            if item.oauth?.isAuthorized == true {
                                Text("已授权")
                                    .font(.system(size: 10.5, weight: .medium))
                                    .foregroundStyle(Theme.success)
                                    .padding(.horizontal, 6.5)
                                    .padding(.vertical, 2)
                                    .background(Theme.success.opacity(0.12), in: Capsule())
                            } else if item.oauth?.isExpired == true {
                                Text("授权过期")
                                    .font(.system(size: 10.5, weight: .medium))
                                    .foregroundStyle(Theme.warning)
                                    .padding(.horizontal, 6.5)
                                    .padding(.vertical, 2)
                                    .background(Theme.warning.opacity(0.12), in: Capsule())
                            }
                        }
                    }
                    Text(item.endpointSummary)
                        .font(.system(size: 12, design: .monospaced))
                        .foregroundStyle(Theme.secondaryInk)
                        .lineLimit(1)
                        .truncationMode(.middle)
                }

                Spacer(minLength: 6)

                Toggle("", isOn: Binding(
                    get: { item.enabled },
                    set: { next in toggleServer(item, enabled: next) }
                ))
                .labelsHidden()
                .tint(Theme.accent)
                .disabled(!item.allowed)
            }

            if let testRes {
                VStack(alignment: .leading, spacing: 6) {
                    HStack(spacing: 5) {
                        Image(systemName: "checkmark.circle.fill")
                            .font(.system(size: 12))
                            .foregroundStyle(Theme.success)
                        Text("已连通 · 发现 \(testRes.toolCount) 个工具（\(testRes.elapsedMs) ms）")
                            .font(.system(size: 12, weight: .medium))
                            .foregroundStyle(Theme.success)
                    }
                    if !testRes.tools.isEmpty {
                        ScrollView(.horizontal, showsIndicators: false) {
                            HStack(spacing: 6) {
                                ForEach(testRes.tools.prefix(16)) { tool in
                                    Text(tool.name)
                                        .font(.system(size: 11, design: .monospaced))
                                        .foregroundStyle(Theme.secondaryInk)
                                        .padding(.horizontal, 8)
                                        .padding(.vertical, 3.5)
                                        .background(Theme.surfaceSubtle, in: Capsule())
                                }
                            }
                        }
                    }
                }
                .padding(.top, 2)
            } else if let testErr {
                Label(testErr, systemImage: "exclamationmark.triangle.fill")
                    .font(.system(size: 12))
                    .foregroundStyle(Theme.destructive)
                    .lineLimit(3)
            }

            Rectangle()
                .fill(Theme.hairline)
                .frame(height: 0.6)

            HStack(spacing: 14) {
                Button {
                    Task { await runTest(item) }
                } label: {
                    HStack(spacing: 5) {
                        if testing {
                            ProgressView().controlSize(.mini).tint(Theme.accent)
                        } else {
                            Image(systemName: "bolt.horizontal")
                                .font(.system(size: 12, weight: .medium))
                        }
                        Text(testing ? "探测中…" : "测试连接")
                            .font(.system(size: 12.5, weight: .medium))
                    }
                    .foregroundStyle(Theme.accent)
                }
                .buttonStyle(.plain)
                .disabled(testing || !item.allowed)

                if item.transport != "stdio" {
                    let authorizing = authorizingIDs.contains(item.id)
                    if item.oauth?.isAuthorized == true {
                        Menu {
                            Button {
                                Task { await runOAuth(item) }
                            } label: {
                                Label("重新授权", systemImage: "arrow.clockwise")
                            }
                            Button(role: .destructive) {
                                Task { await revokeOAuth(item) }
                            } label: {
                                Label("断开 OAuth 授权", systemImage: "xmark.circle")
                            }
                        } label: {
                            HStack(spacing: 4) {
                                if authorizing {
                                    ProgressView().controlSize(.mini).tint(Theme.success)
                                } else {
                                    Image(systemName: "person.badge.key.fill")
                                        .font(.system(size: 12, weight: .medium))
                                }
                                Text(authorizing ? "授权中…" : "OAuth")
                                    .font(.system(size: 12.5, weight: .medium))
                            }
                            .foregroundStyle(Theme.success)
                        }
                        .disabled(authorizing)
                    } else {
                        Button {
                            Task { await runOAuth(item) }
                        } label: {
                            HStack(spacing: 4) {
                                if authorizing {
                                    ProgressView().controlSize(.mini).tint(Theme.accent)
                                } else {
                                    Image(systemName: "person.badge.key")
                                        .font(.system(size: 12, weight: .medium))
                                }
                                Text(authorizing ? "授权中…" : "OAuth 授权")
                                    .font(.system(size: 12.5, weight: .medium))
                            }
                            .foregroundStyle(item.oauth?.isExpired == true ? Theme.warning : Theme.accent)
                        }
                        .buttonStyle(.plain)
                        .disabled(authorizing)
                    }
                }

                Button {
                    editingServer = item
                } label: {
                    Label("编辑", systemImage: "pencil")
                        .font(.system(size: 12.5, weight: .medium))
                        .foregroundStyle(Theme.secondaryInk)
                }
                .buttonStyle(.plain)

                Spacer()

                Button(role: .destructive) {
                    deleteServer(item)
                } label: {
                    Image(systemName: "trash")
                        .font(.system(size: 12.5))
                        .foregroundStyle(Theme.tertiaryInk)
                }
                .buttonStyle(.plain)
                .accessibilityLabel("删除 MCP")
            }
        }
        .padding(14)
        .background(Theme.surface, in: RoundedRectangle(cornerRadius: 17, style: .continuous))
        .overlay {
            RoundedRectangle(cornerRadius: 17, style: .continuous)
                .strokeBorder(item.enabled && item.allowed ? Theme.accent.opacity(0.28) : Theme.hairline, lineWidth: 0.85)
        }
    }

    private func reload() async {
        guard !Demo.isOn, settings.config.hasAccessCode else { return }
        loading = true
        defer { loading = false }
        if let res = try? await BackendAPI.listMCP(config: settings.config) {
            servers = res.servers
            allowStdio = res.allowStdio
        }
    }

    private func upsertLocal(_ item: MCPServerItem) {
        if let idx = servers.firstIndex(where: { $0.id == item.id }) {
            servers[idx] = item
        } else {
            servers.insert(item, at: 0)
        }
    }

    private func toggleServer(_ item: MCPServerItem, enabled: Bool) {
        var updated = item
        updated.enabled = enabled
        upsertLocal(updated)
        Haptics.selection()
        Task {
            do {
                let res = try await BackendAPI.updateMCP(updated, config: settings.config)
                upsertLocal(res)
            } catch {
                upsertLocal(item)
                alertMsg = error.localizedDescription
            }
        }
    }

    private func deleteServer(_ item: MCPServerItem) {
        Haptics.tap()
        servers.removeAll { $0.id == item.id }
        testResults.removeValue(forKey: item.id)
        testErrors.removeValue(forKey: item.id)
        Task {
            do {
                try await BackendAPI.deleteMCP(id: item.id, config: settings.config)
            } catch {
                alertMsg = error.localizedDescription
                await reload()
            }
        }
    }

    private func runTest(_ item: MCPServerItem) async {
        testingIDs.insert(item.id)
        testErrors.removeValue(forKey: item.id)
        defer { testingIDs.remove(item.id) }
        do {
            let res = try await BackendAPI.testMCP(id: item.id, config: settings.config)
            testResults[item.id] = res
            Haptics.success()
        } catch {
            testResults.removeValue(forKey: item.id)
            testErrors[item.id] = error.localizedDescription
        }
    }

    private func runOAuth(_ item: MCPServerItem) async {
        authorizingIDs.insert(item.id)
        testErrors.removeValue(forKey: item.id)
        defer { authorizingIDs.remove(item.id) }
        do {
            let authURL = try await BackendAPI.startMCPOAuth(id: item.id, config: settings.config)
            let callbackURL = try await WebAuthSessionHelper.authenticate(url: authURL, callbackScheme: "xuyu")
            let comps = URLComponents(url: callbackURL, resolvingAgainstBaseURL: false)
            let status = comps?.queryItems?.first(where: { $0.name == "status" })?.value ?? ""
            let msg = comps?.queryItems?.first(where: { $0.name == "message" })?.value ?? ""
            if status == "ok" {
                Haptics.success()
                await reload()
                if let updated = servers.first(where: { $0.id == item.id }) {
                    await runTest(updated)
                }
            } else {
                alertMsg = msg.isEmpty ? "OAuth 授权未完成，请重试。" : msg
            }
        } catch let e as ASWebAuthenticationSessionError where e.code == .canceledLogin {
            return
        } catch {
            alertMsg = error.localizedDescription
        }
    }

    private func revokeOAuth(_ item: MCPServerItem) async {
        Haptics.tap()
        do {
            let updated = try await BackendAPI.revokeMCPOAuth(id: item.id, config: settings.config)
            upsertLocal(updated)
            testResults.removeValue(forKey: item.id)
            testErrors.removeValue(forKey: item.id)
        } catch {
            alertMsg = error.localizedDescription
        }
    }
}
