import Foundation
import UIKit

enum APIError: LocalizedError {
    case notConfigured
    case badResponse
    case http(Int, String)
    case server(String)
    case empty

    var errorDescription: String? {
        switch self {
        case .notConfigured:
            return "还没登录或还没选模型，请先到设置里检查。"
        case .badResponse:
            return "服务器返回了无法识别的内容。"
        case .http(let code, let body):
            if let detail = APIError.extractMessage(body), !detail.isEmpty {
                return detail
            }
            return "请求失败（HTTP \(code)）：\(body.prefix(300))"
        case .server(let msg):
            return msg
        case .empty:
            return "没有收到回复。"
        }
    }

    static func extractMessage(_ body: String) -> String? {
        guard let data = body.data(using: .utf8),
              let obj = try? JSONDecoder().decode(ErrorEnvelope.self, from: data) else { return nil }
        return obj.error?.message
    }
}

struct ErrorEnvelope: Decodable {
    struct Inner: Decodable { let message: String? }
    let error: Inner?
}

enum ChatAPI {
    static let session: URLSession = {
        let cfg = URLSessionConfiguration.default
        cfg.timeoutIntervalForRequest = 180
        cfg.timeoutIntervalForResource = 900
        return URLSession(configuration: cfg)
    }()
}

// MARK: - 絮语后端 v2.2：极简快照轮询（含实时有序 trace）+ 任意文件上传下载

private struct ConversationDTO: Decodable {
    let id: String
    let title: String?
    let model: String?
    let updated_at: Double?
    let running: Bool?
    let preview: String?
}

private struct MessageDTO: Decodable {
    let id: String
    let role: String
    let content: String?
    let status: String?
    let model: String?
    let run_id: String?
    let created_at: Double?
    let attachments: [FileAttachment]?
    let artifacts: [FileAttachment]?
    let cards: [ArtifactCard]?
    let steps: [ToolStep]?
    let trace: [TraceItem]?
    let thinking: String?
    let stats: MessageStats?
    let error: String?
    let progress: RunProgress?

    var message: ChatMessage {
        ChatMessage(
            id: id,
            role: ChatMessage.Role(rawValue: role) ?? .assistant,
            content: content ?? "",
            status: status ?? "done",
            model: model,
            runID: run_id,
            date: created_at.map { Date(timeIntervalSince1970: $0) } ?? Date(),
            attachments: attachments ?? [],
            artifacts: artifacts ?? [],
            cards: cards ?? [],
            steps: steps ?? [],
            trace: trace ?? [],
            thinking: thinking ?? "",
            stats: stats,
            errorText: error,
            progress: progress
        )
    }
}

private struct ListDTO: Decodable { let data: [ConversationDTO] }
private struct DetailDTO: Decodable {
    let conversation: ConversationDTO
    let messages: [MessageDTO]
}
private struct SendDTO: Decodable {
    let conversation: ConversationDTO
    let user_message: MessageDTO
    let assistant_message: MessageDTO
}
private struct ArtifactSubmitDTO: Decodable {
    let conversation: ConversationDTO
    let assistant_message: MessageDTO
}
private struct UploadDTO: Decodable {
    let file: FileAttachment
}
private struct RunPollDTO: Decodable {
    let run_id: String
    let status: String
    let rev: Int?
    let progress: RunProgress?
    let trace: [TraceItem]?
    let artifacts: [FileAttachment]?
    let cards: [ArtifactCard]?
    let error: String?
    let message: MessageDTO?
}

private struct SendBody: Encodable {
    let text: String
    let model: String
    let system: String
    let attachments: [String]
    let effort: String
    let referenced_artifacts: [String]?
    let client_device: String
    let ephemeral: Bool?
    let parent_conv_id: String?
}

private struct EditResendBody: Encodable {
    let message_id: String
    let text: String
    let model: String
    let system: String
    let effort: String
    let client_device: String
}

private struct ArtifactStateBody: Encodable {
    let state: [String: JSONValue]
}

private struct ArtifactStateResp: Decodable {
    let state_rev: Int
}

private struct ArtifactSubmitBody: Encodable {
    let state: [String: JSONValue]
    let summary: String?
    let model: String
    let system: String
    let effort: String
    let conv_id: String?
    let client_device: String
}

private struct AccountArtifactListDTO: Decodable {
    let data: [AccountArtifact]
}

private struct AccountArtifactOneDTO: Decodable {
    let artifact: AccountArtifact
}

private struct PromoteArtifactBody: Encodable {
    let title: String?
    let description: String?
}

private struct UpdateAccountArtifactBody: Encodable {
    let title: String?
    let description: String?
}

private struct RenameBody: Encodable { let title: String }

private struct LoginBody: Encodable {
    let username: String
    let password: String
}

private struct RegisterBody: Encodable {
    let username: String
    let password: String
    let name: String
    let invite_code: String
}

private struct ChangePasswordBody: Encodable {
    let old_password: String
    let new_password: String
    let rotate_token: Bool
}

private struct AuthResponseDTO: Decodable {
    let token: String
    let user: UserProfile
}

private struct MeResponseDTO: Decodable {
    let user: UserProfile
}

struct NotificationSettings: Codable, Equatable {
    var barkEnabled: Bool
    var barkURL: String
    var barkGroup: String
    var barkMinSeconds: Int

