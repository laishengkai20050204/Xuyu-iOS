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
    let tracks: [MediaTrackDTO]?
    let volume: Double?
    let position: Double?
    let play_mode: String?
    let index: Int?
    let query: String?
}

struct MediaCommandsResponse: Decodable, Sendable {
    let seq: Int
    let commands: [MediaCommandDTO]
}

struct MediaQueueSummaryItem: Encodable, Sendable {
    let id: String
    let title: String
    let artist: String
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
    let play_mode: String
    let queue_index: Int
    let queue: [MediaQueueSummaryItem]
}

private struct MediaStateResp: Decodable {
    let ok: Bool?
}

enum VoiceWSEvent: Sendable {
    case ready(convID: String, ttsEnabled: Bool, streamingASR: Bool, vadEnabled: Bool)
    case vad(speaking: Bool)
    case userPartial(text: String)
    case dictateFinal(text: String)
    case userFinal(turnID: Int, convID: String, runID: String, text: String, merged: Bool)
    case bargeIn(turnID: Int)
    case progress(turnID: Int, label: String, stepCount: Int)
    case assistantText(turnID: Int, delta: String, full: String)
    case audio(turnID: Int, sampleRate: Int, pcmData: Data)
    case media([MediaCommandDTO])
    case assistantDone(turnID: Int, runID: String, convID: String, status: String, content: String, error: String?)
    case error(String)
    case closed(String?)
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
}

/// 全双工实时语音 WebSocket 客户端（统一承载实时通话 mode="call" 与输入框听写 mode="dictate"）。
final class VoiceWSClient: @unchecked Sendable {
    var onEvent: (@Sendable (VoiceWSEvent) -> Void)?

    private let config: APIConfig
    private var session: URLSession?
    private var wsTask: URLSessionWebSocketTask?
    private var receiveTask: Task<Void, Never>?
    private let lock = NSLock()
    private var isClosed = false

    init(config: APIConfig) {
        self.config = config
    }

    func connect() throws {
        guard config.hasAccessCode else { throw APIError.notConfigured }
        let httpURL = try BackendAPI.url("/voice/ws", config: config)
        guard var comps = URLComponents(url: httpURL, resolvingAgainstBaseURL: false) else {
            throw APIError.notConfigured
        }
        comps.scheme = (comps.scheme?.lowercased() == "https") ? "wss" : "ws"
        guard let wsURL = comps.url else { throw APIError.notConfigured }

        var req = URLRequest(url: wsURL)
        req.timeoutInterval = 30
        req.setValue(
            "Bearer \(config.apiKey.trimmingCharacters(in: .whitespacesAndNewlines))",
            forHTTPHeaderField: "Authorization"
        )

        let cfg = URLSessionConfiguration.default
        cfg.timeoutIntervalForRequest = 30
        cfg.timeoutIntervalForResource = 0
        cfg.requestCachePolicy = .reloadIgnoringLocalCacheData
        let sess = URLSession(configuration: cfg)
        let task = sess.webSocketTask(with: req)

        lock.lock()
        isClosed = false
        session = sess
        wsTask = task
        lock.unlock()

        task.resume()
        receiveTask = Task { [weak self] in
            await self?.receiveLoop(task: task)
        }
    }

    func sendPCM(_ data: Data) {
        guard !data.isEmpty else { return }
        lock.lock()
        let task = isClosed ? nil : wsTask
        lock.unlock()
        guard let task else { return }
        task.send(.data(data)) { _ in }
    }

    func sendConfig(
        mode: String? = nil,
        convID: String? = nil,
        model: String? = nil,
        voice: String? = nil,
        autoVAD: Bool? = nil,
        muted: Bool? = nil,
        musicPlaying: Bool? = nil,
        clientDevice: String? = nil
    ) {
        var obj: [String: Any] = ["type": "config"]
        if let mode, !mode.isEmpty { obj["mode"] = mode }
        if let convID { obj["conv_id"] = convID }
        if let model, !model.isEmpty { obj["model"] = model }
        if let voice, !voice.isEmpty { obj["voice"] = voice }
        if let autoVAD { obj["auto_vad"] = autoVAD }
        if let muted { obj["muted"] = muted }
        if let musicPlaying { obj["music_playing"] = musicPlaying }
        if let clientDevice, !clientDevice.isEmpty { obj["client_device"] = clientDevice }
        sendJSON(obj)
    }

    func sendMute(_ muted: Bool) {
        sendJSON(["type": "mute", "muted": muted])
    }

    func sendCommit() {
        sendJSON(["type": "commit"])
    }

    func sendInterrupt() {
        sendJSON(["type": "interrupt"])
    }

    func sendCancel() {
        sendJSON(["type": "cancel"])
    }

    func sendPlaybackDone(turnID: Int) {
        sendJSON(["type": "playback_done", "turn_id": turnID])
    }

