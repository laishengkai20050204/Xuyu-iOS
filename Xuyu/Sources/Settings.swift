import Foundation
import Observation
import SwiftUI

/// 连接絮语后端所需的设置。
/// 模型接口的地址和密钥都在服务器上配置，App 只需要后端地址和访问密码。
/// 智能体思考强度档位（对应后端 Claude Agent SDK effort）
enum ThinkingEffort: String, CaseIterable, Identifiable {
    case low
    case medium
    case high

    var id: String { rawValue }

    var label: String {
        switch self {
        case .low: return "快速"
        case .medium: return "标准"
        case .high: return "深度"
        }
    }

    var subtitle: String {
        switch self {
        case .low: return "轻思考，简单问答响应最快"
        case .medium: return "平衡速度与推理深度"
        case .high: return "深度推理，适合复杂分析与编程"
        }
    }

    var icon: String {
        switch self {
        case .low: return "bolt"
        case .medium: return "sparkles"
        case .high: return "brain"
        }
    }
}

struct APIConfig {
    var baseURL: String
    var apiKey: String          // 访问密码
    var model: String
    var systemPrompt: String
    var temperature: Double
    var effort: String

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
@Observable
final class SettingsStore {
    /// 你自己服务器上的絮语后端。
    static let defaultServer = "https://rakazo.laiapi.cn:8443/xuyu/api/v1"

    private enum Key {
        static let server = "settings.server"
        static let accessCode = "settings.accessCode"
        static let model = "settings.backendModel"
        static let systemPrompt = "settings.systemPrompt"
        static let temperature = "settings.temperature"
        static let models = "settings.modelInfos"
        static let effort = "settings.effort"
    }

    @ObservationIgnored private let defaults = UserDefaults.standard

    var baseURL: String { didSet { defaults.set(baseURL, forKey: Key.server) } }
    var apiKey: String { didSet { SecretStore.set(apiKey, for: Key.accessCode) } }
    var model: String { didSet { defaults.set(model, forKey: Key.model) } }
    var systemPrompt: String { didSet { defaults.set(systemPrompt, forKey: Key.systemPrompt) } }
    var temperature: Double { didSet { defaults.set(temperature, forKey: Key.temperature) } }
    var effort: String { didSet { defaults.set(effort, forKey: Key.effort) } }
    var models: [ModelInfo] {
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

    /// 按后端给的分组排好。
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
        effort = defaults.string(forKey: Key.effort) ?? ThinkingEffort.high.rawValue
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
                  systemPrompt: systemPrompt, temperature: temperature, effort: effort)
    }

    var isConfigured: Bool { config.isComplete }
    var thinkingEffort: ThinkingEffort {
        get { ThinkingEffort(rawValue: effort) ?? .high }
        set { effort = newValue.rawValue }
    }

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
