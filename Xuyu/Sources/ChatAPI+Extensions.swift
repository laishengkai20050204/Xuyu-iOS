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

    // MARK: 账号长期记忆管理

    static func listMemories(query: String = "", category: String = "", config: APIConfig) async throws -> MemoryListResponse {
        var params: [String] = []
        let q = query.trimmingCharacters(in: .whitespacesAndNewlines)
        if !q.isEmpty, let enc = q.addingPercentEncoding(withAllowedCharacters: .urlQueryAllowed) {
            params.append("q=\(enc)")
        }
        let c = category.trimmingCharacters(in: .whitespacesAndNewlines)
        if !c.isEmpty && c != "all", let enc = c.addingPercentEncoding(withAllowedCharacters: .urlQueryAllowed) {
            params.append("category=\(enc)")
        }
        let path = params.isEmpty ? "/memories" : "/memories?" + params.joined(separator: "&")
        return try await call("GET", path, config: config, as: MemoryListResponse.self)
    }

    static func createMemory(content: String, category: String, pinned: Bool, config: APIConfig) async throws -> MemoryItem {
        let body = try JSONEncoder().encode(MemoryCreateBody(content: content, category: category, pinned: pinned))
        return try await call("POST", "/memories", config: config, body: body, as: MemoryOneDTO.self).memory
    }

    static func updateMemory(id: String, content: String? = nil, category: String? = nil, pinned: Bool? = nil, config: APIConfig) async throws -> MemoryItem {
        let body = try JSONEncoder().encode(MemoryPatchBody(content: content, category: category, pinned: pinned))
        return try await call("PATCH", "/memories/\(id)", config: config, body: body, as: MemoryOneDTO.self).memory
    }

    static func deleteMemory(id: String, config: APIConfig) async throws {
        _ = try await call("DELETE", "/memories/\(id)", config: config, as: OK.self)
    }

    static func clearMemories(config: APIConfig) async throws {
        _ = try await call("DELETE", "/memories", config: config, as: OK.self)
    }

    static func updateMemorySettings(enabled: Bool? = nil, autoSave: Bool? = nil, config: APIConfig) async throws -> MemorySettings {
        let body = try JSONEncoder().encode(MemorySettingsPatchBody(enabled: enabled, auto_save: autoSave))
        return try await call("PATCH", "/memories/settings", config: config, body: body, as: MemorySettingsRespDTO.self).settings
    }
}

// MARK: - 长期记忆数据模型

enum MemoryCategory: String, CaseIterable, Identifiable, Codable {
    case preference
    case profile
    case project
    case rule

    var id: String { rawValue }

    var label: String {
        switch self {
        case .preference: return "偏好"
        case .profile: return "背景"
        case .project: return "项目"
        case .rule: return "约定"
        }
    }

    var icon: String {
        switch self {
        case .preference: return "slider.horizontal.3"
        case .profile: return "person.text.rectangle"
        case .project: return "folder"
        case .rule: return "checklist"
        }
    }

    static func from(_ raw: String) -> MemoryCategory {
        MemoryCategory(rawValue: raw) ?? .profile
    }
}

struct MemoryItem: Identifiable, Codable, Equatable {
    var id: String
    var category: String
    var content: String
    var pinned: Bool
    var source: String
    var sourceConvID: String?
    var createdAt: Double?
    var updatedAt: Double?

    enum CodingKeys: String, CodingKey {
        case id, category, content, pinned, source
        case sourceConvID = "source_conv_id"
        case createdAt = "created_at"
        case updatedAt = "updated_at"
    }

    var categoryEnum: MemoryCategory { MemoryCategory.from(category) }

    var sourceLabel: String {
        switch source {
        case "ai": return "AI 记录"
        case "migrated": return "已迁移"
        default: return "手动"
        }
    }

    var updatedDate: Date {
        Date(timeIntervalSince1970: updatedAt ?? createdAt ?? Date().timeIntervalSince1970)
    }
}

struct MemorySettings: Codable, Equatable {
    var enabled: Bool
    var autoSave: Bool

    enum CodingKeys: String, CodingKey {
        case enabled
        case autoSave = "auto_save"
    }

    static let defaultValue = MemorySettings(enabled: true, autoSave: true)
}

struct MemoryListResponse: Decodable {
    let data: [MemoryItem]
    let settings: MemorySettings
}

private struct MemoryOneDTO: Decodable {
    let memory: MemoryItem
}

private struct MemorySettingsRespDTO: Decodable {
    let settings: MemorySettings
}

private struct MemoryCreateBody: Encodable {
    let content: String
    let category: String
    let pinned: Bool
}

private struct MemoryPatchBody: Encodable {
    let content: String?
    let category: String?
    let pinned: Bool?
}