    func disconnect() {
        lock.lock()
        if isClosed {
            lock.unlock()
            return
        }
        isClosed = true
        let task = wsTask
        let sess = session
        wsTask = nil
        session = nil
        lock.unlock()

        receiveTask?.cancel()
        receiveTask = nil
        task?.cancel(with: .normalClosure, reason: nil)
        sess?.invalidateAndCancel()
    }

    private func sendJSON(_ obj: [String: Any]) {
        guard let data = try? JSONSerialization.data(withJSONObject: obj),
              let text = String(data: data, encoding: .utf8) else {
            return
        }
        lock.lock()
        let task = isClosed ? nil : wsTask
        lock.unlock()
        guard let task else { return }
        task.send(.string(text)) { _ in }
    }

    private func markClosedIfOpen() -> Bool {
        lock.lock()
        defer { lock.unlock() }
        if isClosed { return false }
        isClosed = true
        return true
    }

    private func receiveLoop(task: URLSessionWebSocketTask) async {
        do {
            while !Task.isCancelled {
                let message = try await task.receive()
                switch message {
                case .data(let data):
                    handleBinary(data)
                case .string(let text):
                    handleText(text)
                @unknown default:
                    break
                }
            }
        } catch {
            if markClosedIfOpen() {
                onEvent?(.closed(error.localizedDescription))
            }
        }
    }

    private func handleBinary(_ data: Data) {
        guard data.count > 8 else { return }
        let s = data.startIndex
        let turnID = Int(
            (UInt32(data[s]) << 24) |
            (UInt32(data[s + 1]) << 16) |
            (UInt32(data[s + 2]) << 8) |
            UInt32(data[s + 3])
        )
        let sr = Int(
            (UInt32(data[s + 4]) << 24) |
            (UInt32(data[s + 5]) << 16) |
            (UInt32(data[s + 6]) << 8) |
            UInt32(data[s + 7])
        )
        let pcm = data.subdata(in: (s + 8)..<data.endIndex)
        let usable = pcm.count - (pcm.count % 2)
        guard usable >= 2 else { return }
        let aligned = usable == pcm.count ? pcm : pcm.prefix(usable)
        onEvent?(.audio(turnID: turnID, sampleRate: max(8000, sr), pcmData: Data(aligned)))
    }

    private func handleText(_ text: String) {
        guard let data = text.data(using: .utf8),
              let obj = (try? JSONSerialization.jsonObject(with: data)) as? [String: Any],
              let type = obj["type"] as? String else {
            return
        }
        switch type {
        case "ready":
            onEvent?(.ready(
                convID: (obj["conv_id"] as? String) ?? "",
                ttsEnabled: (obj["tts_enabled"] as? Bool) ?? true,
                streamingASR: (obj["streaming_asr"] as? Bool) ?? false,
                vadEnabled: (obj["vad_enabled"] as? Bool) ?? false
            ))
        case "vad":
            onEvent?(.vad(speaking: (obj["speaking"] as? Bool) ?? false))
        case "user_partial":
            onEvent?(.userPartial(text: (obj["text"] as? String) ?? ""))
        case "dictate_final":
            onEvent?(.dictateFinal(text: (obj["text"] as? String) ?? ""))
        case "user_final":
            onEvent?(.userFinal(
                turnID: (obj["turn_id"] as? Int) ?? 0,
                convID: (obj["conv_id"] as? String) ?? "",
                runID: (obj["run_id"] as? String) ?? "",
                text: (obj["text"] as? String) ?? "",
                merged: (obj["merged"] as? Bool) ?? false
            ))
        case "barge_in":
            onEvent?(.bargeIn(turnID: (obj["turn_id"] as? Int) ?? 0))
        case "progress":
            onEvent?(.progress(
                turnID: (obj["turn_id"] as? Int) ?? 0,
                label: (obj["label"] as? String) ?? "",
                stepCount: (obj["step_count"] as? Int) ?? 0
            ))
        case "assistant_text":
            onEvent?(.assistantText(
                turnID: (obj["turn_id"] as? Int) ?? 0,
                delta: (obj["delta"] as? String) ?? "",
                full: (obj["full"] as? String) ?? ""
            ))
        case "media":
            if let cmdsObj = obj["commands"],
               let cmdsData = try? JSONSerialization.data(withJSONObject: cmdsObj),
               let cmds = try? JSONDecoder().decode([MediaCommandDTO].self, from: cmdsData),
               !cmds.isEmpty {
                onEvent?(.media(cmds))
            }
        case "assistant_done":
            onEvent?(.assistantDone(
                turnID: (obj["turn_id"] as? Int) ?? 0,
                runID: (obj["run_id"] as? String) ?? "",
                convID: (obj["conv_id"] as? String) ?? "",
                status: (obj["status"] as? String) ?? "done",
                content: (obj["content"] as? String) ?? "",
                error: obj["error"] as? String
            ))
        case "error":
            onEvent?(.error((obj["message"] as? String) ?? "语音连接异常"))
        default:
            break
        }
    }
}
