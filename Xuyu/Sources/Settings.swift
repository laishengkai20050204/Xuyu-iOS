import Foundation
import SwiftUI

/// 连接絮语后端所需的设置。
/// 模型接口的地址和密钥都在服务器上配置，App 只需要后端地址和访问密码。
struct APIConfig {
    var baseURL: String
    var apiKey: String          // 访问密码
    var model: String
    var systemPrompt: String
    var temperature: Double

    var hasAccessCode: Bool { !apiKey.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty }

    var isComplete: Bool {
        chatURL != nil && hasAccessCode && !model.trimmingCharacters(in: .whitespaces).isEmpty
    }

    /// 支持 https://host、https://host/v1、https://host/v1/chat/completions 三种写法。
    var v1Root: String? {
        var s = baseURL.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !s.isEmpty else { return nil }
        if !s.lowercased().hasPrefix("http://") && !s.lowercased().hasPrefix("https://") {
            s = "https://" + s
        }
        while s.hasSuffix("/") { s.removeLast() }
        if s.hasSuffix("/chat/completions") {
            s.removeLast("/chat/completions".count)
        }
        if !s.hasSuffix("/v1") && !s.contains("/v1/") {
            s += "/v1"
        }
        return s
    }

    var chatURL: URL? { v1Root.flatMap { URL(string: $0 + "/chat/completions") } }
    var modelsURL: URL? { v1Root.flatMap { URL(string: $0 + "/models") } }
}

/// 设置保存在本机：访问密码进钥匙串，其余进 UserDefaults。代码里不放任何密钥。
@MainActor
final class SettingsStore: ObservableObject {
    /// 你自己服务器上的絮语后端。
    static let defaultServer = "https://rakazo.laiapi.cn:8443/xuyu/api/v1"

    private enum Key {
        static let server = "settings.server"
        static let accessCode = "settings.accessCode"
        static let model = "settings.backendModel"
        static let systemPrompt = "settings.systemPrompt"
        static let temperature = "settings.temperature"
        static let models = "settings.modelInfos"
    }

    private let defaults = UserDefaults.standard

    @Published var baseURL: String { didSet { defaults.set(baseURL, forKey: Key.server) } }
    @Published var apiKey: String { didSet { SecretStore.set(apiKey, for: Key.accessCode) } }
    @Published var model: String { didSet { defaults.set(model, forKey: Key.model) } }
    @Published var systemPrompt: String { didSet { defaults.set(systemPrompt, forKey: Key.systemPrompt) } }
    @Published var temperature: Double { didSet { defaults.set(temperature, forKey: Key.temperature) } }
    @Published var models: [ModelInfo] {
        didSet {
            if !Demo.isOn, let data = try? JSONEncoder().encode(models) { defaults.set(data, forKey: Key.models) }
        }
    }

    var knownModels: [String] { models.map(\.id) }

    /// 模型在界面上显示的名字（去掉 claude-agent/ 这类前缀）。
    func label(_ id: String) -> String {
        if let m = models.first(where: { $0.id == id }) { return m.label }
        return id.components(separatedBy: "/").last ?? id
    }

    /// 按分组排好：Claude Agent 在前，其他智能体在后。
    var modelGroups: [(String, [ModelInfo])] {
        var order: [String] = []
        var map: [String: [ModelInfo]] = [:]
        for m in models {
            if map[m.group] == nil { order.append(m.group) }
            map[m.group, default: []].append(m)
        }
        return order.map { ($0, map[$0] ?? []) }
    }

    init() {
        baseURL = defaults.string(forKey: Key.server) ?? Self.defaultServer
        apiKey = SecretStore.get(Key.accessCode)
        model = defaults.string(forKey: Key.model) ?? ""
        systemPrompt = defaults.string(forKey: Key.systemPrompt) ?? ""
        temperature = defaults.object(forKey: Key.temperature) as? Double ?? 0.7
        if let data = defaults.data(forKey: Key.models),
           let list = try? JSONDecoder().decode([ModelInfo].self, from: data) {
            models = list
        } else {
            models = []
        }
        if Demo.isOn {
            // 演示模式不碰真实设置（init 里赋值不会触发保存）
            apiKey = "demo"
            models = Demo.models
            model = Demo.models[0].id
        }
    }

    var config: APIConfig {
        APIConfig(baseURL: baseURL, apiKey: apiKey, model: model,
                  systemPrompt: systemPrompt, temperature: temperature)
    }

    var isConfigured: Bool { config.isComplete }

    /// 从后端读取模型列表；当前模型不在列表里时自动选第一个。
    @discardableResult
    func refreshModels() async throws -> [ModelInfo] {
        let list = try await BackendAPI.models(config: config)
        models = list
        if !list.contains(where: { $0.id == model }),
           let pick = list.first(where: \.isDefault) ?? list.first {
            model = pick.id
        }
        return list
    }
}