private struct MemorySettingsPatchBody: Encodable {
    let enabled: Bool?
    let auto_save: Bool?
}

// MARK: - AI 多模态语音转写

private struct AudioTranscribeDTO: Decodable {
    let text: String
    let model: String?
    let elapsed_ms: Int?
}

extension BackendAPI {
    static func transcribeAudio(
        data: Data,
        mime: String = "audio/wav",
        hint: String = "",
        config: APIConfig
    ) async throws -> String {
        guard config.hasAccessCode else { throw APIError.notConfigured }
        var req = URLRequest(url: try url("/audio/transcribe", config: config))
        req.httpMethod = "POST"
        req.timeoutInterval = 35
        req.setValue(mime, forHTTPHeaderField: "Content-Type")
        req.setValue(
            "Bearer \(config.apiKey.trimmingCharacters(in: .whitespacesAndNewlines))",
            forHTTPHeaderField: "Authorization"
        )
        let cleanHint = String(hint.trimmingCharacters(in: .whitespacesAndNewlines).prefix(180))
        if !cleanHint.isEmpty,
           let encoded = cleanHint.addingPercentEncoding(withAllowedCharacters: .urlQueryAllowed) {
            req.setValue(encoded, forHTTPHeaderField: "X-Speech-Hint")
        }
        let (respData, response) = try await ChatAPI.session.upload(for: req, from: data)
        guard let http = response as? HTTPURLResponse else { throw APIError.badResponse }
        guard (200..<300).contains(http.statusCode) else {
            throw APIError.http(http.statusCode, String(decoding: respData, as: UTF8.self))
        }
        guard let dto = try? JSONDecoder().decode(AudioTranscribeDTO.self, from: respData) else {
            throw APIError.badResponse
        }
        return dto.text.trimmingCharacters(in: .whitespacesAndNewlines)
    }

    // MARK: - 跨对话全文检索

    static func searchConversations(query: String, limit: Int = 20, config: APIConfig) async throws -> [ConversationSearchResult] {
        let q = query.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !q.isEmpty else { return [] }
        let encoded = q.addingPercentEncoding(withAllowedCharacters: .urlQueryAllowed) ?? ""
        return try await call("GET", "/search?q=\(encoded)&limit=\(limit)", config: config, as: SearchRespDTO.self).data
    }

    // MARK: - 对话工作区文件

    static func listWorkspaceFiles(conversationID: String, config: APIConfig) async throws -> [WorkspaceFileItem] {
        try await call("GET", "/conversations/\(conversationID)/workspace-files", config: config, as: WorkspaceFilesRespDTO.self).data
    }

