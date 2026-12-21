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

// MARK: - 新建 / 编辑单个 MCP 弹窗

private struct MCPEditorSheet: View {
    let existing: MCPServerItem?
    let allowStdio: Bool
    let onSaved: (MCPServerItem) -> Void

    @Environment(SettingsStore.self) private var settings
    @Environment(\.dismiss) private var dismiss

    @State private var name: String
    @State private var transport: String
    @State private var url: String
    @State private var headersText: String
    @State private var command: String
    @State private var argsText: String
    @State private var envText: String
    @State private var enabled: Bool
    @State private var oauthClientID: String
    @State private var oauthClientSecret = ""
    @State private var oauthScope: String
    @State private var showOAuthAdvanced = false

    @State private var saving = false
    @State private var testing = false
    @State private var testInfo: (ok: Bool, text: String)?
    @State private var errorMsg: String?

    init(existing: MCPServerItem?, allowStdio: Bool, onSaved: @escaping (MCPServerItem) -> Void) {
        self.existing = existing
        self.allowStdio = allowStdio
        self.onSaved = onSaved
        let item = existing ?? MCPServerItem()
        _name = State(initialValue: item.name)
        _transport = State(initialValue: item.transport)
        _url = State(initialValue: item.url)
        _headersText = State(initialValue: item.headers.sorted(by: { $0.key < $1.key }).map { "\($0.key): \($0.value)" }.joined(separator: "\n"))
        _command = State(initialValue: item.command)
        _argsText = State(initialValue: item.args.joined(separator: " "))
        _envText = State(initialValue: item.env.sorted(by: { $0.key < $1.key }).map { "\($0.key)=\($0.value)" }.joined(separator: "\n"))
        _enabled = State(initialValue: item.enabled)
        _oauthClientID = State(initialValue: item.oauth?.clientID ?? "")
        _oauthScope = State(initialValue: item.oauth?.scope ?? "")
    }

    private var draftItem: MCPServerItem {
        MCPServerItem(
            id: existing?.id ?? "",
            name: name.trimmingCharacters(in: .whitespacesAndNewlines),
            transport: transport,
            url: url.trimmingCharacters(in: .whitespacesAndNewlines),
            headers: parseKV(headersText, separators: [":", "="]),
            command: command.trimmingCharacters(in: .whitespacesAndNewlines),
            args: argsText.split(whereSeparator: \.isWhitespace).map(String.init),
            env: parseKV(envText, separators: ["=", ":"]),
            enabled: enabled,
            allowed: true
        )
    }

    private var canSave: Bool {
        let d = draftItem
        guard !saving, !d.name.isEmpty else { return false }
        if d.transport == "stdio" {
            return allowStdio && !d.command.isEmpty
        }
        return d.url.lowercased().hasPrefix("http://") || d.url.lowercased().hasPrefix("https://")
    }