    enum CodingKeys: String, CodingKey {
        case barkEnabled = "bark_enabled"
        case barkURL = "bark_url"
        case barkGroup = "bark_group"
        case barkMinSeconds = "bark_min_seconds"
    }

    static let empty = NotificationSettings(barkEnabled: false, barkURL: "", barkGroup: "絮语", barkMinSeconds: 0)
}

private struct NotificationRespDTO: Decodable {
    let notifications: NotificationSettings
}

private struct NotificationTestBody: Encodable {
    let bark_url: String
    let bark_group: String
}

private struct NotificationTestRespDTO: Decodable {
    let ok: Bool
    let bark_url: String?
}

struct MCPOAuthStatus: Codable, Equatable, Hashable {
    var status: String          // authorized / expired / none
    var hasRefreshToken: Bool
    var expiresAt: Double?
    var authorizedAt: Double?
    var clientID: String
    var scope: String
    var hasClientSecret: Bool

    enum CodingKeys: String, CodingKey {
        case status, scope
        case hasRefreshToken = "has_refresh_token"
        case expiresAt = "expires_at"
        case authorizedAt = "authorized_at"
        case clientID = "client_id"
        case hasClientSecret = "has_client_secret"
    }

    var isAuthorized: Bool { status == "authorized" }
    var isExpired: Bool { status == "expired" }
}

struct MCPServerItem: Identifiable, Codable, Equatable, Hashable {
    var id: String
    var name: String
    var transport: String       // http / sse / stdio
    var url: String
    var headers: [String: String]
    var command: String
    var args: [String]
    var env: [String: String]
    var enabled: Bool
    var allowed: Bool
    var oauth: MCPOAuthStatus?

    enum CodingKeys: String, CodingKey {
        case id, name, transport, url, headers, command, args, env, enabled, allowed, oauth
    }

    init(id: String = "",
         name: String = "",
         transport: String = "http",
         url: String = "",
         headers: [String: String] = [:],
         command: String = "",
         args: [String] = [],
         env: [String: String] = [:],
         enabled: Bool = true,
         allowed: Bool = true,
         oauth: MCPOAuthStatus? = nil) {
        self.id = id
        self.name = name
        self.transport = transport
        self.url = url
        self.headers = headers
        self.command = command
        self.args = args
        self.env = env
        self.enabled = enabled
        self.allowed = allowed
        self.oauth = oauth
    }

    init(from decoder: Decoder) throws {
        let c = try decoder.container(keyedBy: CodingKeys.self)
        id = (try? c.decode(String.self, forKey: .id)) ?? UUID().uuidString
        name = (try? c.decode(String.self, forKey: .name)) ?? ""
        transport = (try? c.decode(String.self, forKey: .transport)) ?? "http"
        url = (try? c.decodeIfPresent(String.self, forKey: .url)) ?? ""
        headers = (try? c.decodeIfPresent([String: String].self, forKey: .headers)) ?? [:]
        command = (try? c.decodeIfPresent(String.self, forKey: .command)) ?? ""
        args = (try? c.decodeIfPresent([String].self, forKey: .args)) ?? []
        env = (try? c.decodeIfPresent([String: String].self, forKey: .env)) ?? [:]
        enabled = (try? c.decodeIfPresent(Bool.self, forKey: .enabled)) ?? true
        allowed = (try? c.decodeIfPresent(Bool.self, forKey: .allowed)) ?? true
        oauth = try? c.decodeIfPresent(MCPOAuthStatus.self, forKey: .oauth)
    }

    var transportBadge: String {
        switch transport.lowercased() {
        case "http": return "HTTP"
        case "sse": return "SSE"
        case "stdio": return "Stdio"
        default: return transport.uppercased()
        }
    }

    var endpointSummary: String {
        if transport == "stdio" {
            let parts = ([command] + args).filter { !$0.isEmpty }
            return parts.joined(separator: " ")
        }
        return url
    }
}

struct MCPToolSummary: Identifiable, Decodable, Equatable {
    var id: String { name }
    let name: String
    let description: String
}

struct MCPTestResult: Decodable, Equatable {
    let ok: Bool
    let elapsedMs: Int
    let toolCount: Int
    let tools: [MCPToolSummary]

    enum CodingKeys: String, CodingKey {
        case ok, tools
        case elapsedMs = "elapsed_ms"
        case toolCount = "tool_count"
    }
}

private struct MCPListDTO: Decodable {
    let data: [MCPServerItem]
    let allow_stdio: Bool?
}

private struct MCPOneDTO: Decodable {
    let server: MCPServerItem
}

private struct MCPImportBody: Encodable {
    let json: String
}

struct MCPImportResult: Decodable {
    let imported: [String]
    let skipped: [String]
    let data: [MCPServerItem]
}

private struct MCPUpsertBody: Encodable {
    let name: String
    let transport: String
    let url: String?
    let headers: [String: String]?
    let command: String?
    let args: [String]?
    let env: [String: String]?
    let enabled: Bool
    let oauth_client_id: String?
    let oauth_client_secret: String?
    let oauth_scope: String?
}

private struct MCPOAuthStartBody: Encodable {
    let public_api_base: String?
}

private struct MCPOAuthStartResp: Decodable {
    let authorize_url: String
    let redirect_uri: String?
}

