import Foundation
import SwiftUI

/// 连接一个 OpenAI 兼容接口所需的设置。
struct APIConfig {
    var baseURL: String
    var apiKey: String
    var model: String
    var systemPrompt: String
    var temperature: Double

    var isComplete: Bool {
        chatURL != nil && !model.trimmingCharacters(in: .whitespaces).isEmpty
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

/// 设置保存在本机：API Key 进钥匙串，其余进 UserDefaults。代码里不放任何密钥。
@MainActor
final class SettingsStore: ObservableObject {
    private enum Key {
        static let baseURL = "settings.baseURL"
        static let model = "settings.model"
        static let systemPrompt = "settings.systemPrompt"
        static let temperature = "settings.temperature"
        static let models = "settings.models"
        static let apiKey = "settings.apiKey"
    }

    private let defaults = UserDefaults.standard

    @Published var baseURL: String { didSet { defaults.set(baseURL, forKey: Key.baseURL) } }
    @Published var apiKey: String { didSet { SecretStore.set(apiKey, for: Key.apiKey) } }
    @Published var model: String { didSet { defaults.set(model, forKey: Key.model) } }
    @Published var systemPrompt: String { didSet { defaults.set(systemPrompt, forKey: Key.systemPrompt) } }
    @Published var temperature: Double { didSet { defaults.set(temperature, forKey: Key.temperature) } }
    @Published var knownModels: [String] { didSet { defaults.set(knownModels, forKey: Key.models) } }

    init() {
        baseURL = defaults.string(forKey: Key.baseURL) ?? ""
        apiKey = SecretStore.get(Key.apiKey)
        model = defaults.string(forKey: Key.model) ?? ""
        systemPrompt = defaults.string(forKey: Key.systemPrompt) ?? ""
        temperature = defaults.object(forKey: Key.temperature) as? Double ?? 0.7
        knownModels = defaults.stringArray(forKey: Key.models) ?? []
    }

    var config: APIConfig {
        APIConfig(baseURL: baseURL, apiKey: apiKey, model: model,
                  systemPrompt: systemPrompt, temperature: temperature)
    }

    var isConfigured: Bool { config.isComplete }
}
