import SwiftUI
import UIKit

// MARK: - 新建 / 编辑单个 MCP 弹窗

struct MCPEditorSheet: View {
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

struct MCPImportSheet: View {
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