extension Conversation {
    fileprivate mutating func apply(_ d: ConversationDTO) {
        if let t = d.title, !t.isEmpty { title = t }
        if let m = d.model { model = m }
        if let u = d.updated_at { updatedAt = Date(timeIntervalSince1970: u) }
        if let r = d.running { running = r }
        if let p = d.preview { preview = p }
    }

    fileprivate init(_ d: ConversationDTO) {
        self.init(id: d.id)
        apply(d)
    }
}

enum RunPollResult {
    case notModified
    case active(
        status: String,
        progress: RunProgress?,
        trace: [TraceItem],
        artifacts: [FileAttachment],
        cards: [ArtifactCard],
        etag: String?
    )
    case finished(status: String, message: ChatMessage?, error: String?, etag: String?)
}

enum BackendAPI {
    private static func url(_ path: String, config: APIConfig) throws -> URL {
        guard var root = config.v1Root else { throw APIError.notConfigured }
        if root.hasSuffix("/v1") { root.removeLast(3) }
        let suffix = path.hasPrefix("/v2/") ? path : ("/v2" + path)
        guard let u = URL(string: root + suffix) else { throw APIError.notConfigured }
        return u
    }

    private static func request(_ method: String, _ path: String, config: APIConfig, body: Data? = nil) throws -> URLRequest {
        guard config.hasAccessCode else { throw APIError.notConfigured }
        var req = URLRequest(url: try url(path, config: config))
        req.httpMethod = method
        req.timeoutInterval = 30
        req.setValue("application/json", forHTTPHeaderField: "Content-Type")
        req.setValue("Bearer \(config.apiKey.trimmingCharacters(in: .whitespacesAndNewlines))",
                     forHTTPHeaderField: "Authorization")
        req.httpBody = body
        return req
    }

    private static func call<T: Decodable>(_ method: String, _ path: String, config: APIConfig,
                                           body: Data? = nil, as type: T.Type) async throws -> T {
        let req = try request(method, path, config: config, body: body)
        let (data, response) = try await ChatAPI.session.data(for: req)
        guard let http = response as? HTTPURLResponse else { throw APIError.badResponse }
        guard (200..<300).contains(http.statusCode) else {
            throw APIError.http(http.statusCode, String(decoding: data, as: UTF8.self))
        }
        do {
            return try JSONDecoder().decode(T.self, from: data)
        } catch {
            throw APIError.badResponse
        }
    }

    private static func publicCall<T: Decodable>(_ method: String, _ path: String, config: APIConfig,
                                                 body: Data? = nil, as type: T.Type) async throws -> T {
        var req = URLRequest(url: try url(path, config: config))
        req.httpMethod = method
        req.timeoutInterval = 30
        req.setValue("application/json", forHTTPHeaderField: "Content-Type")
        req.httpBody = body
        let (data, response) = try await ChatAPI.session.data(for: req)
        guard let http = response as? HTTPURLResponse else { throw APIError.badResponse }
        guard (200..<300).contains(http.statusCode) else {
            throw APIError.http(http.statusCode, String(decoding: data, as: UTF8.self))
        }
        do {
            return try JSONDecoder().decode(T.self, from: data)
        } catch {
            throw APIError.badResponse
        }
    }

    private struct OK: Decodable {}

    static func login(username: String, password: String, config: APIConfig) async throws -> (token: String, user: UserProfile) {
        let body = try JSONEncoder().encode(LoginBody(username: username, password: password))
        let res = try await publicCall("POST", "/auth/login", config: config, body: body, as: AuthResponseDTO.self)
        return (res.token, res.user)
    }

    static func register(username: String, password: String, name: String, inviteCode: String, config: APIConfig) async throws -> (token: String, user: UserProfile) {
        let body = try JSONEncoder().encode(RegisterBody(username: username, password: password, name: name, invite_code: inviteCode))
        let res = try await publicCall("POST", "/auth/register", config: config, body: body, as: AuthResponseDTO.self)
        return (res.token, res.user)
    }

    static func me(config: APIConfig) async throws -> UserProfile {
        try await call("GET", "/me", config: config, as: MeResponseDTO.self).user
    }

    static func getNotifications(config: APIConfig) async throws -> NotificationSettings {
        try await call("GET", "/notifications", config: config, as: NotificationRespDTO.self).notifications
    }

    static func updateNotifications(_ settings: NotificationSettings, config: APIConfig) async throws -> NotificationSettings {
        let body = try JSONEncoder().encode(settings)
        return try await call("PATCH", "/notifications", config: config, body: body, as: NotificationRespDTO.self).notifications
    }

    static func testNotification(barkURL: String, barkGroup: String, config: APIConfig) async throws -> String? {
        let body = try JSONEncoder().encode(NotificationTestBody(bark_url: barkURL, bark_group: barkGroup))
        return try await call("POST", "/notifications/test", config: config, body: body, as: NotificationTestRespDTO.self).bark_url
    }

    // MARK: 自定义 MCP 管理与连通性测试

    static func listMCP(config: APIConfig) async throws -> (servers: [MCPServerItem], allowStdio: Bool) {
        let res = try await call("GET", "/mcp", config: config, as: MCPListDTO.self)
        return (res.data, res.allow_stdio ?? false)
    }

