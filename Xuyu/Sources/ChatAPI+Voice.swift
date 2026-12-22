import Foundation

// MARK: - 实时语音陪伴数据模型与接口

struct VoiceOption: Identifiable, Codable, Equatable {
    let id: String
    let name: String
    let subtitle: String
    let gender: String
    let isDefault: Bool

    enum CodingKeys: String, CodingKey {
        case id, name, subtitle, gender
        case isDefault = "default"
    }

    init(id: String, name: String, subtitle: String, gender: String, isDefault: Bool = false) {
        self.id = id
        self.name = name
        self.subtitle = subtitle
        self.gender = gender
        self.isDefault = isDefault
    }

    init(from decoder: Decoder) throws {
        let c = try decoder.container(keyedBy: CodingKeys.self)
        id = (try? c.decode(String.self, forKey: .id)) ?? "zh-CN-XiaoxiaoNeural"
        name = (try? c.decode(String.self, forKey: .name)) ?? id
        subtitle = (try? c.decode(String.self, forKey: .subtitle)) ?? ""
        gender = (try? c.decode(String.self, forKey: .gender)) ?? "female"
        isDefault = (try? c.decodeIfPresent(Bool.self, forKey: .isDefault)) ?? false
    }

    static let defaults: [VoiceOption] = [
        VoiceOption(id: "zh-CN-XiaoxiaoNeural", name: "晓晓", subtitle: "温暖自然 · 女声", gender: "female", isDefault: true),
        VoiceOption(id: "zh-CN-YunxiNeural", name: "云希", subtitle: "清朗温暖 · 男声", gender: "male"),
        VoiceOption(id: "zh-CN-XiaoyiNeural", name: "晓伊", subtitle: "轻快灵动 · 女声", gender: "female"),
        VoiceOption(id: "zh-CN-YunjianNeural", name: "云健", subtitle: "沉稳低沉 · 男声", gender: "male"),
        VoiceOption(id: "zh-CN-liaoning-XiaobeiNeural", name: "晓北", subtitle: "松弛口语 · 女声", gender: "female"),
    ]
}

struct VoicePersonaOption: Identifiable, Codable, Equatable {
    let id: String
    let name: String
    let subtitle: String
    let isDefault: Bool

    enum CodingKeys: String, CodingKey {
        case id, name, subtitle
        case isDefault = "default"
    }

    init(id: String, name: String, subtitle: String, isDefault: Bool = false) {
        self.id = id
        self.name = name
        self.subtitle = subtitle
        self.isDefault = isDefault
    }

    init(from decoder: Decoder) throws {
        let c = try decoder.container(keyedBy: CodingKeys.self)
        id = (try? c.decode(String.self, forKey: .id)) ?? "warm"
        name = (try? c.decode(String.self, forKey: .name)) ?? id
        subtitle = (try? c.decode(String.self, forKey: .subtitle)) ?? ""
        isDefault = (try? c.decodeIfPresent(Bool.self, forKey: .isDefault)) ?? false
    }

    static let defaults: [VoicePersonaOption] = [
        VoicePersonaOption(id: "warm", name: "温暖陪伴", subtitle: "柔和共情，像懂你的老朋友", isDefault: true),
        VoicePersonaOption(id: "candid", name: "理性搭档", subtitle: "清爽坦诚，一起理清思路"),
        VoicePersonaOption(id: "casual", name: "松弛闲聊", subtitle: "轻松幽默，自然有生活气"),
    ]
}

private struct VoiceVoicesRespDTO: Decodable {
    let voices: [VoiceOption]
    let personas: [VoicePersonaOption]
}

private struct VoiceTurnBody: Encodable {
    let conv_id: String
    let text: String
    let voice: String
    let persona: String
}

struct VoiceTurnResponse: Decodable {
    let convID: String
    let userMessageID: String
    let assistantMessageID: String
    let reply: String
    let sentences: [String]
    let firstAudioB64: String
    let audioMime: String
    let firstAudioCoversAll: Bool
    let voice: String
    let persona: String
    let model: String
    let latencyMs: Int

    enum CodingKeys: String, CodingKey {
        case reply, sentences, voice, persona, model
        case convID = "conv_id"
        case userMessageID = "user_message_id"
        case assistantMessageID = "assistant_message_id"
        case firstAudioB64 = "first_audio_b64"
        case audioMime = "audio_mime"
        case firstAudioCoversAll = "first_audio_covers_all"
        case latencyMs = "latency_ms"
    }
}

private struct VoiceTTSBody: Encodable {
    let text: String
    let voice: String
}

extension BackendAPI {
    static func voiceVoices(config: APIConfig) async throws -> (voices: [VoiceOption], personas: [VoicePersonaOption]) {
        let res = try await call("GET", "/voice/voices", config: config, as: VoiceVoicesRespDTO.self)
        return (
            res.voices.isEmpty ? VoiceOption.defaults : res.voices,
            res.personas.isEmpty ? VoicePersonaOption.defaults : res.personas
        )
    }

    static func voiceTurn(
        convID: String?,
        text: String,
        voice: String,
        persona: String,
        config: APIConfig
    ) async throws -> VoiceTurnResponse {
        let body = try JSONEncoder().encode(VoiceTurnBody(
            conv_id: convID ?? "",
            text: text,
            voice: voice,
            persona: persona
        ))
        var req = try request("POST", "/voice/turn", config: config, body: body)
        req.timeoutInterval = 35
        let (data, response) = try await ChatAPI.session.data(for: req)
        guard let http = response as? HTTPURLResponse else { throw APIError.badResponse }
        guard (200..<300).contains(http.statusCode) else {
            throw APIError.http(http.statusCode, String(decoding: data, as: UTF8.self))
        }
        do {
            return try JSONDecoder().decode(VoiceTurnResponse.self, from: data)
        } catch {
            throw APIError.badResponse
        }
    }

    static func voiceTTS(text: String, voice: String, config: APIConfig) async throws -> Data {
        let body = try JSONEncoder().encode(VoiceTTSBody(text: text, voice: voice))
        var req = try request("POST", "/voice/tts", config: config, body: body)
        req.timeoutInterval = 20
        let (data, response) = try await ChatAPI.session.data(for: req)
        guard let http = response as? HTTPURLResponse else { throw APIError.badResponse }
        guard (200..<300).contains(http.statusCode) else {
            throw APIError.http(http.statusCode, String(decoding: data, as: UTF8.self))
        }
        guard !data.isEmpty else { throw APIError.empty }
        return data
    }
}
