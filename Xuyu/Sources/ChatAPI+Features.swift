import Foundation

// MARK: - 长期记忆、语音转写、全文检索、工作区文件、定时记录、用量与项目接口

extension BackendAPI {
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

    // MARK: - 按需技能库（Skills）管理

    private struct SkillListRespDTO: Decodable {
        let data: [SkillItem]
    }

    private struct SkillDetailRespDTO: Decodable {
        let skill: SkillDetailItem
    }

    private struct SkillSaveRespDTO: Decodable {
        let ok: Bool
        let message: String?
        let skill: SkillItem?
    }

    static func listSkills(config: APIConfig) async throws -> [SkillItem] {
        try await call("GET", "/skills", config: config, as: SkillListRespDTO.self).data
    }

    static func getSkill(name: String, config: APIConfig) async throws -> SkillDetailItem {
        let enc = name.addingPercentEncoding(withAllowedCharacters: .urlPathAllowed) ?? name
        return try await call("GET", "/skills/\(enc)", config: config, as: SkillDetailRespDTO.self).skill
    }

    static func toggleSkill(name: String, enabled: Bool, config: APIConfig) async throws -> SkillDetailItem {
        let enc = name.addingPercentEncoding(withAllowedCharacters: .urlPathAllowed) ?? name
        let body = try JSONSerialization.data(withJSONObject: ["enabled": enabled])
        return try await call("PATCH", "/skills/\(enc)", config: config, body: body, as: SkillDetailRespDTO.self).skill
    }

    static func saveSkill(
        name: String,
        description: String,
        content: String,
        aliases: String = "",
        requiresFull: Bool = false,
        enabled: Bool = true,
        config: APIConfig
    ) async throws -> SkillItem? {
        let payload: [String: Any] = [
            "name": name,
            "description": description,
            "content": content,
            "aliases": aliases,
            "requires_full": requiresFull,
            "enabled": enabled,
        ]
        let body = try JSONSerialization.data(withJSONObject: payload)
        return try await call("POST", "/skills", config: config, body: body, as: SkillSaveRespDTO.self).skill
    }

    static func deleteSkill(name: String, config: APIConfig) async throws {
        let enc = name.addingPercentEncoding(withAllowedCharacters: .urlPathAllowed) ?? name
        _ = try await call("DELETE", "/skills/\(enc)", config: config, as: OK.self)
    }

    // MARK: - 活文档一键导出（Word / PDF / Markdown）

    static func exportArtifactDoc(
        artifactID: String,
        title: String,
        format: String,
        config: APIConfig
    ) async throws -> URL {
        guard config.hasAccessCode else { throw APIError.notConfigured }
        let cleanFmt = format.trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
        let ext = cleanFmt == "pdf" ? "pdf" : (cleanFmt == "md" ? "md" : "docx")
        let dir = FileManager.default.temporaryDirectory
            .appendingPathComponent("xuyu-doc-exports/\(artifactID)", isDirectory: true)
        let badChars = CharacterSet(charactersIn: "\\/:*?\"<>|\r\n")
        let safeStem = title
            .components(separatedBy: badChars)
            .joined(separator: "_")
            .trimmingCharacters(in: .whitespacesAndNewlines)
        let finalName = (safeStem.isEmpty ? "xuyu_doc" : String(safeStem.prefix(48))) + ".\(ext)"
        let dest = dir.appendingPathComponent(finalName)

        var req = URLRequest(url: try url("/artifacts/\(artifactID)/export?format=\(ext)", config: config))
        req.httpMethod = "GET"
        req.timeoutInterval = 120
        req.setValue("Bearer \(config.apiKey.trimmingCharacters(in: .whitespacesAndNewlines))", forHTTPHeaderField: "Authorization")
        let (tempURL, response) = try await ChatAPI.session.download(for: req)
        guard let http = response as? HTTPURLResponse else { throw APIError.badResponse }
        guard (200..<300).contains(http.statusCode) else {
            let msg = (try? String(contentsOf: tempURL, encoding: .utf8)) ?? "导出失败（HTTP \(http.statusCode)）"
            throw APIError.http(http.statusCode, msg)
        }
        try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        if FileManager.default.fileExists(atPath: dest.path) {
            try? FileManager.default.removeItem(at: dest)
        }
        try FileManager.default.moveItem(at: tempURL, to: dest)
        return dest
    }
}

// MARK: - 按需技能库数据模型

struct SkillItem: Identifiable, Codable, Equatable {
    var id: String { name }
    var name: String
    var description: String
    var aliases: [String]
    var source: String          // builtin / global / user
    var requiresFull: Bool
    var enabled: Bool
    var editable: Bool
    var resources: [String]

    enum CodingKeys: String, CodingKey {
        case name, description, aliases, source, enabled, editable, resources
        case requiresFull = "requires_full"
    }

    init(from decoder: Decoder) throws {
        let c = try decoder.container(keyedBy: CodingKeys.self)
        name = (try? c.decode(String.self, forKey: .name)) ?? ""
        description = (try? c.decodeIfPresent(String.self, forKey: .description)) ?? ""
        aliases = (try? c.decodeIfPresent([String].self, forKey: .aliases)) ?? []
        source = (try? c.decodeIfPresent(String.self, forKey: .source)) ?? "builtin"
        requiresFull = (try? c.decodeIfPresent(Bool.self, forKey: .requiresFull)) ?? false
        enabled = (try? c.decodeIfPresent(Bool.self, forKey: .enabled)) ?? true
        editable = (try? c.decodeIfPresent(Bool.self, forKey: .editable)) ?? (source == "user")
        resources = (try? c.decodeIfPresent([String].self, forKey: .resources)) ?? []
    }

    var sourceLabel: String {
        switch source {
        case "user": return "自定义"
        case "global": return "全局"
        default: return "内置"
        }
    }

    var iconName: String {
        switch name {
        case "docx": return "doc.text"
        case "xlsx": return "tablecells"
        case "pptx": return "rectangle.on.rectangle"
        case "pdf": return "doc.richtext"
        case "live-doc": return "doc.badge.gearshape"
        case "research-report": return "chart.xyaxis.line"
        default: return source == "user" ? "sparkles" : "book.pages"
        }
    }
}

struct SkillDetailItem: Identifiable, Codable, Equatable {
    var id: String { name }
    var name: String
    var description: String
    var aliases: [String]
    var source: String
    var requiresFull: Bool
    var enabled: Bool
    var editable: Bool
    var resources: [String]
    var content: String

    enum CodingKeys: String, CodingKey {
        case name, description, aliases, source, enabled, editable, resources, content
        case requiresFull = "requires_full"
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
