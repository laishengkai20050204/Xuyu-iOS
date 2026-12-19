import Foundation

// MARK: - 附件与多模态产物

struct FileMeta: Codable, Equatable, Hashable {
    var width: Int?
    var height: Int?
    var title: String?
    var heightHint: Int?

    enum CodingKeys: String, CodingKey {
        case width, height, title
        case heightHint = "height_hint"
    }
}

struct FileAttachment: Identifiable, Codable, Equatable, Hashable {
    var id: String
    var kind: String            // image / html / pdf / audio / video / file
    var title: String?
    var name: String
    var mime: String
    var size: Int
    var url: String
    var meta: FileMeta?

    var displayTitle: String {
        let t = (title ?? "").trimmingCharacters(in: .whitespacesAndNewlines)
        return t.isEmpty ? name : t
    }

    var isImage: Bool { kind == "image" }
    var isHTML: Bool { kind == "html" }

    var fileExtension: String {
        let ext = (name as NSString).pathExtension.uppercased()
        return ext.isEmpty ? kind.uppercased() : ext
    }

    var formattedSize: String {
        ByteCountFormatter.string(fromByteCount: Int64(size), countStyle: .file)
    }

    var iconName: String {
        switch kind {
        case "image": return "photo"
        case "html": return "sparkles.rectangle.stack"
        case "pdf": return "doc.richtext"
        case "audio": return "waveform"
        case "video": return "play.rectangle"
        default:
            let ext = (name as NSString).pathExtension.lowercased()
            switch ext {
            case "xls", "xlsx", "csv", "numbers": return "tablecells"
            case "doc", "docx", "pages", "rtf": return "doc.text"
            case "ppt", "pptx", "key": return "rectangle.on.rectangle"
            case "zip", "tar", "gz", "7z", "rar": return "doc.zipper"
            case "swift", "py", "js", "ts", "json", "md", "c", "cpp", "sh": return "chevron.left.forwardslash.chevron.right"
            default: return "doc"
            }
        }
    }
}

// MARK: - 原生结构化卡片

struct CardItem: Identifiable, Codable, Equatable {
    var id: String { label + "|" + (value ?? "") + "|" + (detail ?? "") }
    var label: String
    var value: String?
    var detail: String?
    var tone: String?          // accent / positive / warning / neutral
    var checked: Bool?
}

struct ArtifactCard: Identifiable, Codable, Equatable {
    var id: String
    var type: String           // metrics / key_value / checklist
    var title: String
    var items: [CardItem]
}

// MARK: - 工具步骤、统计与运行进度

struct ToolStep: Identifiable, Codable, Equatable {
    var id: String
    var name: String
    var detail: String
    var input: String
    var sub: Bool = false
    var result: String?
    var failed: Bool = false

    var done: Bool { result != nil }
}

struct MessageStats: Codable, Equatable {
    var durationMs: Int?
    var turns: Int?
    var costUsd: Double?
    var model: String?

    enum CodingKeys: String, CodingKey {
        case durationMs = "duration_ms"
        case turns
        case costUsd = "cost_usd"
        case model
    }

    var summary: String? {
        var parts: [String] = []
        if let ms = durationMs, ms > 0 {
            parts.append(String(format: "%.1fs", Double(ms) / 1000.0))
        }
        if let t = turns, t > 0 {
            parts.append("\(t) 轮")
        }
        if let c = costUsd, c > 0.0001 {
            parts.append(String(format: "$%.4f", c))
        }
        return parts.isEmpty ? nil : parts.joined(separator: " · ")
    }
}

struct RunProgress: Codable, Equatable {
    var label: String
    var stepCount: Int
    var elapsedMs: Int

    enum CodingKeys: String, CodingKey {
        case label
        case stepCount = "step_count"
        case elapsedMs = "elapsed_ms"
    }
}

// MARK: - 消息与对话

struct ChatMessage: Identifiable, Codable, Equatable {
    enum Role: String, Codable {
        case system, user, assistant
    }

