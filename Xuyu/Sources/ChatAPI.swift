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
    let pinned: Bool?
    let project_id: String?
    let preview: String?

    enum CodingKeys: String, CodingKey {
        case id, title, model, updated_at, running, pinned, project_id, preview
    }

    init(from decoder: Decoder) throws {
        let c = try decoder.container(keyedBy: CodingKeys.self)
        id = try c.decode(String.self, forKey: .id)
        title = try? c.decodeIfPresent(String.self, forKey: .title)
        model = try? c.decodeIfPresent(String.self, forKey: .model)
        updated_at = try? c.decodeIfPresent(Double.self, forKey: .updated_at)
        running = Self.decodeFlexBool(c, forKey: .running)
        pinned = Self.decodeFlexBool(c, forKey: .pinned)
        project_id = try? c.decodeIfPresent(String.self, forKey: .project_id)
        preview = try? c.decodeIfPresent(String.self, forKey: .preview)
    }

    private static func decodeFlexBool(_ c: KeyedDecodingContainer<CodingKeys>, forKey key: CodingKeys) -> Bool? {
        if let b = try? c.decodeIfPresent(Bool.self, forKey: key) { return b }
        if let i = try? c.decodeIfPresent(Int.self, forKey: key) { return i != 0 }
        return nil
    }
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
    let project_id: String?
    let voice_mode: Bool?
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

private struct RenameBody: Encodable {
    let title: String?
    let pinned: Bool?
    let project_id: String?
}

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