    static func createMCP(_ item: MCPServerItem,
                          oauthClientID: String? = nil,
                          oauthClientSecret: String? = nil,
                          oauthScope: String? = nil,
                          config: APIConfig) async throws -> MCPServerItem {
        let body = try JSONEncoder().encode(MCPUpsertBody(
            name: item.name,
            transport: item.transport,
            url: item.transport == "stdio" ? nil : item.url,
            headers: item.transport == "stdio" ? nil : item.headers,
            command: item.transport == "stdio" ? item.command : nil,
            args: item.transport == "stdio" ? item.args : nil,
            env: item.transport == "stdio" ? item.env : nil,
            enabled: item.enabled,
            oauth_client_id: item.transport == "stdio" ? nil : oauthClientID,
            oauth_client_secret: item.transport == "stdio" ? nil : oauthClientSecret,
            oauth_scope: item.transport == "stdio" ? nil : oauthScope
        ))
        return try await call("POST", "/mcp", config: config, body: body, as: MCPOneDTO.self).server
    }

    static func updateMCP(_ item: MCPServerItem,
                          oauthClientID: String? = nil,
                          oauthClientSecret: String? = nil,
                          oauthScope: String? = nil,
                          config: APIConfig) async throws -> MCPServerItem {
        let body = try JSONEncoder().encode(MCPUpsertBody(
            name: item.name,
            transport: item.transport,
            url: item.transport == "stdio" ? nil : item.url,
            headers: item.transport == "stdio" ? nil : item.headers,
            command: item.transport == "stdio" ? item.command : nil,
            args: item.transport == "stdio" ? item.args : nil,
            env: item.transport == "stdio" ? item.env : nil,
            enabled: item.enabled,
            oauth_client_id: item.transport == "stdio" ? nil : oauthClientID,
            oauth_client_secret: item.transport == "stdio" ? nil : oauthClientSecret,
            oauth_scope: item.transport == "stdio" ? nil : oauthScope
        ))
        return try await call("PATCH", "/mcp/\(item.id)", config: config, body: body, as: MCPOneDTO.self).server
    }

    static func startMCPOAuth(id: String, config: APIConfig) async throws -> URL {
        var apiBase: String? = config.v1Root
        if let b = apiBase, b.hasSuffix("/v1") {
            apiBase = String(b.dropLast(3))
        }
        let body = try JSONEncoder().encode(MCPOAuthStartBody(public_api_base: apiBase))
        let res = try await call("POST", "/mcp/\(id)/oauth/start", config: config, body: body, as: MCPOAuthStartResp.self)
        guard let url = URL(string: res.authorize_url) else {
            throw APIError.badResponse
        }
        return url
    }

    static func revokeMCPOAuth(id: String, config: APIConfig) async throws -> MCPServerItem {
        return try await call("POST", "/mcp/\(id)/oauth/revoke", config: config, body: Data("{}".utf8), as: MCPOneDTO.self).server
    }

    static func deleteMCP(id: String, config: APIConfig) async throws {
        _ = try await call("DELETE", "/mcp/\(id)", config: config, as: OK.self)
    }

    static func importMCPJSON(_ rawJSON: String, config: APIConfig) async throws -> MCPImportResult {
        let body = try JSONEncoder().encode(MCPImportBody(json: rawJSON))
        return try await call("POST", "/mcp/import", config: config, body: body, as: MCPImportResult.self)
    }

    static func testMCP(id: String, config: APIConfig) async throws -> MCPTestResult {
        try await call("POST", "/mcp/\(id)/test", config: config, body: Data("{}".utf8), as: MCPTestResult.self)
    }

    static func testMCPDraft(_ item: MCPServerItem, config: APIConfig) async throws -> MCPTestResult {
        let body = try JSONEncoder().encode(MCPUpsertBody(
            name: item.name.isEmpty ? "draft_test" : item.name,
            transport: item.transport,
            url: item.transport == "stdio" ? nil : item.url,
            headers: item.transport == "stdio" ? nil : item.headers,
            command: item.transport == "stdio" ? item.command : nil,
            args: item.transport == "stdio" ? item.args : nil,
            env: item.transport == "stdio" ? item.env : nil,
            enabled: item.enabled,
            oauth_client_id: nil,
            oauth_client_secret: nil,
            oauth_scope: nil
        ))
        return try await call("POST", "/mcp/test", config: config, body: body, as: MCPTestResult.self)
    }

    static func changePassword(oldPassword: String, newPassword: String, rotateToken: Bool, config: APIConfig) async throws -> (token: String, user: UserProfile) {
        let body = try JSONEncoder().encode(ChangePasswordBody(old_password: oldPassword, new_password: newPassword, rotate_token: rotateToken))
        let res = try await call("POST", "/auth/password", config: config, body: body, as: AuthResponseDTO.self)
        return (res.token, res.user)
    }

    static func listConversations(config: APIConfig) async throws -> [Conversation] {
        try await call("GET", "/conversations", config: config, as: ListDTO.self).data.map { Conversation($0) }
    }

    static func conversation(_ id: String, config: APIConfig) async throws -> Conversation {
        let d = try await call("GET", "/conversations/\(id)", config: config, as: DetailDTO.self)
        var c = Conversation(d.conversation)
        c.messages = d.messages.map(\.message)
        c.running = c.messages.contains { $0.isActive }
        c.loaded = true
        return c
    }

