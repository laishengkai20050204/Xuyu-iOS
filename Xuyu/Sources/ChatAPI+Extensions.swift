import Foundation

// MARK: - 账号常驻工件、通知、MCP 与定时任务扩展接口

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
    var lastStatus: String?

    enum CodingKeys: String, CodingKey {
        case id, name, prompt, model, enabled
        case scheduleKind = "schedule_kind"
        case timeSpec = "time_spec"
        case lastRunAt = "last_run_at"
        case nextRunAt = "next_run_at"
        case lastConvID = "last_conv_id"
        case lastStatus = "last_status"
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


extension BackendAPI {
    // MARK: 通知设置（Bark）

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


    // MARK: 定时任务与提醒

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


    // MARK: 账号常驻工作台工件管理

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
}