    var id: String
    /// 稳定视图标识：本地创建到服务器回包与完成全程不变，零闪烁。
    var clientID: String
    var role: Role
    var content: String
    var status: String              // queued / running / done / stopped / error
    var model: String?
    var runID: String?
    var date: Date
    var attachments: [FileAttachment]
    var artifacts: [FileAttachment]
    var cards: [ArtifactCard]
    var steps: [ToolStep]
    var thinking: String
    var stats: MessageStats?
    var errorText: String?
    var progress: RunProgress?

    enum CodingKeys: String, CodingKey {
        case id, clientID, role, content, status, model, runID, date
        case attachments, artifacts, cards, steps, thinking, stats, errorText, progress
    }

    init(id: String,
         clientID: String? = nil,
         role: Role,
         content: String,
         status: String = "done",
         model: String? = nil,
         runID: String? = nil,
         date: Date = Date(),
         attachments: [FileAttachment] = [],
         artifacts: [FileAttachment] = [],
         cards: [ArtifactCard] = [],
         steps: [ToolStep] = [],
         thinking: String = "",
         stats: MessageStats? = nil,
         errorText: String? = nil,
         progress: RunProgress? = nil) {
        self.id = id
        self.clientID = clientID ?? id
        self.role = role
        self.content = content
        self.status = status
        self.model = model
        self.runID = runID
        self.date = date
        self.attachments = attachments
        self.artifacts = artifacts
        self.cards = cards
        self.steps = steps
        self.thinking = thinking
        self.stats = stats
        self.errorText = errorText
        self.progress = progress
    }

    init(from decoder: Decoder) throws {
        let c = try decoder.container(keyedBy: CodingKeys.self)
        let decodedID = try c.decode(String.self, forKey: .id)
        id = decodedID
        clientID = (try? c.decodeIfPresent(String.self, forKey: .clientID)) ?? decodedID
        role = try c.decode(Role.self, forKey: .role)
        content = (try? c.decodeIfPresent(String.self, forKey: .content)) ?? ""
        status = (try? c.decodeIfPresent(String.self, forKey: .status)) ?? "done"
        model = try? c.decodeIfPresent(String.self, forKey: .model)
        runID = try? c.decodeIfPresent(String.self, forKey: .runID)
        date = (try? c.decodeIfPresent(Date.self, forKey: .date)) ?? Date()
        attachments = (try? c.decodeIfPresent([FileAttachment].self, forKey: .attachments)) ?? []
        artifacts = (try? c.decodeIfPresent([FileAttachment].self, forKey: .artifacts)) ?? []
        cards = (try? c.decodeIfPresent([ArtifactCard].self, forKey: .cards)) ?? []
        steps = (try? c.decodeIfPresent([ToolStep].self, forKey: .steps)) ?? []
        thinking = (try? c.decodeIfPresent(String.self, forKey: .thinking)) ?? ""
        stats = try? c.decodeIfPresent(MessageStats.self, forKey: .stats)
        errorText = try? c.decodeIfPresent(String.self, forKey: .errorText)
        progress = try? c.decodeIfPresent(RunProgress.self, forKey: .progress)
    }

    var stableID: String { clientID }
    var isActive: Bool { status == "running" || status == "queued" }
}

struct Conversation: Identifiable, Codable, Equatable {
    static let defaultTitle = "新对话"

    var id: String
    var title: String = Conversation.defaultTitle
    var model: String? = nil
    var updatedAt: Date = Date()
    var running: Bool = false
    var preview: String = ""
    var messages: [ChatMessage] = []
    var loaded: Bool = false
}

// MARK: - 输入栏待发送的本地上传项

struct PendingUpload: Identifiable, Equatable {
    enum State: Equatable {
        case uploading
        case ready(FileAttachment)
        case failed(String)
    }

    let id = UUID()
    let filename: String
    let size: Int
    let isImage: Bool
    let thumbnailData: Data?
    var state: State = .uploading

    var uploaded: FileAttachment? {
        if case .ready(let a) = state { return a }
        return nil
    }
}
