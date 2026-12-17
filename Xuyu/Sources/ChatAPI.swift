import Foundation

enum APIError: LocalizedError {
    case notConfigured
    case badResponse
    case http(Int, String)
    case server(String)
    case empty

    var errorDescription: String? {
        switch self {
        case .notConfigured:
            return "还没填访问密码或还没选模型，请先到设置里填写。"
        case .badResponse:
            return "服务器返回了无法识别的内容。"
        case .http(let code, let body):
            let detail = APIError.extractMessage(body) ?? body
            return "请求失败（HTTP \(code)）：\(detail.prefix(300))"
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

private struct RequestMessage: Encodable {
    let role: String
    let content: String
}

private struct ChatRequest: Encodable {
    let model: String
    let messages: [RequestMessage]
    let stream: Bool
    let temperature: Double?
    let max_tokens: Int?
}

private struct FullResponse: Decodable {
    struct Choice: Decodable {
        struct Msg: Decodable { let content: String? }
        let message: Msg?
    }
    let choices: [Choice]?
}

private struct ModelList: Decodable {
    struct Item: Decodable { let id: String }
    let data: [Item]
}

enum ChatAPI {
    static let session: URLSession = {
        let cfg = URLSessionConfiguration.default
        cfg.timeoutIntervalForRequest = 180
        cfg.timeoutIntervalForResource = 900
        return URLSession(configuration: cfg)
    }()

    private static func request(url: URL, config: APIConfig) -> URLRequest {
        var req = URLRequest(url: url)
        req.setValue("application/json", forHTTPHeaderField: "Content-Type")
        let key = config.apiKey.trimmingCharacters(in: .whitespacesAndNewlines)
        if !key.isEmpty {
            req.setValue("Bearer \(key)", forHTTPHeaderField: "Authorization")
        }
        return req
    }

    /// 读取 /v1/models。
    static func fetchModels(config: APIConfig) async throws -> [String] {
        guard let url = config.modelsURL else { throw APIError.notConfigured }
        var req = request(url: url, config: config)
        req.timeoutInterval = 20
        let (data, response) = try await session.data(for: req)
        guard let http = response as? HTTPURLResponse else { throw APIError.badResponse }
        guard (200..<300).contains(http.statusCode) else {
            throw APIError.http(http.statusCode, String(decoding: data, as: UTF8.self))
        }
        return try JSONDecoder().decode(ModelList.self, from: data).data.map(\.id).sorted()
    }

    /// 发一句很短的话，测试能否连通。返回模型的回答。
    static func ping(config: APIConfig) async throws -> String {
        guard config.isComplete, let url = config.chatURL else { throw APIError.notConfigured }
        var req = request(url: url, config: config)
        req.httpMethod = "POST"
        req.timeoutInterval = 60
        req.httpBody = try JSONEncoder().encode(ChatRequest(
            model: config.model.trimmingCharacters(in: .whitespaces),
            messages: [RequestMessage(role: "user", content: "只回复一个字：好")],
            stream: false, temperature: nil, max_tokens: 20))
        let (data, response) = try await session.data(for: req)
        guard let http = response as? HTTPURLResponse else { throw APIError.badResponse }
        let body = String(decoding: data, as: UTF8.self)
        guard (200..<300).contains(http.statusCode) else { throw APIError.http(http.statusCode, body) }
        if let full = try? JSONDecoder().decode(FullResponse.self, from: data),
           let text = full.choices?.first?.message?.content {
            return text
        }
        throw APIError.server(APIError.extractMessage(body) ?? "返回格式无法识别")
    }
}

// MARK: - 絮语后端 /v2：对话存在服务器上，回复在服务器上跑，App 只是看和发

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
    let events: [RunEvent]?

    var message: ChatMessage {
        ChatMessage(id: id,
                    role: ChatMessage.Role(rawValue: role) ?? .assistant,
                    content: content ?? "",
                    status: status ?? "done",
                    model: model,
                    runID: run_id,
                    date: created_at.map { Date(timeIntervalSince1970: $0) } ?? Date(),
                    events: events ?? [])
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

private struct SendBody: Encodable {
    let text: String
    let model: String
    let system: String
}

private struct RenameBody: Encodable { let title: String }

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

enum BackendAPI {
    /// 等回复用的连接：服务器每 14 秒发一次心跳，所以单次读取 60 秒没动静就算断了。
    static let eventSession: URLSession = {
        let cfg = URLSessionConfiguration.default
        cfg.timeoutIntervalForRequest = 60
        cfg.timeoutIntervalForResource = 4 * 3600
        cfg.requestCachePolicy = .reloadIgnoringLocalCacheData
        return URLSession(configuration: cfg)
    }()

    private static func url(_ path: String, config: APIConfig) throws -> URL {
        guard var root = config.v1Root else { throw APIError.notConfigured }
        if root.hasSuffix("/v1") { root.removeLast(3) }
        guard let u = URL(string: root + "/v2" + path) else { throw APIError.notConfigured }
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

    private struct OK: Decodable {}

    static func listConversations(config: APIConfig) async throws -> [Conversation] {
        try await call("GET", "/conversations", config: config, as: ListDTO.self).data.map { Conversation($0) }
    }

    /// 读一个对话的全部消息（含每条回复的过程事件）。
    static func conversation(_ id: String, config: APIConfig) async throws -> Conversation {
        let d = try await call("GET", "/conversations/\(id)", config: config, as: DetailDTO.self)
        var c = Conversation(d.conversation)
        c.messages = d.messages.map(\.message)
        c.running = c.messages.contains { $0.isActive }
        c.loaded = true
        return c
    }

    /// 发一条消息。服务器马上返回，回复在服务器上接着跑。
    static func send(_ text: String, conversationID: String, config: APIConfig)
        async throws -> (conversation: Conversation, user: ChatMessage, assistant: ChatMessage) {
        let body = try JSONEncoder().encode(SendBody(
            text: text,
            model: config.model.trimmingCharacters(in: .whitespaces),
            system: config.systemPrompt.trimmingCharacters(in: .whitespacesAndNewlines)))
        let d = try await call("POST", "/conversations/\(conversationID)/messages", config: config,
                               body: body, as: SendDTO.self)
        return (Conversation(d.conversation), d.user_message.message, d.assistant_message.message)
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

    /// 订阅一条回复的过程事件，从 after 之后开始（断线重连时不会重复）。
    static func events(runID: String, after: Int, config: APIConfig) -> AsyncThrowingStream<RunEvent, Error> {
        AsyncThrowingStream { continuation in
            let task = Task {
                do {
                    var req = try request("GET", "/runs/\(runID)/events?after=\(after)", config: config)
                    req.timeoutInterval = 60
                    req.setValue("text/event-stream", forHTTPHeaderField: "Accept")
                    let (bytes, response) = try await eventSession.bytes(for: req)
                    guard let http = response as? HTTPURLResponse else { throw APIError.badResponse }
                    if !(200..<300).contains(http.statusCode) {
                        var data = Data()
                        for try await b in bytes {
                            data.append(b)
                            if data.count > 4000 { break }
                        }
                        throw APIError.http(http.statusCode, String(decoding: data, as: UTF8.self))
                    }
                    let decoder = JSONDecoder()
                    for try await line in bytes.lines {
                        try Task.checkCancellation()
                        guard line.hasPrefix("data:") else { continue }
                        let body = line.dropFirst(5).trimmingCharacters(in: .whitespaces)
                        guard let data = body.data(using: .utf8),
                              let e = try? decoder.decode(RunEvent.self, from: data) else { continue }
                        continuation.yield(e)
                        if e.type == "end" { break }
                    }
                    continuation.finish()
                } catch {
                    continuation.finish(throwing: error)
                }
            }
            continuation.onTermination = { _ in task.cancel() }
        }
    }
}

// MARK: - 模型列表

/// 后端给的一个可选模型：Claude Agent（Modelflare 上的模型）或者其他智能体。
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
