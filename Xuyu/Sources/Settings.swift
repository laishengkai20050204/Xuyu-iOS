import Foundation
import Observation
import SwiftUI

/// 当前登录账号档案（对应后端 /v2/me 与 /v2/auth/login 返回）
struct UserProfile: Codable, Equatable {
    var id: String
    var username: String?
    var name: String
    var role: String           // admin | member
    var toolsMode: String      // full | safe
    var hasPassword: Bool?

    enum CodingKeys: String, CodingKey {
        case id, username, name, role
        case toolsMode = "tools_mode"
        case hasPassword = "has_password"
    }

    var displayName: String {
        let t = name.trimmingCharacters(in: .whitespacesAndNewlines)
        return t.isEmpty ? (username ?? id) : t
    }

    var handle: String {
        let u = (username ?? id).trimmingCharacters(in: .whitespacesAndNewlines)
        return u.isEmpty ? id : u
    }

    var avatarLetter: String {
        let s = displayName
        return s.first.map { String($0).uppercased() } ?? "絮"
    }

    var isAdmin: Bool { role == "admin" }
    var isFullTools: Bool { toolsMode == "full" }
    var passwordConfigured: Bool { hasPassword ?? true }

    var badgeText: String {
        if isAdmin {
            return isFullTools ? "管理员 · 完整权限" : "管理员 · 安全模式"
        }
        return isFullTools ? "完整权限" : "安全工作区"
    }
}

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

/// 软件外观模式（控制整个 App 与 HTML/SVG 工件的浅色/深色渲染）
enum AppearanceMode: String, CaseIterable, Identifiable {
    case system
    case light
    case dark

    var id: String { rawValue }

    var label: String {
        switch self {
        case .system: return "跟随系统"
        case .light: return "浅色"
        case .dark: return "深色"
        }
    }

    var colorScheme: ColorScheme? {
        switch self {
        case .system: return nil
        case .light: return .light
        case .dark: return .dark
        }
    }
}

struct APIConfig {
    var baseURL: String
    var apiKey: String          // 登录令牌 / 访问码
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

/// 设置与登录态保存在本机：令牌进钥匙串，其余进 UserDefaults。代码里不放任何密钥。
@MainActor
@Observable
final class SettingsStore {
    /// 你自己服务器上的絮语后端。
    static let defaultServer = "https://xuyu.laiapi.cn:8443/api/v1"
    private static let legacyServers: Set<String> = [
        "https://rakazo.laiapi.cn:8443/xuyu/api/v1",
        "https://rakazo.laiapi.cn:8443/xuyu/api"
    ]

    private enum Key {
        static let server = "settings.server"
        static let accessCode = "settings.accessCode"
        static let model = "settings.backendModel"
        static let systemPrompt = "settings.systemPrompt"
        static let temperature = "settings.temperature"
        static let models = "settings.modelInfos"
        static let effort = "settings.effort"
        static let appearance = "settings.appearance"
        static let currentUser = "settings.currentUser"
        static let voiceID = "settings.voiceID"
        static let voicePersona = "settings.voicePersona"
        static let voiceShowCaptions = "settings.voiceShowCaptions"
    }

    @ObservationIgnored private let defaults = UserDefaults.standard

    var baseURL: String { didSet { defaults.set(baseURL, forKey: Key.server) } }
    var apiKey: String { didSet { SecretStore.set(apiKey, for: Key.accessCode) } }
    var model: String { didSet { defaults.set(model, forKey: Key.model) } }
    var systemPrompt: String { didSet { defaults.set(systemPrompt, forKey: Key.systemPrompt) } }
    var temperature: Double { didSet { defaults.set(temperature, forKey: Key.temperature) } }
    var effort: String { didSet { defaults.set(effort, forKey: Key.effort) } }
    var appearance: String { didSet { defaults.set(appearance, forKey: Key.appearance) } }
    var voiceID: String { didSet { defaults.set(voiceID, forKey: Key.voiceID) } }
    var voicePersona: String { didSet { defaults.set(voicePersona, forKey: Key.voicePersona) } }
    var voiceShowCaptions: Bool { didSet { defaults.set(voiceShowCaptions, forKey: Key.voiceShowCaptions) } }
    var currentUser: UserProfile? {
        didSet {
            if Demo.isOn { return }
            if let currentUser, let data = try? JSONEncoder().encode(currentUser) {
                defaults.set(data, forKey: Key.currentUser)
            } else {
                defaults.removeObject(forKey: Key.currentUser)
            }
        }
    }
    var authNotice: String?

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
        let savedServer = defaults.string(forKey: Key.server)?.trimmingCharacters(in: .whitespacesAndNewlines) ?? ""
        if savedServer.isEmpty || Self.legacyServers.contains(savedServer) {
            baseURL = Self.defaultServer
            defaults.set(Self.defaultServer, forKey: Key.server)
        } else {
            baseURL = savedServer
        }
        apiKey = SecretStore.get(Key.accessCode)
        model = defaults.string(forKey: Key.model) ?? ""
        systemPrompt = defaults.string(forKey: Key.systemPrompt) ?? ""
        temperature = defaults.object(forKey: Key.temperature) as? Double ?? 0.7
        effort = defaults.string(forKey: Key.effort) ?? ThinkingEffort.high.rawValue
        appearance = defaults.string(forKey: Key.appearance) ?? AppearanceMode.system.rawValue
        voiceID = defaults.string(forKey: Key.voiceID) ?? "zh-CN-XiaoxiaoNeural"
        voicePersona = defaults.string(forKey: Key.voicePersona) ?? "warm"
        voiceShowCaptions = defaults.object(forKey: Key.voiceShowCaptions) as? Bool ?? true
        if let data = defaults.data(forKey: Key.currentUser),
           let u = try? JSONDecoder().decode(UserProfile.self, from: data) {
            currentUser = u
        } else {
            currentUser = nil
        }
        if let data = defaults.data(forKey: Key.models),
           let list = try? JSONDecoder().decode([ModelInfo].self, from: data) {
            models = list
        } else {
            models = []
        }
        if Demo.isOn {
            apiKey = "demo"
            currentUser = UserProfile(id: "demo", username: "demo", name: "演示账号", role: "admin", toolsMode: "full", hasPassword: true)
            models = Demo.models
            model = Demo.models[0].id
        }
    }

    var config: APIConfig {
        APIConfig(baseURL: baseURL, apiKey: apiKey, model: model,
                  systemPrompt: systemPrompt, temperature: temperature, effort: effort)
    }

    var isSignedIn: Bool { config.hasAccessCode }
    var isConfigured: Bool { config.isComplete }

    var thinkingEffort: ThinkingEffort {
        get { ThinkingEffort(rawValue: effort) ?? .high }
        set { effort = newValue.rawValue }
    }

    var appearanceMode: AppearanceMode {
        get { AppearanceMode(rawValue: appearance) ?? .system }
        set { appearance = newValue.rawValue }
    }

    func applyLogin(token: String, user: UserProfile) {
        authNotice = nil
        currentUser = user
        apiKey = token.trimmingCharacters(in: .whitespacesAndNewlines)
    }

    func signOut(notice: String? = nil) {
        authNotice = notice
        currentUser = nil
        apiKey = ""
    }

    /// 同步当前登录账号档案（/v2/me）
    @discardableResult
    func refreshProfile() async throws -> UserProfile {
        let user = try await BackendAPI.me(config: config)
        currentUser = user
        return user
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