    static func downloadWorkspaceFile(conversationID: String, path: String, name: String, config: APIConfig) async throws -> URL {
        guard config.hasAccessCode else { throw APIError.notConfigured }
        let encodedPath = path.addingPercentEncoding(withAllowedCharacters: .urlQueryAllowed) ?? path
        let dir = FileManager.default.temporaryDirectory
            .appendingPathComponent("xuyu-ws-files/\(conversationID)", isDirectory: true)
        let safeName = name.replacingOccurrences(of: "/", with: "_")
        let dest = dir.appendingPathComponent(safeName.isEmpty ? "file" : safeName)
        var req = URLRequest(url: try url("/conversations/\(conversationID)/workspace-file?path=\(encodedPath)", config: config))
        req.httpMethod = "GET"
        req.timeoutInterval = 90
        req.setValue("Bearer \(config.apiKey.trimmingCharacters(in: .whitespacesAndNewlines))", forHTTPHeaderField: "Authorization")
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

    // MARK: - 定时任务执行记录

    static func listScheduleRuns(id: String, limit: Int = 15, config: APIConfig) async throws -> [ScheduleRunItem] {
        try await call("GET", "/schedules/\(id)/runs?limit=\(limit)", config: config, as: ScheduleRunsRespDTO.self).data
    }

    // MARK: - 排队消息撤回与直接发送（原生中途注入）

    static func recallQueuedRun(runID: String, config: APIConfig) async throws -> RecallRunResponse {
        try await call("POST", "/runs/\(runID)/recall", config: config, as: RecallRunResponse.self)
    }

    static func sendQueuedRunNow(runID: String, config: APIConfig) async throws -> SendNowRunResponse {
        try await call("POST", "/runs/\(runID)/send-now", config: config, as: SendNowRunResponse.self)
    }

    // MARK: - API 消耗与费用汇总

    static func getUsageSummary(days: Int = 30, config: APIConfig) async throws -> UsageSummaryResponse {
        try await call("GET", "/usage?days=\(days)", config: config, as: UsageSummaryResponse.self)
    }

    static func updateUsageBudget(
        weeklyLimitUsd: Double? = nil,
        enforced: Bool? = nil,
        modelflareGroup: String? = nil,
        config: APIConfig
    ) async throws -> UsageSummaryResponse {
        var payload: [String: Any] = [:]
        if let weeklyLimitUsd { payload["weekly_limit_usd"] = weeklyLimitUsd }
        if let enforced { payload["enforced"] = enforced }
        if let modelflareGroup { payload["modelflare_group"] = modelflareGroup }
        let body = try JSONSerialization.data(withJSONObject: payload)
        return try await call("PATCH", "/usage/budget", config: config, body: body, as: UsageSummaryResponse.self)
    }

    // MARK: - 项目（Projects）管理

    private struct ProjectListRespDTO: Decodable {
        let data: [ProjectItem]
    }

    private struct ProjectSingleRespDTO: Decodable {
        let project: ProjectItem
    }

    private struct ProjectFileRespDTO: Decodable {
        let file: ProjectKnowledgeFile
    }

    static func listProjects(config: APIConfig) async throws -> [ProjectItem] {
        try await call("GET", "/projects", config: config, as: ProjectListRespDTO.self).data
    }

    static func getProject(id: String, config: APIConfig) async throws -> ProjectDetailResponse {
        try await call("GET", "/projects/\(id)", config: config, as: ProjectDetailResponse.self)
    }

    static func createProject(
        name: String,
        description: String,
        instructions: String,
        icon: String,
        config: APIConfig
    ) async throws -> ProjectItem {
        let payload: [String: Any] = [
            "name": name,
            "description": description,
            "instructions": instructions,
            "icon": icon,
        ]
        let body = try JSONSerialization.data(withJSONObject: payload)
        return try await call("POST", "/projects", config: config, body: body, as: ProjectSingleRespDTO.self).project
    }

    static func updateProject(
        id: String,
        name: String? = nil,
        description: String? = nil,
        instructions: String? = nil,
        icon: String? = nil,
        pinned: Bool? = nil,
        memoryEnabled: Bool? = nil,
        config: APIConfig
    ) async throws -> ProjectItem {
        var payload: [String: Any] = [:]
        if let name { payload["name"] = name }
        if let description { payload["description"] = description }
        if let instructions { payload["instructions"] = instructions }
        if let icon { payload["icon"] = icon }
        if let pinned { payload["pinned"] = pinned }
        if let memoryEnabled { payload["memory_enabled"] = memoryEnabled }
        let body = try JSONSerialization.data(withJSONObject: payload)
        return try await call("PATCH", "/projects/\(id)", config: config, body: body, as: ProjectSingleRespDTO.self).project
    }

    static func deleteProject(id: String, config: APIConfig) async throws {
        _ = try await call("DELETE", "/projects/\(id)", config: config, as: OK.self)
    }

    static func addProjectFile(
        projectID: String,
        title: String,
        content: String,
        mime: String = "text/plain",
        config: APIConfig
    ) async throws -> ProjectKnowledgeFile {
        let payload: [String: Any] = [
            "title": title,
            "content": content,
            "mime": mime,
        ]
        let body = try JSONSerialization.data(withJSONObject: payload)
        return try await call("POST", "/projects/\(projectID)/files", config: config, body: body, as: ProjectFileRespDTO.self).file
    }

    static func deleteProjectFile(projectID: String, fileID: String, config: APIConfig) async throws {
        _ = try await call("DELETE", "/projects/\(projectID)/files/\(fileID)", config: config, as: OK.self)
    }

    private struct ProjectMemoryRespDTO: Decodable {
        let memory: ProjectMemoryItem
    }

    static func addProjectMemory(
        projectID: String,
        content: String,
        pinned: Bool = false,
        config: APIConfig
    ) async throws -> ProjectMemoryItem {
        let payload: [String: Any] = [
            "content": content,
            "pinned": pinned,
        ]
        let body = try JSONSerialization.data(withJSONObject: payload)
        return try await call("POST", "/projects/\(projectID)/memories", config: config, body: body, as: ProjectMemoryRespDTO.self).memory
    }

    static func updateProjectMemory(
        projectID: String,
        memoryID: String,
        content: String? = nil,
        pinned: Bool? = nil,
        config: APIConfig
    ) async throws -> ProjectMemoryItem {
        var payload: [String: Any] = [:]
        if let content { payload["content"] = content }
        if let pinned { payload["pinned"] = pinned }
        let body = try JSONSerialization.data(withJSONObject: payload)
        return try await call("PATCH", "/projects/\(projectID)/memories/\(memoryID)", config: config, body: body, as: ProjectMemoryRespDTO.self).memory
    }

    static func deleteProjectMemory(projectID: String, memoryID: String, config: APIConfig) async throws {
        _ = try await call("DELETE", "/projects/\(projectID)/memories/\(memoryID)", config: config, as: OK.self)
    }

    static func clearProjectMemories(projectID: String, config: APIConfig) async throws {
        _ = try await call("POST", "/projects/\(projectID)/memories/clear", config: config, body: Data("{}".utf8), as: OK.self)
    }
}

struct RecallRunResponse: Decodable {
    let ok: Bool
    let convID: String?
    let runID: String?
    let userMsgID: String?
    let asstMsgID: String?
    let text: String?

