import SwiftUI

struct SettingsScreen: View {
    @EnvironmentObject private var settings: SettingsStore

    @State private var loadingModels = false
    @State private var testing = false
    @State private var note: (ok: Bool, text: String)?
    @State private var showKey = false

    var body: some View {
        NavigationStack {
            Form {
                Section {
                    TextField("例如 https://api.example.com/v1", text: $settings.baseURL)
                        .keyboardType(.URL)
                        .textInputAutocapitalization(.never)
                        .autocorrectionDisabled()
                    HStack {
                        Group {
                            if showKey {
                                TextField("API Key", text: $settings.apiKey)
                            } else {
                                SecureField("API Key", text: $settings.apiKey)
                            }
                        }
                        .textInputAutocapitalization(.never)
                        .autocorrectionDisabled()
                        Button { showKey.toggle() } label: {
                            Image(systemName: showKey ? "eye.slash" : "eye").foregroundStyle(.secondary)
                        }
                        .buttonStyle(.plain)
                    }
                } header: {
                    Text("接口")
                } footer: {
                    Text("支持任何 OpenAI 兼容接口（比如 New API）。Key 只保存在这台手机的钥匙串里。")
                }

                Section("模型") {
                    TextField("模型名称", text: $settings.model)
                        .textInputAutocapitalization(.never)
                        .autocorrectionDisabled()
                    if !settings.knownModels.isEmpty {
                        Picker("从列表选择", selection: $settings.model) {
                            if !settings.knownModels.contains(settings.model) {
                                Text(settings.model.isEmpty ? "未选择" : settings.model).tag(settings.model)
                            }
                            ForEach(settings.knownModels, id: \.self) { Text($0).tag($0) }
                        }
                        .pickerStyle(.navigationLink)
                    }
                    Button {
                        Task { await loadModels() }
                    } label: {
                        HStack {
                            Text("获取模型列表")
                            Spacer()
                            if loadingModels { ProgressView() }
                        }
                    }
                    .disabled(loadingModels || settings.config.modelsURL == nil)
                    Button {
                        Task { await test() }
                    } label: {
                        HStack {
                            Text("测试连接")
                            Spacer()
                            if testing { ProgressView() }
                        }
                    }
                    .disabled(testing || !settings.isConfigured)
                    if let note {
                        Label(note.text, systemImage: note.ok ? "checkmark.circle.fill" : "exclamationmark.triangle.fill")
                            .font(.footnote)
                            .foregroundStyle(note.ok ? .green : .red)
                            .textSelection(.enabled)
                    }
                }

                Section {
                    TextField("系统提示词（可留空）", text: $settings.systemPrompt, axis: .vertical)
                        .lineLimit(2...6)
                    VStack(alignment: .leading) {
                        HStack {
                            Text("温度")
                            Spacer()
                            Text(settings.temperature, format: .number.precision(.fractionLength(1)))
                                .foregroundStyle(.secondary)
                                .monospacedDigit()
                        }
                        Slider(value: $settings.temperature, in: 0...2, step: 0.1)
                    }
                } header: {
                    Text("对话")
                } footer: {
                    Text("温度越低回答越稳定，越高越发散。")
                }

                Section {
                    LabeledContent("版本", value: appVersion)
                } footer: {
                    Text("絮语 · 对话只保存在这台手机上。")
                }
            }
            .scrollContentBackground(.hidden)
            .background(Theme.background.ignoresSafeArea())
            .navigationTitle("设置")
            .scrollDismissesKeyboard(.interactively)
        }
    }

    private var appVersion: String {
        let info = Bundle.main.infoDictionary
        let v = info?["CFBundleShortVersionString"] as? String ?? "?"
        let b = info?["CFBundleVersion"] as? String ?? "?"
        return "\(v)（\(b)）"
    }

    private func loadModels() async {
        loadingModels = true
        defer { loadingModels = false }
        do {
            let list = try await ChatAPI.fetchModels(config: settings.config)
            settings.knownModels = list
            if settings.model.isEmpty, let first = list.first { settings.model = first }
            note = (true, "找到 \(list.count) 个模型")
        } catch {
            note = (false, "获取失败：\(error.localizedDescription)")
        }
    }

    private func test() async {
        testing = true
        defer { testing = false }
        let start = Date()
        do {
            let reply = try await ChatAPI.ping(config: settings.config)
            let secs = Date().timeIntervalSince(start)
            note = (true, String(format: "连接成功（%.1f 秒）：", secs) + reply.prefix(40))
        } catch {
            note = (false, "连接失败：\(error.localizedDescription)")
        }
    }
}
