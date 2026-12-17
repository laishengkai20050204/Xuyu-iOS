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
        static let models = "settings.backendModels"
    }

    private let defaults = UserDefaults.standard

    @Published var baseURL: String { didSet { defaults.set(baseURL, forKey: Key.server) } }
    @Published var apiKey: String { didSet { SecretStore.set(apiKey, for: Key.accessCode) } }
    @Published var model: String { didSet { defaults.set(model, forKey: Key.model) } }
    @Published var systemPrompt: String { didSet { defaults.set(systemPrompt, forKey: Key.systemPrompt) } }
    @Published var temperature: Double { didSet { defaults.set(temperature, forKey: Key.temperature) } }
    @Published var knownModels: [String] { didSet { defaults.set(knownModels, forKey: Key.models) } }

    init() {
        baseURL = defaults.string(forKey: Key.server) ?? Self.defaultServer
        apiKey = SecretStore.get(Key.accessCode)
        model = defaults.string(forKey: Key.model) ?? ""
        systemPrompt = defaults.string(forKey: Key.systemPrompt) ?? ""
        temperature = defaults.object(forKey: Key.temperature) as? Double ?? 0.7
        knownModels = defaults.stringArray(forKey: Key.models) ?? []
        if Demo.isOn {
            // 演示模式不碰真实设置（init 里赋值不会触发保存）
            apiKey = "demo"
            knownModels = Demo.models
            model = "agy-agent"
        }
    }

    var config: APIConfig {
        APIConfig(baseURL: baseURL, apiKey: apiKey, model: model,
                  systemPrompt: systemPrompt, temperature: temperature)
    }

    var isConfigured: Bool { config.isComplete }

    /// 从后端读取模型列表；当前模型不在列表里时自动选第一个。
    @discardableResult
    func refreshModels() async throws -> [String] {
        let list = try await ChatAPI.fetchModels(config: config)
        knownModels = list
        if !list.contains(model), let first = list.first { model = first }
        return list
    }
}