    @MainActor
    private static func currentClientDevice() -> String {
        switch UIDevice.current.userInterfaceIdiom {
        case .pad: return "pad"
        case .mac: return "desktop"
        default: return "phone"
        }
    }

    static func send(_ text: String, attachments: [String], referencedArtifactIDs: [String] = [],
                     conversationID: String, ephemeral: Bool = false,
                     parentConversationID: String? = nil, config: APIConfig)
        async throws -> (conversation: Conversation, user: ChatMessage, assistant: ChatMessage) {
        let device = await currentClientDevice()
        let parentID = (ephemeral && parentConversationID?.isEmpty == false) ? parentConversationID : nil
        let body = try JSONEncoder().encode(SendBody(
            text: text,
            model: config.model.trimmingCharacters(in: .whitespaces),
            system: config.systemPrompt.trimmingCharacters(in: .whitespacesAndNewlines),
            attachments: attachments,
            effort: config.effort,
            referenced_artifacts: referencedArtifactIDs.isEmpty ? nil : referencedArtifactIDs,
            client_device: device,
            ephemeral: ephemeral ? true : nil,
            parent_conv_id: parentID))
        let d = try await call("POST", "/conversations/\(conversationID)/messages", config: config,
                               body: body, as: SendDTO.self)
        return (Conversation(d.conversation), d.user_message.message, d.assistant_message.message)
    }

    static func editAndResend(conversationID: String, messageID: String, text: String, config: APIConfig)
        async throws -> (conversation: Conversation, user: ChatMessage, assistant: ChatMessage) {
        let device = await currentClientDevice()
        let body = try JSONEncoder().encode(EditResendBody(
            message_id: messageID,
            text: text,
            model: config.model.trimmingCharacters(in: .whitespaces),
            system: config.systemPrompt.trimmingCharacters(in: .whitespacesAndNewlines),
            effort: config.effort,
            client_device: device
        ))
        let d = try await call("POST", "/conversations/\(conversationID)/edit-resend", config: config,
                               body: body, as: SendDTO.self)
        return (Conversation(d.conversation), d.user_message.message, d.assistant_message.message)
    }

    // MARK: - 定时任务管理

    static func listSchedules(config: APIConfig) async throws -> [ScheduledTaskItem] {
        try await call("GET", "/schedules", config: config, as: ScheduleListDTO.self).data
    }

    static func createSchedule(
        name: String,
        prompt: String,
        kind: String,
        timeSpec: String,
        model: String,
        config: APIConfig
    ) async throws -> ScheduledTaskItem {
        let body = try JSONEncoder().encode(ScheduleUpsertBody(
            name: name,
            prompt: prompt,
            schedule_kind: kind,
            time_spec: timeSpec,
            model: model,
            enabled: true
        ))
        return try await call("POST", "/schedules", config: config, body: body, as: ScheduleOneDTO.self).schedule
    }

    static func updateSchedule(
        id: String,
        name: String? = nil,
        prompt: String? = nil,
        kind: String? = nil,
        timeSpec: String? = nil,
        enabled: Bool? = nil,
        config: APIConfig
    ) async throws -> ScheduledTaskItem {
        let body = try JSONEncoder().encode(SchedulePatchBody(
            name: name,
            prompt: prompt,
            schedule_kind: kind,
            time_spec: timeSpec,
            enabled: enabled
        ))
        return try await call("PATCH", "/schedules/\(id)", config: config, body: body, as: ScheduleOneDTO.self).schedule
    }

    static func deleteSchedule(id: String, config: APIConfig) async throws {
        _ = try await call("DELETE", "/schedules/\(id)", config: config, as: OK.self)
    }

    static func runScheduleNow(id: String, config: APIConfig) async throws -> String? {
        try await call("POST", "/schedules/\(id)/run", config: config, body: Data("{}".utf8), as: ScheduleRunRespDTO.self).conv_id
    }

    static func pollRun(runID: String, etag: String?, config: APIConfig) async throws -> RunPollResult {
        var req = try request("GET", "/runs/\(runID)", config: config)
        req.timeoutInterval = 20
        req.cachePolicy = .reloadIgnoringLocalCacheData
        if let etag { req.setValue(etag, forHTTPHeaderField: "If-None-Match") }
        let (data, response) = try await ChatAPI.session.data(for: req)
        guard let http = response as? HTTPURLResponse else { throw APIError.badResponse }
        if http.statusCode == 304 { return .notModified }
        guard (200..<300).contains(http.statusCode) else {
            throw APIError.http(http.statusCode, String(decoding: data, as: UTF8.self))
        }
        let nextEtag = http.value(forHTTPHeaderField: "ETag")
        guard let dto = try? JSONDecoder().decode(RunPollDTO.self, from: data) else {
            throw APIError.badResponse
        }
        if dto.status == "running" || dto.status == "queued" {
            return .active(
                status: dto.status,
                progress: dto.progress,
                trace: dto.trace ?? [],
                artifacts: dto.artifacts ?? [],
                cards: dto.cards ?? [],
                etag: nextEtag
            )
        }
        return .finished(status: dto.status, message: dto.message?.message, error: dto.error, etag: nextEtag)
    }

