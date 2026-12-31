import Foundation

struct VoiceOption: Identifiable, Codable, Sendable, Equatable {
    let id: String
    let name: String
    let description: String

    static let defaults: [VoiceOption] = [
        VoiceOption(id: "longxiaoxia_v3", name: "晓夏", description: "温润亲切 · 女声"),
        VoiceOption(id: "longanwen_v3", name: "安温", description: "自然对话 · 女声"),
        VoiceOption(id: "longxiaochun_v3", name: "晓淳", description: "知性柔和 · 女声"),
        VoiceOption(id: "longyue_v3", name: "龙悦", description: "轻快自然 · 女声"),
        VoiceOption(id: "longwan_v3", name: "龙婉", description: "温柔舒缓 · 女声"),
        VoiceOption(id: "longanhuan", name: "安欢", description: "欢快口语 · 女声"),
        VoiceOption(id: "longshu_v3", name: "龙书", description: "沉稳清晰 · 男声"),
        VoiceOption(id: "longcheng_v3", name: "龙诚", description: "醇厚磁性 · 男声"),
        VoiceOption(id: "longanyang", name: "安阳", description: "阳光自然 · 男声"),
    ]
}

struct VoicesResponse: Decodable, Sendable {
    let enabled: Bool
    let model: String
    let default_voice: String
    let voices: [VoiceOption]
}

struct MediaTrackDTO: Codable, Sendable, Equatable, Identifiable {
    let id: String
    let title: String
    let artist: String
    let duration: Int
    let cover_url: String
    let source: String
    let mime: String
    let stream_path: String
}

struct MediaCommandDTO: Decodable, Sendable, Equatable {
    let seq: Int
    let action: String
    let track: MediaTrackDTO?
    let volume: Double?
    let position: Double?
}

struct MediaCommandsResponse: Decodable, Sendable {
    let seq: Int
    let commands: [MediaCommandDTO]
}

struct MediaStateBody: Encodable, Sendable {
    let playing: Bool
    let title: String
    let artist: String
    let track_id: String
    let position: Double
    let duration: Double
    let volume: Double
    let device: String
}

private struct MediaStateResp: Decodable {
    let ok: Bool?
}

enum VoiceStreamEvent: Sendable {
    case meta(sampleRate: Int, voice: String, ttsEnabled: Bool)
    case progress(label: String, stepCount: Int)
    case text(delta: String, full: String)
    case audio(seq: Int, sampleRate: Int, pcmData: Data)
    case media([MediaCommandDTO])
    case done(status: String, content: String, error: String?)
    case error(String)
}

extension BackendAPI {
    static func listVoices(config: APIConfig) async throws -> VoicesResponse {
        try await call("GET", "/audio/voices", config: config, as: VoicesResponse.self)
    }

    static func pollMediaCommands(after seq: Int, config: APIConfig) async throws -> MediaCommandsResponse {
        try await call("GET", "/media/commands?after=\(max(0, seq))", config: config, as: MediaCommandsResponse.self)
    }

    static func reportMediaState(_ body: MediaStateBody, config: APIConfig) async {
        guard config.hasAccessCode, let data = try? JSONEncoder().encode(body) else { return }
        _ = try? await call("POST", "/media/state", config: config, body: data, as: MediaStateResp.self)
    }