extension Conversation {
    fileprivate mutating func apply(_ d: ConversationDTO) {
        if let t = d.title, !t.isEmpty { title = t }
        if let m = d.model { model = m }
        if let u = d.updated_at { updatedAt = Date(timeIntervalSince1970: u) }
        if let r = d.running { running = r }
        if let pin = d.pinned { pinned = pin }
        if let pid = d.project_id { projectID = pid.isEmpty ? nil : pid }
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
    static func url(_ path: String, config: APIConfig) throws -> URL {
        guard var root = config.v1Root else { throw APIError.notConfigured }
        if root.hasSuffix("/v1") { root.removeLast(3) }
        let suffix = path.hasPrefix("/v2/") ? path : ("/v2" + path)
        guard let u = URL(string: root + suffix) else { throw APIError.notConfigured }
        return u
    }

    static func request(_ method: String, _ path: String, config: APIConfig, body: Data? = nil) throws -> URLRequest {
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

    static func call<T: Decodable>(_ method: String, _ path: String, config: APIConfig,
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

    static func publicCall<T: Decodable>(_ method: String, _ path: String, config: APIConfig,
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

    struct OK: Decodable {}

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

    static func changePassword(oldPassword: String, newPassword: String, rotateToken: Bool, config: APIConfig) async throws -> (token: String, user: UserProfile) {
        let body = try JSONEncoder().encode(ChangePasswordBody(old_password: oldPassword, new_password: newPassword, rotate_token: rotateToken))
        let res = try await call("POST", "/auth/password", config: config, body: body, as: AuthResponseDTO.self)
        return (res.token, res.user)
    }

    static func listConversations(config: APIConfig) async throws -> [Conversation] {
        try await call("GET", "/conversations", config: config, as: ListDTO.self).data.map { Conversation($0) }
    }

    static func listConversationsIfModified(
        etag: String?,
        config: APIConfig
    ) async throws -> (conversations: [Conversation]?, etag: String?) {
        var req = try request("GET", "/conversations", config: config)
        req.timeoutInterval = 20
        req.cachePolicy = .reloadIgnoringLocalCacheData
        if let etag, !etag.isEmpty {
            req.setValue(etag, forHTTPHeaderField: "If-None-Match")
        }
        let (data, response) = try await ChatAPI.session.data(for: req)
        guard let http = response as? HTTPURLResponse else { throw APIError.badResponse }
        if http.statusCode == 304 {
            return (nil, http.value(forHTTPHeaderField: "ETag") ?? etag)
        }
        guard (200..<300).contains(http.statusCode) else {
            throw APIError.http(http.statusCode, String(decoding: data, as: UTF8.self))
        }
        let nextEtag = http.value(forHTTPHeaderField: "ETag")
        guard let dto = try? JSONDecoder().decode(ListDTO.self, from: data) else {
            throw APIError.badResponse
        }
        return (dto.data.map { Conversation($0) }, nextEtag)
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
                     parentConversationID: String? = nil, projectID: String? = nil,
                     voiceMode: Bool = false, config: APIConfig)
        async throws -> (conversation: Conversation, user: ChatMessage, assistant: ChatMessage) {
        let device = await currentClientDevice()
        let parentID = (ephemeral && parentConversationID?.isEmpty == false) ? parentConversationID : nil
        let cleanPID = (projectID?.isEmpty == false) ? projectID : nil
        let body = try JSONEncoder().encode(SendBody(
            text: text,
            model: config.model.trimmingCharacters(in: .whitespaces),
            system: config.systemPrompt.trimmingCharacters(in: .whitespacesAndNewlines),
            attachments: attachments,
            effort: config.effort,
            referenced_artifacts: referencedArtifactIDs.isEmpty ? nil : referencedArtifactIDs,
            client_device: device,
            ephemeral: ephemeral ? true : nil,
            parent_conv_id: parentID,
            project_id: cleanPID,
            voice_mode: voiceMode ? true : nil))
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
        let body = try JSONEncoder().encode(RenameBody(title: title, pinned: nil, project_id: nil))
        _ = try await call("PATCH", "/conversations/\(id)", config: config, body: body, as: OK.self)
    }

    static func setPinned(_ id: String, pinned: Bool, config: APIConfig) async throws {
        let body = try JSONEncoder().encode(RenameBody(title: nil, pinned: pinned, project_id: nil))
        _ = try await call("PATCH", "/conversations/\(id)", config: config, body: body, as: OK.self)
    }

    static func setProject(_ id: String, projectID: String?, config: APIConfig) async throws {
        let body = try JSONEncoder().encode(RenameBody(title: nil, pinned: nil, project_id: projectID ?? ""))
        _ = try await call("PATCH", "/conversations/\(id)", config: config, body: body, as: OK.self)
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

    private final class UploadProgressDelegate: NSObject, URLSessionTaskDelegate, @unchecked Sendable {
        let onProgress: @Sendable (Int64, Int64) -> Void
        init(onProgress: @escaping @Sendable (Int64, Int64) -> Void) {
            self.onProgress = onProgress
        }
        func urlSession(
            _ session: URLSession,
            task: URLSessionTask,
            didSendBodyData bytesSent: Int64,
            totalBytesSent: Int64,
            totalBytesExpectedToSend: Int64
        ) {
            onProgress(totalBytesSent, totalBytesExpectedToSend)
        }
    }

    static func uploadFile(
        data: Data,
        filename: String,
        mime: String,
        conversationID: String?,
        config: APIConfig,
        onProgress: (@Sendable (Int64, Int64) -> Void)? = nil
    ) async throws -> FileAttachment {
        guard config.hasAccessCode else { throw APIError.notConfigured }
        var req = URLRequest(url: try url("/files", config: config))
        req.httpMethod = "POST"
        req.timeoutInterval = 600
        req.setValue(mime, forHTTPHeaderField: "Content-Type")
        let encodedName = filename.addingPercentEncoding(withAllowedCharacters: .urlPathAllowed) ?? "file"
        req.setValue(encodedName, forHTTPHeaderField: "X-Filename")
        if let cid = conversationID, !cid.isEmpty {
            req.setValue(cid, forHTTPHeaderField: "X-Conv-Id")
        }
        req.setValue("Bearer \(config.apiKey.trimmingCharacters(in: .whitespacesAndNewlines))",
                     forHTTPHeaderField: "Authorization")
        let respData: Data
        let response: URLResponse
        if let onProgress {
            let delegate = UploadProgressDelegate(onProgress: onProgress)
            (respData, response) = try await ChatAPI.session.upload(for: req, from: data, delegate: delegate)
        } else {
            (respData, response) = try await ChatAPI.session.upload(for: req, from: data)
        }
        guard let http = response as? HTTPURLResponse else { throw APIError.badResponse }
        guard (200..<300).contains(http.statusCode) else {
            throw APIError.http(http.statusCode, String(decoding: respData, as: UTF8.self))
        }
        guard let dto = try? JSONDecoder().decode(UploadDTO.self, from: respData) else {
            throw APIError.badResponse
        }
        return dto.file
    }

    static func cachedFileURL(_ file: FileAttachment, config: APIConfig) -> URL? {
        guard config.hasAccessCode else { return nil }
        return FileDownloadManager.cachedURL(.attachment(file, config: config))
    }

    static func downloadFile(_ file: FileAttachment, config: APIConfig) async throws -> URL {
        try await FileDownloadManager.shared.download(.attachment(file, config: config), config: config)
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