    static func stop(runID: String, config: APIConfig) async throws {
        _ = try await call("POST", "/runs/\(runID)/stop", config: config, body: Data("{}".utf8), as: OK.self)
    }

    static func delete(_ id: String, config: APIConfig) async throws {
        _ = try await call("DELETE", "/conversations/\(id)", config: config, as: OK.self)
    }

    static func rename(_ id: String, to title: String, config: APIConfig) async throws {
        let body = try JSONEncoder().encode(RenameBody(title: title))
        _ = try await call("PATCH", "/conversations/\(id)", config: config, body: body, as: OK.self)
    }

    /// 账号常驻工作台工件列表与管理（脱离会话独立存在）
    static func listAccountArtifacts(config: APIConfig) async throws -> [AccountArtifact] {
        try await call("GET", "/account-artifacts", config: config, as: AccountArtifactListDTO.self).data
    }

    static func getAccountArtifact(id: String, config: APIConfig) async throws -> AccountArtifact {
        try await call("GET", "/account-artifacts/\(id)", config: config, as: AccountArtifactOneDTO.self).artifact
    }

    static func promoteArtifact(id: String, title: String? = nil, description: String? = nil, config: APIConfig) async throws -> AccountArtifact {
        let body = try JSONEncoder().encode(PromoteArtifactBody(title: title, description: description))
        return try await call("POST", "/artifacts/\(id)/promote", config: config, body: body, as: AccountArtifactOneDTO.self).artifact
    }

    static func unpromoteArtifact(id: String, config: APIConfig) async throws {
        _ = try await call("POST", "/artifacts/\(id)/unpromote", config: config, body: Data("{}".utf8), as: OK.self)
    }

    static func updateAccountArtifact(id: String, title: String?, description: String?, config: APIConfig) async throws -> AccountArtifact {
        let body = try JSONEncoder().encode(UpdateAccountArtifactBody(title: title, description: description))
        return try await call("PATCH", "/account-artifacts/\(id)", config: config, body: body, as: AccountArtifactOneDTO.self).artifact
    }

    static func deleteAccountArtifact(id: String, config: APIConfig) async throws {
        _ = try await call("DELETE", "/account-artifacts/\(id)", config: config, as: OK.self)
    }

    /// 同步交互式 Artifact 状态（checklist / HTML / 表单草稿）到服务器
    static func syncArtifactState(artifactID: String, state: [String: JSONValue], config: APIConfig) async throws -> Int {
        let body = try JSONEncoder().encode(ArtifactStateBody(state: state))
        return try await call("PATCH", "/artifacts/\(artifactID)/state", config: config, body: body, as: ArtifactStateResp.self).state_rev
    }

    /// 提交提问表单或交互式 HTML 结果，后端静默落库并直接唤醒智能体续跑（不产生多余用户气泡）
    static func submitArtifact(artifactID: String, state: [String: JSONValue], summary: String?,
                               conversationID: String? = nil, config: APIConfig)
        async throws -> (conversation: Conversation, assistant: ChatMessage) {
        let device = await currentClientDevice()
        let body = try JSONEncoder().encode(ArtifactSubmitBody(
            state: state,
            summary: summary,
            model: config.model.trimmingCharacters(in: .whitespaces),
            system: config.systemPrompt.trimmingCharacters(in: .whitespacesAndNewlines),
            effort: config.effort,
            conv_id: conversationID,
            client_device: device
        ))
        let d = try await call("POST", "/artifacts/\(artifactID)/submit", config: config, body: body, as: ArtifactSubmitDTO.self)
        return (Conversation(d.conversation), d.assistant_message.message)
    }

    static func uploadFile(data: Data, filename: String, mime: String, conversationID: String?, config: APIConfig) async throws -> FileAttachment {
        guard config.hasAccessCode else { throw APIError.notConfigured }
        var req = URLRequest(url: try url("/files", config: config))
        req.httpMethod = "POST"
        req.timeoutInterval = 180
        req.setValue(mime, forHTTPHeaderField: "Content-Type")
        let encodedName = filename.addingPercentEncoding(withAllowedCharacters: .urlPathAllowed) ?? "file"
        req.setValue(encodedName, forHTTPHeaderField: "X-Filename")
        if let cid = conversationID, !cid.isEmpty {
            req.setValue(cid, forHTTPHeaderField: "X-Conv-Id")
        }
        req.setValue("Bearer \(config.apiKey.trimmingCharacters(in: .whitespacesAndNewlines))",
                     forHTTPHeaderField: "Authorization")
        let (respData, response) = try await ChatAPI.session.upload(for: req, from: data)
        guard let http = response as? HTTPURLResponse else { throw APIError.badResponse }
        guard (200..<300).contains(http.statusCode) else {
            throw APIError.http(http.statusCode, String(decoding: respData, as: UTF8.self))
        }
        guard let dto = try? JSONDecoder().decode(UploadDTO.self, from: respData) else {
            throw APIError.badResponse
        }
        return dto.file
    }

    static func cachedFileURL(_ file: FileAttachment) -> URL? {
        let revTag = "v\(file.contentRev ?? 1)"
        let dir = FileManager.default.temporaryDirectory.appendingPathComponent("xuyu-files/\(file.id)/\(revTag)", isDirectory: true)
        let safeName = file.name.replacingOccurrences(of: "/", with: "_")
        let dest = dir.appendingPathComponent(safeName.isEmpty ? file.id : safeName)
        return FileManager.default.fileExists(atPath: dest.path) ? dest : nil
    }