    var body: some View {
        NavigationStack {
            Form {
                Section("基本信息") {
                    TextField("服务名称（字母/数字/短横线，如 github）", text: $name)
                        .textInputAutocapitalization(.never)
                        .autocorrectionDisabled()
                        .listRowBackground(Theme.surface)

                    Picker("传输协议", selection: $transport) {
                        Text("Streamable HTTP").tag("http")
                        Text("SSE").tag("sse")
                        if allowStdio {
                            Text("本地 Stdio").tag("stdio")
                        }
                    }
                    .listRowBackground(Theme.surface)

                    Toggle("启用此服务", isOn: $enabled)
                        .tint(Theme.accent)
                        .listRowBackground(Theme.surface)
                }

                if transport == "stdio" {
                    Section {
                        TextField("启动命令（如 npx / uvx / python3）", text: $command)
                            .textInputAutocapitalization(.never)
                            .autocorrectionDisabled()
                            .font(.system(.footnote, design: .monospaced))
                            .listRowBackground(Theme.surface)
                        TextField("启动参数（空格分隔，如 -y @modelcontextprotocol/server-xxx）", text: $argsText, axis: .vertical)
                            .textInputAutocapitalization(.never)
                            .autocorrectionDisabled()
                            .lineLimit(2...5)
                            .font(.system(.footnote, design: .monospaced))
                            .listRowBackground(Theme.surface)
                    } header: {
                        Text("Stdio 命令")
                    }

                    Section {
                        TextField("环境变量（每行一条，如 API_KEY=xxx）", text: $envText, axis: .vertical)
                            .textInputAutocapitalization(.never)
                            .autocorrectionDisabled()
                            .lineLimit(2...6)
                            .font(.system(.footnote, design: .monospaced))
                            .listRowBackground(Theme.surface)
                    } header: {
                        Text("环境变量（选填）")
                    }
                } else {
                    Section {
                        TextField("服务地址（https://...）", text: $url)
                            .keyboardType(.URL)
                            .textInputAutocapitalization(.never)
                            .autocorrectionDisabled()
                            .font(.system(.footnote, design: .monospaced))
                            .listRowBackground(Theme.surface)
                    } header: {
                        Text("远程地址")
                    }

                    Section {
                        TextField("请求头（每行一条，如 Authorization: Bearer xxx）", text: $headersText, axis: .vertical)
                            .textInputAutocapitalization(.never)
                            .autocorrectionDisabled()
                            .lineLimit(2...6)
                            .font(.system(.footnote, design: .monospaced))
                            .listRowBackground(Theme.surface)
                    } header: {
                        Text("请求头 Headers（选填）")
                    }

                    Section {
                        DisclosureGroup("OAuth 高级参数（选填，留空自动发现与注册）", isExpanded: $showOAuthAdvanced) {
                            TextField("Client ID（选填）", text: $oauthClientID)
                                .textInputAutocapitalization(.never)
                                .autocorrectionDisabled()
                                .font(.system(.footnote, design: .monospaced))
                            SecureField(existing?.oauth?.hasClientSecret == true ? "已保存 Secret，留空保持不变" : "Client Secret（选填）", text: $oauthClientSecret)
                                .textInputAutocapitalization(.never)
                                .autocorrectionDisabled()
                                .font(.system(.footnote, design: .monospaced))
                            TextField("Scope（空格分隔，选填）", text: $oauthScope)
                                .textInputAutocapitalization(.never)
                                .autocorrectionDisabled()
                                .font(.system(.footnote, design: .monospaced))
                        }
                        .font(.footnote)
                        .foregroundStyle(Theme.secondaryInk)
                        .listRowBackground(Theme.surface)
                    }
                }

                Section {
                    Button {
                        Task { await testDraft() }
                    } label: {
                        HStack {
                            Label("测试连接并探测工具", systemImage: "bolt.horizontal")
                            Spacer()
                            if testing { ProgressView().controlSize(.small).tint(Theme.accent) }
                        }
                    }
                    .disabled(testing || !canSave)
                    .listRowBackground(Theme.surface)

                    if let testInfo {
                        Label(testInfo.text, systemImage: testInfo.ok ? "checkmark.circle.fill" : "exclamationmark.triangle.fill")
                            .font(.footnote)
                            .foregroundStyle(testInfo.ok ? Theme.success : Theme.destructive)
                            .listRowBackground(Theme.surface)
                    }
                    if let errorMsg {
                        Label(errorMsg, systemImage: "exclamationmark.triangle.fill")
                            .font(.footnote)
                            .foregroundStyle(Theme.destructive)
                            .listRowBackground(Theme.surface)
                    }
                }
            }
            .scrollContentBackground(.hidden)
            .background(Theme.background)
            .navigationTitle(existing == nil ? "新建 MCP" : "编辑 MCP")
            .navigationBarTitleDisplayMode(.inline)
            .toolbar {
                ToolbarItem(placement: .cancellationAction) {
                    Button("取消") { dismiss() }
                }
                ToolbarItem(placement: .confirmationAction) {
                    Button {
                        Task { await save() }
                    } label: {
                        if saving {
                            ProgressView().controlSize(.small)
                        } else {
                            Text("保存")
                        }
                    }
                    .disabled(!canSave)
                }
            }
        }
    }

    private func parseKV(_ raw: String, separators: [Character]) -> [String: String] {
        var out: [String: String] = [:]
        for line in raw.components(separatedBy: .newlines) {
            let trimmed = line.trimmingCharacters(in: .whitespaces)
            guard !trimmed.isEmpty else { continue }
            var splitIdx: String.Index?
            for sep in separators {
                if let idx = trimmed.firstIndex(of: sep) {
                    splitIdx = idx
                    break
                }
            }
            guard let idx = splitIdx else { continue }
            let k = trimmed[..<idx].trimmingCharacters(in: .whitespaces)
            let v = trimmed[trimmed.index(after: idx)...].trimmingCharacters(in: .whitespaces)
            if !k.isEmpty { out[k] = v }
        }
        return out
    }

    private func testDraft() async {
        testing = true
        testInfo = nil
        errorMsg = nil
        defer { testing = false }
        do {
            let res = try await BackendAPI.testMCPDraft(draftItem, config: settings.config)
            Haptics.success()
            let sample = res.tools.prefix(4).map(\.name).joined(separator: "、")
            let suffix = sample.isEmpty ? "" : "（\(sample)\(res.toolCount > 4 ? " 等" : "")）"
            testInfo = (true, "连接成功（\(res.elapsedMs) ms），共 \(res.toolCount) 个工具\(suffix)")
        } catch {
            testInfo = (false, error.localizedDescription)
        }
    }

