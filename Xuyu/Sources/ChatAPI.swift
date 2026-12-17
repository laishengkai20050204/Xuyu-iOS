import Foundation

enum StreamDelta {
    case content(String)
    case reasoning(String)
}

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

private struct StreamChunk: Decodable {
    struct Choice: Decodable {
        struct Delta: Decodable {
            let content: String?
            let reasoning_content: String?
            let reasoning: String?
        }
        let delta: Delta?
    }
    let choices: [Choice]?
    let error: ErrorEnvelope.Inner?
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

    private static func payload(_ messages: [ChatMessage], config: APIConfig) -> [RequestMessage] {
        var out: [RequestMessage] = []
        let system = config.systemPrompt.trimmingCharacters(in: .whitespacesAndNewlines)
        if !system.isEmpty { out.append(RequestMessage(role: "system", content: system)) }
        out += messages.map { RequestMessage(role: $0.role.rawValue, content: $0.content) }
        return out
    }

    /// 流式请求 /v1/chat/completions，逐段返回新增的文字。
    static func stream(messages: [ChatMessage], config: APIConfig) -> AsyncThrowingStream<StreamDelta, Error> {
        if Demo.isOn { return Demo.stream() }
        return AsyncThrowingStream { continuation in
            let task = Task {
                do {
                    guard config.isComplete, let url = config.chatURL else { throw APIError.notConfigured }
                    var req = request(url: url, config: config)
                    req.httpMethod = "POST"
                    req.setValue("text/event-stream", forHTTPHeaderField: "Accept")
                    req.httpBody = try JSONEncoder().encode(ChatRequest(
                        model: config.model.trimmingCharacters(in: .whitespaces),
                        messages: payload(messages, config: config),
                        stream: true,
                        temperature: config.temperature,
                        max_tokens: nil))

                    let (bytes, response) = try await session.bytes(for: req)
                    guard let http = response as? HTTPURLResponse else { throw APIError.badResponse }

                    if !(200..<300).contains(http.statusCode) {
                        var data = Data()
                        for try await b in bytes {
                            data.append(b)
                            if data.count > 8000 { break }
                        }
                        throw APIError.http(http.statusCode, String(decoding: data, as: UTF8.self))
                    }

                    var gotAnything = false
                    var plainBody = ""
                    for try await line in bytes.lines {
                        try Task.checkCancellation()
                        guard line.hasPrefix("data:") else {
                            plainBody += line
                            continue
                        }
                        let body = line.dropFirst(5).trimmingCharacters(in: .whitespaces)
                        if body == "[DONE]" { break }
                        guard let data = body.data(using: .utf8),
                              let chunk = try? JSONDecoder().decode(StreamChunk.self, from: data) else { continue }
                        if let err = chunk.error?.message { throw APIError.server(err) }
                        guard let delta = chunk.choices?.first?.delta else { continue }
                        if let r = delta.reasoning_content ?? delta.reasoning, !r.isEmpty {
                            continuation.yield(.reasoning(r))
                        }
                        if let text = delta.content, !text.isEmpty {
                            gotAnything = true
                            continuation.yield(.content(text))
                        }
                    }

                    // 有的网关不按流式返回，直接给一个 JSON。
                    if !gotAnything, !plainBody.isEmpty {
                        if let msg = APIError.extractMessage(plainBody) { throw APIError.server(msg) }
                        if let data = plainBody.data(using: .utf8),
                           let full = try? JSONDecoder().decode(FullResponse.self, from: data),
                           let text = full.choices?.first?.message?.content {
                            continuation.yield(.content(text))
                        }
                    }
                    continuation.finish()
                } catch {
                    continuation.finish(throwing: error)
                }
            }
            continuation.onTermination = { _ in task.cancel() }
        }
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