    static func downloadFile(_ file: FileAttachment, config: APIConfig) async throws -> URL {
        if let cached = cachedFileURL(file) {
            return cached
        }
        let revTag = "v\(file.contentRev ?? 1)"
        let dir = FileManager.default.temporaryDirectory.appendingPathComponent("xuyu-files/\(file.id)/\(revTag)", isDirectory: true)
        let safeName = file.name.replacingOccurrences(of: "/", with: "_")
        let dest = dir.appendingPathComponent(safeName.isEmpty ? file.id : safeName)
        guard config.hasAccessCode else { throw APIError.notConfigured }
        var req = URLRequest(url: try url(file.url, config: config))
        req.httpMethod = "GET"
        req.timeoutInterval = 180
        req.setValue("Bearer \(config.apiKey.trimmingCharacters(in: .whitespacesAndNewlines))",
                     forHTTPHeaderField: "Authorization")
        let (tempURL, response) = try await ChatAPI.session.download(for: req)
        guard let http = response as? HTTPURLResponse else { throw APIError.badResponse }
        guard (200..<300).contains(http.statusCode) else {
            throw APIError.http(http.statusCode, "下载文件失败")
        }
        try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        if FileManager.default.fileExists(atPath: dest.path) {
            try? FileManager.default.removeItem(at: dest)
        }
        try FileManager.default.moveItem(at: tempURL, to: dest)
        return dest
    }
}

// MARK: - 模型列表

struct ModelInfo: Codable, Hashable, Identifiable {
    var id: String
    var label: String
    var group: String
    var agent: String
    var isDefault: Bool

    enum CodingKeys: String, CodingKey {
        case id, label, group, agent
        case isDefault = "default"
    }

    init(id: String, label: String, group: String, agent: String, isDefault: Bool = false) {
        self.id = id
        self.label = label
        self.group = group
        self.agent = agent
        self.isDefault = isDefault
    }

    init(from decoder: Decoder) throws {
        let c = try decoder.container(keyedBy: CodingKeys.self)
        id = try c.decode(String.self, forKey: .id)
        label = (try? c.decodeIfPresent(String.self, forKey: .label)) ?? id
        group = (try? c.decodeIfPresent(String.self, forKey: .group)) ?? "模型"
        agent = (try? c.decodeIfPresent(String.self, forKey: .agent)) ?? ""
        isDefault = (try? c.decodeIfPresent(Bool.self, forKey: .isDefault)) ?? false
    }
}

private struct ModelListV2: Decodable { let data: [ModelInfo] }

extension BackendAPI {
    static func models(config: APIConfig) async throws -> [ModelInfo] {
        guard config.hasAccessCode else { throw APIError.notConfigured }
        guard var root = config.v1Root else { throw APIError.notConfigured }
        if root.hasSuffix("/v1") { root.removeLast(3) }
        guard let url = URL(string: root + "/v2/models") else { throw APIError.notConfigured }
        var req = URLRequest(url: url)
        req.timeoutInterval = 30
        req.setValue("Bearer \(config.apiKey.trimmingCharacters(in: .whitespacesAndNewlines))",
                     forHTTPHeaderField: "Authorization")
        let (data, response) = try await ChatAPI.session.data(for: req)
        guard let http = response as? HTTPURLResponse else { throw APIError.badResponse }
        guard (200..<300).contains(http.statusCode) else {
            throw APIError.http(http.statusCode, String(decoding: data, as: UTF8.self))
        }
        guard let list = try? JSONDecoder().decode(ModelListV2.self, from: data) else { throw APIError.badResponse }
        return list.data
    }
}

// MARK: - 定时任务数据模型

struct ScheduledTaskItem: Identifiable, Codable, Equatable {
    var id: String
    var name: String
    var prompt: String
    var scheduleKind: String
    var timeSpec: String
    var model: String
    var enabled: Bool
    var lastRunAt: Double?
    var nextRunAt: Double?
    var lastConvID: String

    enum CodingKeys: String, CodingKey {
        case id, name, prompt, model, enabled
        case scheduleKind = "schedule_kind"
        case timeSpec = "time_spec"
        case lastRunAt = "last_run_at"
        case nextRunAt = "next_run_at"
        case lastConvID = "last_conv_id"
    }

    var kindLabel: String {
        switch scheduleKind {
        case "daily": return "每天"
        case "interval": return "周期"
        case "once": return "单次"
        default: return scheduleKind
        }
    }

    var scheduleSummary: String {
        "\(kindLabel) · \(timeSpec)"
    }
}

private struct ScheduleListDTO: Decodable {
    let data: [ScheduledTaskItem]
}

private struct ScheduleOneDTO: Decodable {
    let schedule: ScheduledTaskItem
}

private struct ScheduleRunRespDTO: Decodable {
    let ok: Bool
    let conv_id: String?
}

private struct ScheduleUpsertBody: Encodable {
    let name: String
    let prompt: String
    let schedule_kind: String
    let time_spec: String
    let model: String
    let enabled: Bool
}

private struct SchedulePatchBody: Encodable {
    let name: String?
    let prompt: String?
    let schedule_kind: String?
    let time_spec: String?
    let enabled: Bool?
}