    static func streamRunVoice(
        runID: String,
        voice: String,
        rate: Double = 1.0,
        config: APIConfig
    ) -> AsyncThrowingStream<VoiceStreamEvent, Error> {
        AsyncThrowingStream { continuation in
            let task = Task {
                do {
                    guard config.hasAccessCode else { throw APIError.notConfigured }
                    guard var comps = URLComponents(url: try url("/runs/\(runID)/voice-stream", config: config), resolvingAgainstBaseURL: false) else {
                        throw APIError.notConfigured
                    }
                    var items: [URLQueryItem] = [
                        URLQueryItem(name: "rate", value: String(format: "%.2f", rate))
                    ]
                    let cleanVoice = voice.trimmingCharacters(in: .whitespacesAndNewlines)
                    if !cleanVoice.isEmpty {
                        items.append(URLQueryItem(name: "voice", value: cleanVoice))
                    }
                    comps.queryItems = items
                    guard let streamURL = comps.url else { throw APIError.notConfigured }

                    var req = URLRequest(url: streamURL)
                    req.httpMethod = "GET"
                    req.timeoutInterval = 300
                    req.cachePolicy = .reloadIgnoringLocalCacheData
                    req.setValue("text/event-stream", forHTTPHeaderField: "Accept")
                    req.setValue(
                        "Bearer \(config.apiKey.trimmingCharacters(in: .whitespacesAndNewlines))",
                        forHTTPHeaderField: "Authorization"
                    )

                    let (bytes, response) = try await ChatAPI.session.bytes(for: req)
                    guard let http = response as? HTTPURLResponse else {
                        throw APIError.badResponse
                    }
                    guard (200..<300).contains(http.statusCode) else {
                        var errBytes = Data()
                        for try await b in bytes {
                            errBytes.append(b)
                            if errBytes.count >= 4096 { break }
                        }
                        throw APIError.http(http.statusCode, String(decoding: errBytes, as: UTF8.self))
                    }

                    var currentEvent = ""
                    for try await rawLine in bytes.lines {
                        if Task.isCancelled { break }
                        let line = rawLine.trimmingCharacters(in: CharacterSet(charactersIn: "\r"))
                        if line.isEmpty || line.hasPrefix(":") { continue }
                        if line.hasPrefix("event:") {
                            currentEvent = String(line.dropFirst(6)).trimmingCharacters(in: .whitespaces)
                        } else if line.hasPrefix("data:") {
                            let dataStr = String(line.dropFirst(5)).trimmingCharacters(in: .whitespaces)
                            let evName = currentEvent
                            currentEvent = ""
                            guard let data = dataStr.data(using: .utf8),
                                  let obj = (try? JSONSerialization.jsonObject(with: data)) as? [String: Any] else {
                                continue
                            }
                            switch evName {
                            case "meta":
                                let sr = (obj["sample_rate"] as? Int) ?? 24000
                                let v = (obj["voice"] as? String) ?? ""
                                let enabled = (obj["tts_enabled"] as? Bool) ?? true
                                continuation.yield(.meta(sampleRate: sr, voice: v, ttsEnabled: enabled))
                            case "progress":
                                let label = (obj["label"] as? String) ?? ""
                                let count = (obj["step_count"] as? Int) ?? 0
                                continuation.yield(.progress(label: label, stepCount: count))
                            case "text":
                                let delta = (obj["delta"] as? String) ?? ""
                                let full = (obj["full"] as? String) ?? ""
                                continuation.yield(.text(delta: delta, full: full))
                            case "audio":
                                let seq = (obj["seq"] as? Int) ?? 0
                                let sr = (obj["sample_rate"] as? Int) ?? 24000
                                if let b64 = obj["b64"] as? String,
                                   let raw = Data(base64Encoded: b64),
                                   raw.count >= 2 {
                                    let usable = raw.count - (raw.count % 2)
                                    let aligned = usable == raw.count ? raw : raw.prefix(usable)
                                    continuation.yield(.audio(seq: seq, sampleRate: sr, pcmData: Data(aligned)))
                                }
                            case "media":
                                if let cmdsObj = obj["commands"],
                                   let cmdsData = try? JSONSerialization.data(withJSONObject: cmdsObj),
                                   let cmds = try? JSONDecoder().decode([MediaCommandDTO].self, from: cmdsData),
                                   !cmds.isEmpty {
                                    continuation.yield(.media(cmds))
                                }
                            case "done":
                                let status = (obj["status"] as? String) ?? "done"
                                let content = (obj["content"] as? String) ?? ""
                                let err = obj["error"] as? String
                                continuation.yield(.done(status: status, content: content, error: err))
                            case "error":
                                let msg = (obj["message"] as? String) ?? "语音流异常"
                                continuation.yield(.error(msg))
                            default:
                                break
                            }
                        }
                    }
                    continuation.finish()
                } catch is CancellationError {
                    continuation.finish()
                } catch {
                    continuation.finish(throwing: error)
                }
            }
            continuation.onTermination = { _ in
                task.cancel()
            }
        }
    }
}