    enum CodingKeys: String, CodingKey {
        case ok, text
        case convID = "conv_id"
        case runID = "run_id"
        case userMsgID = "user_msg_id"
        case asstMsgID = "asst_msg_id"
    }
}

struct SendNowRunResponse: Decodable {
    let ok: Bool
    let mode: String?
    let convID: String?
    let runID: String?
    let targetRunID: String?
    let removedAsstMsgID: String?
    let movedUserMsgID: String?

    enum CodingKeys: String, CodingKey {
        case ok, mode
        case convID = "conv_id"
        case runID = "run_id"
        case targetRunID = "target_run_id"
        case removedAsstMsgID = "removed_asst_msg_id"
        case movedUserMsgID = "moved_user_msg_id"
    }
}

struct SearchHitItem: Identifiable, Decodable, Equatable {
    var id: String { messageID }
    let messageID: String
    let ord: Int
    let role: String
    let snippet: String
    let createdAt: Double

    enum CodingKeys: String, CodingKey {
        case ord, role, snippet
        case messageID = "message_id"
        case createdAt = "created_at"
    }

    var roleLabel: String {
        switch role {
        case "user": return "我"
        case "assistant": return "AI"
        default: return "记录"
        }
    }
}

struct ConversationSearchResult: Identifiable, Decodable, Equatable {
    var id: String { convID }
    let convID: String
    let title: String
    let updatedAt: Double
    let pinned: Bool
    let titleHit: Bool
    let hits: [SearchHitItem]

    enum CodingKeys: String, CodingKey {
        case title, pinned, hits
        case convID = "conv_id"
        case updatedAt = "updated_at"
        case titleHit = "title_hit"
    }

    var updatedDate: Date { Date(timeIntervalSince1970: updatedAt) }
}

private struct SearchRespDTO: Decodable {
    let data: [ConversationSearchResult]
}

struct WorkspaceFileItem: Identifiable, Decodable, Equatable {
    var id: String { path }
    let path: String
    let name: String
    let folder: String
    let size: Int64
    let mime: String
    let kind: String
    let modifiedAt: Double

    enum CodingKeys: String, CodingKey {
        case path, name, folder, size, mime, kind
        case modifiedAt = "modified_at"
    }

    var modifiedDate: Date { Date(timeIntervalSince1970: modifiedAt) }

    var folderLabel: String {
        switch folder {
        case "outbox": return "输出产物"
        case "scratch": return "工作区文件"
        case "inbox": return "上传文件"
        default: return folder
        }
    }

    var formattedSize: String {
        ByteCountFormatter.string(fromByteCount: size, countStyle: .file)
    }

    var iconName: String {
        switch kind {
        case "image", "svg": return "photo"
        case "html": return "globe"
        case "pdf": return "doc.richtext"
        case "audio": return "waveform"
        case "video": return "film"
        default:
            let ext = (name as NSString).pathExtension.lowercased()
            if ["py", "swift", "js", "ts", "json", "sh", "sql", "yaml", "yml"].contains(ext) {
                return "chevron.left.forwardslash.chevron.right"
            }
            if ["csv", "xlsx", "xls"].contains(ext) {
                return "tablecells"
            }
            return "doc"
        }
    }
}

private struct WorkspaceFilesRespDTO: Decodable {
    let data: [WorkspaceFileItem]
}

struct ScheduleRunItem: Identifiable, Decodable, Equatable {
    let id: String
    let scheduleID: String
    let convID: String
    let convTitle: String
    let runID: String
    let triggerType: String
    let status: String
    let error: String
    let createdAt: Double?
    let finishedAt: Double?

    enum CodingKeys: String, CodingKey {
        case id, status, error
        case scheduleID = "schedule_id"
        case convID = "conv_id"
        case convTitle = "conv_title"
        case runID = "run_id"
        case triggerType = "trigger_type"
        case createdAt = "created_at"
        case finishedAt = "finished_at"
    }

    var triggerLabel: String { triggerType == "manual" ? "手动" : "自动" }

    var statusLabel: String {
        switch status {
        case "done": return "已完成"
        case "running": return "运行中"
        case "queued": return "排队中"
        case "error", "failed": return "出错"
        case "stopped": return "已停止"
        default: return status.isEmpty ? "已触发" : status
        }
    }
}

private struct ScheduleRunsRespDTO: Decodable {
    let data: [ScheduleRunItem]
}
