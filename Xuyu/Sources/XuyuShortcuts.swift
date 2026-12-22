import AppIntents
import Foundation

/// AppIntents 与 RootView 之间的轻量桥接（支持冷启动待处理深链）。
@MainActor
enum XuyuIntentBridge {
    static let notification = Notification.Name("XuyuOpenDeepLink")
    private static var pendingURL: URL?

    static func dispatch(_ url: URL) {
        pendingURL = url
        NotificationCenter.default.post(name: notification, object: url)
    }

    static func consumePendingURL() -> URL? {
        let u = pendingURL
        pendingURL = nil
        return u
    }
}

struct QuickAskXuyuIntent: AppIntent {
    static var title: LocalizedStringResource = "向絮语提问"
    static var description = IntentDescription("快速打开絮语并填入提问内容，支持绑定 iPhone 操作按钮。")
    static var openAppWhenRun: Bool = true

    @Parameter(title: "问题内容")
    var prompt: String?

    func perform() async throws -> some IntentResult {
        var comps = URLComponents()
        comps.scheme = "xuyu"
        comps.host = "ask"
        let trimmed = (prompt ?? "").trimmingCharacters(in: .whitespacesAndNewlines)
        if !trimmed.isEmpty {
            comps.queryItems = [URLQueryItem(name: "text", value: trimmed)]
        }
        if let url = comps.url {
            await MainActor.run {
                XuyuIntentBridge.dispatch(url)
            }
        }
        return .result()
    }
}

struct QuickSaveMemoryIntent: AppIntent {
    static var title: LocalizedStringResource = "让絮语记住"
    static var description = IntentDescription("无需打开 App，直接把一条信息保存到你的絮语长期记忆。")
    static var openAppWhenRun: Bool = false

    @Parameter(title: "记忆内容")
    var content: String

    func perform() async throws -> some IntentResult & ProvidesDialog {
        let text = content.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !text.isEmpty else {
            return .result(dialog: "记忆内容不能为空哦。")
        }
        let server = UserDefaults.standard.string(forKey: "settings.server") ?? SettingsStore.defaultServer
        let token = SecretStore.get("settings.accessCode")
        guard !token.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty else {
            return .result(dialog: "请先打开絮语登录账号，再使用快速记忆。")
        }
        let cfg = APIConfig(
            baseURL: server,
            apiKey: token,
            model: "",
            systemPrompt: "",
            temperature: 0.7,
            effort: "high"
        )
        _ = try await BackendAPI.createMemory(content: text, category: "profile", pinned: false, config: cfg)
        return .result(dialog: "已记住：\(text)")
    }
}

struct OpenCloudBrowserIntent: AppIntent {
    static var title: LocalizedStringResource = "打开絮语云浏览器"
    static var description = IntentDescription("直接拉起絮语内置的云端浏览器。")
    static var openAppWhenRun: Bool = true

    func perform() async throws -> some IntentResult {
        if let url = URL(string: "xuyu://browser") {
            await MainActor.run {
                XuyuIntentBridge.dispatch(url)
            }
        }
        return .result()
    }
}

struct XuyuShortcutsProvider: AppShortcutsProvider {
    static var appShortcuts: [AppShortcut] {
        AppShortcut(
            intent: QuickAskXuyuIntent(),
            phrases: [
                "向\(.applicationName)提问",
                "用\(.applicationName)问个问题",
            ],
            shortTitle: "向絮语提问",
            systemImageName: "bubble.left.and.text.bubble.right"
        )
        AppShortcut(
            intent: QuickSaveMemoryIntent(),
            phrases: [
                "让\(.applicationName)记住",
                "用\(.applicationName)记一条记忆",
            ],
            shortTitle: "快速记忆",
            systemImageName: "brain.head.profile"
        )
        AppShortcut(
            intent: OpenCloudBrowserIntent(),
            phrases: [
                "打开\(.applicationName)云浏览器",
            ],
            shortTitle: "云浏览器",
            systemImageName: "globe"
        )
    }
}