// MARK: - 云浏览器数据模型与接口

struct BrowserTabItem: Identifiable, Codable, Equatable {
    var id: String
    var title: String
    var url: String

    var hostDisplay: String {
        guard let u = URL(string: url), let h = u.host, !h.isEmpty else {
            return url.isEmpty ? "新标签页" : url
        }
        return h.hasPrefix("www.") ? String(h.dropFirst(4)) : h
    }
}

struct BrowserStateDTO: Decodable, Equatable {
    var available: Bool
    var error: String?
    var tabs: [BrowserTabItem]?
    var activeTabID: String?
    var url: String?
    var title: String?
    var width: Int?
    var height: Int?
    var seq: Int?

    enum CodingKeys: String, CodingKey {
        case available, error, tabs, url, title, width, height, seq
        case activeTabID = "active_tab_id"
    }
}

enum BrowserFrameResult {
    case notModified(url: String?, title: String?, tabID: String?, seq: Int, width: Int, height: Int)
    case updated(data: Data, url: String?, title: String?, tabID: String?, seq: Int, width: Int, height: Int)
}

extension BackendAPI {
    static func browserState(tabID: String? = nil, config: APIConfig) async throws -> BrowserStateDTO {
        var path = "/browser/state"
        if let tabID, !tabID.isEmpty,
           let encoded = tabID.addingPercentEncoding(withAllowedCharacters: .urlQueryAllowed) {
            path += "?tab_id=\(encoded)"
        }
        var req = try request("GET", path, config: config)
        req.timeoutInterval = 14
        req.cachePolicy = .reloadIgnoringLocalCacheData
        let (data, response) = try await ChatAPI.session.data(for: req)
        guard let http = response as? HTTPURLResponse else { throw APIError.badResponse }
        if http.statusCode == 503, let dto = try? JSONDecoder().decode(BrowserStateDTO.self, from: data) {
            return dto
        }
        guard (200..<300).contains(http.statusCode) else {
            throw APIError.http(http.statusCode, String(decoding: data, as: UTF8.self))
        }
        guard let dto = try? JSONDecoder().decode(BrowserStateDTO.self, from: data) else {
            throw APIError.badResponse
        }
        return dto
    }

    static func browserFrame(tabID: String? = nil, lastSeq: Int = 0, config: APIConfig) async throws -> BrowserFrameResult {
        var queryItems: [String] = []
        if let tabID, !tabID.isEmpty,
           let encoded = tabID.addingPercentEncoding(withAllowedCharacters: .urlQueryAllowed) {
            queryItems.append("tab_id=\(encoded)")
        }
        if lastSeq > 0 {
            queryItems.append("seq=\(lastSeq)")
        }
        let path = queryItems.isEmpty ? "/browser/frame" : "/browser/frame?" + queryItems.joined(separator: "&")
        var req = try request("GET", path, config: config)
        req.timeoutInterval = 14
        req.cachePolicy = .reloadIgnoringLocalCacheData
        if lastSeq > 0 {
            req.setValue("\"cb-\(lastSeq)\"", forHTTPHeaderField: "If-None-Match")
        }
        let (data, response) = try await ChatAPI.session.data(for: req)
        guard let http = response as? HTTPURLResponse else { throw APIError.badResponse }
        let seq = Int(http.value(forHTTPHeaderField: "X-Frame-Seq") ?? "") ?? lastSeq
        let w = Int(http.value(forHTTPHeaderField: "X-Frame-Width") ?? "") ?? 1280
        let h = Int(http.value(forHTTPHeaderField: "X-Frame-Height") ?? "") ?? 720
        let pageURL = http.value(forHTTPHeaderField: "X-Page-URL")?.removingPercentEncoding
        let pageTitle = http.value(forHTTPHeaderField: "X-Page-Title")?.removingPercentEncoding
        let activeTab = http.value(forHTTPHeaderField: "X-Tab-Id")
        if http.statusCode == 304 {
            return .notModified(url: pageURL, title: pageTitle, tabID: activeTab, seq: seq, width: w, height: h)
        }
        guard (200..<300).contains(http.statusCode) else {
            throw APIError.http(http.statusCode, String(decoding: data, as: UTF8.self))
        }
        return .updated(data: data, url: pageURL, title: pageTitle, tabID: activeTab, seq: seq, width: w, height: h)
    }

    static func browserAction(_ payload: [String: JSONValue], config: APIConfig) async throws -> BrowserStateDTO {
        let body = try JSONEncoder().encode(payload)
        var req = try request("POST", "/browser/action", config: config, body: body)
        req.timeoutInterval = 15
        req.cachePolicy = .reloadIgnoringLocalCacheData
        let (data, response) = try await ChatAPI.session.data(for: req)
        guard let http = response as? HTTPURLResponse else { throw APIError.badResponse }
        if http.statusCode == 503, let dto = try? JSONDecoder().decode(BrowserStateDTO.self, from: data) {
            return dto
        }
        guard (200..<300).contains(http.statusCode) else {
            throw APIError.http(http.statusCode, String(decoding: data, as: UTF8.self))
        }
        guard let dto = try? JSONDecoder().decode(BrowserStateDTO.self, from: data) else {
            throw APIError.badResponse
        }
        return dto
    }
}