    private func save() async {
        saving = true
        errorMsg = nil
        defer { saving = false }
        do {
            let saved: MCPServerItem
            let cid = oauthClientID.trimmingCharacters(in: .whitespacesAndNewlines)
            let csec = oauthClientSecret.trimmingCharacters(in: .whitespacesAndNewlines)
            let sc = oauthScope.trimmingCharacters(in: .whitespacesAndNewlines)
            let passCID: String? = (transport == "stdio") ? nil : (cid == (existing?.oauth?.clientID ?? "") ? nil : cid)
            let passCSec: String? = (transport == "stdio" || csec.isEmpty) ? nil : csec
            let passScope: String? = (transport == "stdio") ? nil : (sc == (existing?.oauth?.scope ?? "") ? nil : sc)
            if existing != nil {
                saved = try await BackendAPI.updateMCP(
                    draftItem,
                    oauthClientID: passCID,
                    oauthClientSecret: passCSec,
                    oauthScope: passScope,
                    config: settings.config
                )
            } else {
                saved = try await BackendAPI.createMCP(
                    draftItem,
                    oauthClientID: cid.isEmpty ? nil : cid,
                    oauthClientSecret: passCSec,
                    oauthScope: sc.isEmpty ? nil : sc,
                    config: settings.config
                )
            }
            Haptics.success()
            onSaved(saved)
            dismiss()
        } catch {
            errorMsg = error.localizedDescription
        }
    }
}

// MARK: - 粘贴 Claude / Cursor 标准 mcpServers JSON 一键导入

private struct MCPImportSheet: View {
    let onImported: ([MCPServerItem]) -> Void

    @Environment(SettingsStore.self) private var settings
    @Environment(\.dismiss) private var dismiss

    @State private var jsonText = ""
    @State private var importing = false
    @State private var feedback: (ok: Bool, text: String)?

    private let sampleJSON = """
    {
      "mcpServers": {
        "my-mcp": {
          "type": "http",
          "url": "https://example.com/mcp",
          "headers": {
            "Authorization": "Bearer YOUR_TOKEN"
          }
        }
      }
    }
    """

    var body: some View {
        NavigationStack {
            VStack(alignment: .leading, spacing: 12) {
                HStack {
                    Text("mcpServers JSON")
                        .font(.caption)
                        .foregroundStyle(Theme.secondaryInk)
                    Spacer()
                    Button {
                        if let clip = UIPasteboard.general.string {
                            jsonText = clip
                            Haptics.tap()
                        }
                    } label: {
                        Label("粘贴剪贴板", systemImage: "doc.on.clipboard")
                            .font(.caption.weight(.semibold))
                            .foregroundStyle(Theme.accent)
                    }
                    .buttonStyle(.plain)
                }

                ZStack(alignment: .topLeading) {
                    TextEditor(text: $jsonText)
                        .font(.system(size: 13, design: .monospaced))
                        .foregroundStyle(Theme.ink)
                        .scrollContentBackground(.hidden)
                        .padding(10)
                    if jsonText.isEmpty {
                        Text(sampleJSON)
                            .font(.system(size: 12.5, design: .monospaced))
                            .foregroundStyle(Theme.tertiaryInk.opacity(0.75))
                            .padding(.horizontal, 15)
                            .padding(.vertical, 18)
                            .allowsHitTesting(false)
                    }
                }
                .background(Theme.surface, in: RoundedRectangle(cornerRadius: 16, style: .continuous))
                .overlay {
                    RoundedRectangle(cornerRadius: 16, style: .continuous)
                        .strokeBorder(Theme.hairline, lineWidth: 0.8)
                }

                if let feedback {
                    Label(feedback.text, systemImage: feedback.ok ? "checkmark.circle.fill" : "exclamationmark.triangle.fill")
                        .font(.footnote)
                        .foregroundStyle(feedback.ok ? Theme.success : Theme.destructive)
                }
            }
            .padding(16)
            .background(Theme.background)
            .navigationTitle("导入 MCP JSON")
            .navigationBarTitleDisplayMode(.inline)
            .toolbar {
                ToolbarItem(placement: .cancellationAction) {
                    Button("取消") { dismiss() }
                }
                ToolbarItem(placement: .confirmationAction) {
                    Button {
                        Task { await runImport() }
                    } label: {
                        if importing {
                            ProgressView().controlSize(.small)
                        } else {
                            Text("导入")
                        }
                    }
                    .disabled(importing || jsonText.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty)
                }
            }
        }
    }

    private func runImport() async {
        importing = true
        feedback = nil
        defer { importing = false }
        do {
            let res = try await BackendAPI.importMCPJSON(jsonText, config: settings.config)
            Haptics.success()
            onImported(res.data)
            dismiss()
        } catch {
            feedback = (false, error.localizedDescription)
        }
    }
}
