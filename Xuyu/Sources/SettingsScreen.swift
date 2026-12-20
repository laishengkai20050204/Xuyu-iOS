import SwiftUI

struct SettingsScreen: View {
    @Environment(SettingsStore.self) private var settings
    @Environment(\.dismiss) private var dismiss

    @State private var loadingModels = false
    @State private var testing = false
    @State private var note: (ok: Bool, text: String)?
    @State private var showCode = false
    @State private var codeDraft = ""

    var body: some View {
        @Bindable var settings = settings
        NavigationStack {
            Form {
                Section {
                    HStack {
                        Group {
                            if showCode {
                                TextField("访问密码", text: $codeDraft)
                            } else {
                                SecureField("访问密码", text: $codeDraft)
                            }
                        }
                        .textInputAutocapitalization(.never)
                        .autocorrectionDisabled()
                        .submitLabel(.done)
                        .onSubmit { Task { await saveCode() } }
                        Button { showCode.toggle() } label: {
                            Image(systemName: showCode ? "eye.slash" : "eye")
                                .foregroundStyle(Theme.secondaryInk)
                        }
                        .buttonStyle(.plain)
                    }
                    .listRowBackground(Theme.surface)

                    if codeDraft != settings.apiKey {
                        Button("保存并连接") { Task { await saveCode() } }
                            .disabled(codeDraft.trimmingCharacters(in: .whitespaces).isEmpty)
                            .listRowBackground(Theme.surface)
                    }
                } header: {
                    Text("连接")
                } footer: {
                    Text("模型接口和密钥都在你的服务器上配置，这里只需要填一次访问密码。密码只保存在这台手机的钥匙串里。")
                }

                Section("模型") {
                    if settings.knownModels.isEmpty {
                        Text(settings.config.hasAccessCode ? "还没读到模型列表" : "填好访问密码后自动读取")
                            .foregroundStyle(Theme.secondaryInk)
                            .listRowBackground(Theme.surface)
                    } else {
                        Picker("当前模型", selection: $settings.model) {
                            if !settings.knownModels.contains(settings.model) {
                                Text(settings.model.isEmpty ? "未选择" : settings.label(settings.model)).tag(settings.model)
                            }
                            ForEach(settings.modelGroups, id: \.0) { group, items in
                                Section(group) {
                                    ForEach(items) { m in Text(m.label).tag(m.id) }
                                }
                            }
                        }
                        .pickerStyle(.navigationLink)
                        .listRowBackground(Theme.surface)
                    }
                    Button {
                        Task { await loadModels() }
                    } label: {
                        HStack {
                            Text("刷新模型列表")
                            Spacer()
                            if loadingModels { ProgressView().tint(Theme.accent) }
                        }
                    }
                    .disabled(loadingModels || !settings.config.hasAccessCode)
                    .listRowBackground(Theme.surface)

                    Button {
                        Task { await test() }
                    } label: {
                        HStack {
                            Text("测试连接")
                            Spacer()
                            if testing { ProgressView().tint(Theme.accent) }
                        }
                    }
                    .disabled(testing || !settings.isConfigured)
                    .listRowBackground(Theme.surface)

                    if let note {
                        Label(note.text, systemImage: note.ok ? "checkmark.circle.fill" : "exclamationmark.triangle.fill")
                            .font(.footnote)
                            .foregroundStyle(note.ok ? .green : .red)
                            .textSelection(.enabled)
                            .listRowBackground(Theme.surface)
                    }
                }

                Section {
                    Picker("默认思考强度", selection: $settings.effort) {
                        ForEach(ThinkingEffort.allCases) { level in
                            Text(level.label).tag(level.rawValue)
                        }
                    }
                    .listRowBackground(Theme.surface)

                    TextField("系统提示词（可留空）", text: $settings.systemPrompt, axis: .vertical)
                        .lineLimit(2...6)
                        .listRowBackground(Theme.surface)
                    VStack(alignment: .leading) {
                        HStack {
                            Text("温度")
                            Spacer()
                            Text(settings.temperature, format: .number.precision(.fractionLength(1)))
                                .foregroundStyle(Theme.secondaryInk)
                                .monospacedDigit()
                        }
                        Slider(value: $settings.temperature, in: 0...2, step: 0.1)
                            .tint(Theme.accent)
                    }
                    .listRowBackground(Theme.surface)
                } header: {
                    Text("对话")
                } footer: {
                    Text("温度越低回答越稳定，越高越发散。")
                }

                Section {
                    DisclosureGroup("高级") {
                        TextField("后端地址", text: $settings.baseURL)
                            .keyboardType(.URL)
                            .textInputAutocapitalization(.never)
                            .autocorrectionDisabled()
                            .font(.footnote)
                        if settings.baseURL != SettingsStore.defaultServer {
                            Button("恢复默认地址") { settings.baseURL = SettingsStore.defaultServer }
                        }
                    }
                    .listRowBackground(Theme.surface)

                    LabeledContent("版本", value: appVersion)
                        .listRowBackground(Theme.surface)
                } footer: {
                    Text("絮语 · 对话同步保存在你的服务器上。")
                }
            }
            .scrollContentBackground(.hidden)
            .background(Theme.background)
            .navigationTitle("设置")
            .navigationBarTitleDisplayMode(.inline)
            .toolbar {
                ToolbarItem(placement: .confirmationAction) {
                    Button("完成") {
                        Haptics.soft()
                        dismiss()
                    }
                }
            }
            .scrollDismissesKeyboard(.interactively)
            .onAppear { codeDraft = settings.apiKey }
        }
    }

    private var appVersion: String {
        let info = Bundle.main.infoDictionary
        let v = info?["CFBundleShortVersionString"] as? String ?? "?"
        let b = info?["CFBundleVersion"] as? String ?? "?"
        return "\(v)（\(b)）"
    }

    private func saveCode() async {
        settings.apiKey = codeDraft.trimmingCharacters(in: .whitespacesAndNewlines)
        codeDraft = settings.apiKey
        guard settings.config.hasAccessCode else { return }
        await loadModels()
    }

    private func loadModels() async {
        loadingModels = true
        defer { loadingModels = false }
        do {
            let list = try await settings.refreshModels()
            note = (true, "已连接，找到 \(list.count) 个模型")
        } catch {
            note = (false, "连接失败：\(error.localizedDescription)")
        }
    }

    private func test() async {
        testing = true
        defer { testing = false }
        let start = Date()
        do {
            let list = try await BackendAPI.models(config: settings.config)
            let secs = Date().timeIntervalSince(start)
            note = (true, String(format: "连接成功（%.1f 秒），后端有 %d 个模型", secs, list.count))
        } catch {
            note = (false, "连接失败：\(error.localizedDescription)")
        }
    }
}

extension String {
    var hiddenStripped: String {
        String(String.UnicodeScalarView(unicodeScalars.filter { $0.properties.generalCategory != .format }))
    }
}
