import Foundation

// MARK: - 通用强类型 JSONValue（供双向 Artifact 状态同步与表单值安全编解码）

enum JSONValue: Codable, Equatable, Hashable {
    case string(String)
    case number(Double)
    case bool(Bool)
    case array([JSONValue])
    case object([String: JSONValue])
    case null

    init(from decoder: Decoder) throws {
        let c = try decoder.singleValueContainer()
        if c.decodeNil() {
            self = .null
        } else if let b = try? c.decode(Bool.self) {
            self = .bool(b)
        } else if let i = try? c.decode(Int.self) {
            self = .number(Double(i))
        } else if let d = try? c.decode(Double.self) {
            self = .number(d)
        } else if let s = try? c.decode(String.self) {
            self = .string(s)
        } else if let arr = try? c.decode([JSONValue].self) {
            self = .array(arr)
        } else if let obj = try? c.decode([String: JSONValue].self) {
            self = .object(obj)
        } else {
            self = .null
        }
    }

    func encode(to encoder: Encoder) throws {
        var c = encoder.singleValueContainer()
        switch self {
        case .string(let s): try c.encode(s)
        case .number(let d):
            if d.isFinite, d.rounded() == d, abs(d) < Double(Int.max) {
                try c.encode(Int(d))
            } else {
                try c.encode(d)
            }
        case .bool(let b): try c.encode(b)
        case .array(let a): try c.encode(a)
        case .object(let o): try c.encode(o)
        case .null: try c.encodeNil()
        }
    }

    var stringValue: String? {
        switch self {
        case .string(let s): return s
        case .number(let d):
            return d.rounded() == d ? String(Int(d)) : String(d)
        case .bool(let b): return b ? "true" : "false"
        default: return nil
        }
    }

    var doubleValue: Double? {
        switch self {
        case .number(let d): return d
        case .string(let s): return Double(s)
        default: return nil
        }
    }

    var boolValue: Bool? {
        if case .bool(let b) = self { return b }
        return nil
    }

    var arrayValue: [JSONValue]? {
        if case .array(let a) = self { return a }
        return nil
    }

    var objectValue: [String: JSONValue]? {
        if case .object(let o) = self { return o }
        return nil
    }

    func toAny() -> Any {
        switch self {
        case .string(let s): return s
        case .number(let d): return d.rounded() == d && abs(d) < Double(Int.max) ? Int(d) : d
        case .bool(let b): return b
        case .array(let a): return a.map { $0.toAny() }
        case .object(let o): return o.mapValues { $0.toAny() }
        case .null: return NSNull()
        }
    }

    static func fromAny(_ raw: Any) -> JSONValue {
        if raw is NSNull { return .null }
        if let num = raw as? NSNumber {
            if CFGetTypeID(num) == CFBooleanGetTypeID() {
                return .bool(num.boolValue)
            }
            return .number(num.doubleValue)
        }
        if let s = raw as? String { return .string(s) }
        if let arr = raw as? [Any] { return .array(arr.map { fromAny($0) }) }
        if let dict = raw as? [String: Any] {
            return .object(dict.mapValues { fromAny($0) })
        }
        return .string(String(describing: raw))
    }

    static func encodeDictToJSONString(_ dict: [String: JSONValue]) -> String {
        let obj = dict.mapValues { $0.toAny() }
        guard JSONSerialization.isValidJSONObject(obj),
              let data = try? JSONSerialization.data(withJSONObject: obj),
              let str = String(data: data, encoding: .utf8) else {
            return "{}"
        }
        return str
    }
}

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
    var kind: String            // image / svg / html / pdf / audio / video / file
    var title: String?
    var name: String
    var mime: String
    var size: Int
    var url: String
    var meta: FileMeta?
    var scope: String?          // session / account
    var mode: String?           // static / synced / prompt
    var status: String?         // open / submitted
    var state: [String: JSONValue]?
    var stateRev: Int?
    var contentRev: Int?
    var description: String?
    var submitLabel: String?

    enum CodingKeys: String, CodingKey {
        case id, kind, title, name, mime, size, url, meta, scope, mode, status, state, description
        case stateRev = "state_rev"
        case contentRev = "content_rev"
        case submitLabel = "submit_label"
    }

    var displayTitle: String {
        let t = (title ?? "").trimmingCharacters(in: .whitespacesAndNewlines)
        return t.isEmpty ? name : t
    }

    var isSVG: Bool { kind == "svg" || (name as NSString).pathExtension.lowercased() == "svg" }
    var isImage: Bool { kind == "image" && !isSVG }
    var isHTML: Bool { kind == "html" }
    var isWebPreviewable: Bool { isHTML || isSVG }
    var isInteractive: Bool { isHTML && (mode == "synced" || mode == "prompt" || mode == nil) }
    var isSubmitted: Bool { status == "submitted" }
    var isAccountScoped: Bool { scope == "account" }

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
        case "svg": return "scribble.variable"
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

// MARK: - 原生结构化卡片与提问/确认表单

struct FormField: Identifiable, Codable, Equatable {
    var id: String
    var type: String           // single_choice / multi_choice / text / toggle / slider
    var label: String
    var options: [String]?
    var allowCustom: Bool?
    var placeholder: String?
    var min: Double?
    var max: Double?
    var step: Double?
    var unit: String?
    var defaultValue: JSONValue?
    var required: Bool?

    enum CodingKeys: String, CodingKey {
        case id, type, label, options, placeholder, min, max, step, unit, required
        case allowCustom = "allow_custom"
        case defaultValue = "default"
    }
}

struct CardItem: Identifiable, Codable, Equatable {
    var id: String { label + "|" + (value ?? "") + "|" + (detail ?? "") }
    var label: String
    var value: String?
    var detail: String?
    var tone: String?
    var checked: Bool?
}

struct ArtifactCard: Identifiable, Codable, Equatable {
    var id: String
    var type: String           // metrics / key_value / checklist / form
    var scope: String?         // session / account
    var mode: String?          // static / synced / prompt
    var status: String?        // open / submitted
    var title: String
    var description: String?
    var submitLabel: String?
    var items: [CardItem]
    var fields: [FormField]?
    var state: [String: JSONValue]?
    var stateRev: Int?
    var contentRev: Int?

    enum CodingKeys: String, CodingKey {
        case id, type, scope, mode, status, title, description, items, fields, state
        case submitLabel = "submit_label"
        case stateRev = "state_rev"
        case contentRev = "content_rev"
    }

    init(id: String,
         type: String,
         scope: String? = nil,
         mode: String? = nil,
         status: String? = "open",
         title: String,
         description: String? = nil,
         submitLabel: String? = nil,
         items: [CardItem] = [],
         fields: [FormField]? = nil,
         state: [String: JSONValue]? = nil,
         stateRev: Int? = 1,
         contentRev: Int? = 1) {
        self.id = id
        self.type = type
        self.scope = scope
        self.mode = mode
        self.status = status
        self.title = title
        self.description = description
        self.submitLabel = submitLabel
        self.items = items
        self.fields = fields
        self.state = state
        self.stateRev = stateRev
        self.contentRev = contentRev
    }

    init(from decoder: Decoder) throws {
        let c = try decoder.container(keyedBy: CodingKeys.self)
        id = (try? c.decodeIfPresent(String.self, forKey: .id)) ?? UUID().uuidString
        type = (try? c.decodeIfPresent(String.self, forKey: .type)) ?? "key_value"
        scope = try? c.decodeIfPresent(String.self, forKey: .scope)
        mode = try? c.decodeIfPresent(String.self, forKey: .mode)
        status = try? c.decodeIfPresent(String.self, forKey: .status)
        title = (try? c.decodeIfPresent(String.self, forKey: .title)) ?? "卡片"
        description = try? c.decodeIfPresent(String.self, forKey: .description)
        submitLabel = try? c.decodeIfPresent(String.self, forKey: .submitLabel)
        items = (try? c.decodeIfPresent([CardItem].self, forKey: .items)) ?? []
        fields = try? c.decodeIfPresent([FormField].self, forKey: .fields)
        state = try? c.decodeIfPresent([String: JSONValue].self, forKey: .state)
        stateRev = try? c.decodeIfPresent(Int.self, forKey: .stateRev)
        contentRev = try? c.decodeIfPresent(Int.self, forKey: .contentRev)
    }

    var isSubmitted: Bool { status == "submitted" }
    var isAccountScoped: Bool { scope == "account" }
}

// MARK: - 账号常驻工作台工件（脱离会话独立存在、删对话不丢、支持原地升级保留状态）

struct AccountArtifact: Identifiable, Codable, Equatable {
    var id: String
    var scope: String
    var kind: String
    var mode: String
    var title: String
    var description: String
    var icon: String
    var status: String
    var state: [String: JSONValue]
    var stateRev: Int
    var contentRev: Int
    var convID: String
    var createdAt: Date
    var updatedAt: Date
    var file: FileAttachment?
    var card: ArtifactCard?

    enum CodingKeys: String, CodingKey {
        case id, scope, kind, mode, title, description, icon, status, state, file, card
        case stateRev = "state_rev"
        case contentRev = "content_rev"
        case convID = "conv_id"
        case createdAt = "created_at"
        case updatedAt = "updated_at"
    }

    init(from decoder: Decoder) throws {
        let c = try decoder.container(keyedBy: CodingKeys.self)
        id = (try? c.decode(String.self, forKey: .id)) ?? UUID().uuidString
        scope = (try? c.decodeIfPresent(String.self, forKey: .scope)) ?? "account"
        kind = (try? c.decodeIfPresent(String.self, forKey: .kind)) ?? "html"
        mode = (try? c.decodeIfPresent(String.self, forKey: .mode)) ?? "synced"
        title = (try? c.decodeIfPresent(String.self, forKey: .title)) ?? "未命名工件"
        description = (try? c.decodeIfPresent(String.self, forKey: .description)) ?? ""
        icon = (try? c.decodeIfPresent(String.self, forKey: .icon)) ?? ""
        status = (try? c.decodeIfPresent(String.self, forKey: .status)) ?? "open"
        state = (try? c.decodeIfPresent([String: JSONValue].self, forKey: .state)) ?? [:]
        stateRev = (try? c.decodeIfPresent(Int.self, forKey: .stateRev)) ?? 1
        contentRev = (try? c.decodeIfPresent(Int.self, forKey: .contentRev)) ?? 1
        convID = (try? c.decodeIfPresent(String.self, forKey: .convID)) ?? ""
        let ct = (try? c.decodeIfPresent(Double.self, forKey: .createdAt)) ?? Date().timeIntervalSince1970
        let ut = (try? c.decodeIfPresent(Double.self, forKey: .updatedAt)) ?? ct
        createdAt = Date(timeIntervalSince1970: ct)
        updatedAt = Date(timeIntervalSince1970: ut)
        file = try? c.decodeIfPresent(FileAttachment.self, forKey: .file)
        card = try? c.decodeIfPresent(ArtifactCard.self, forKey: .card)
    }

    func encode(to encoder: Encoder) throws {
        var c = encoder.container(keyedBy: CodingKeys.self)
        try c.encode(id, forKey: .id)
        try c.encode(scope, forKey: .scope)
        try c.encode(kind, forKey: .kind)
        try c.encode(mode, forKey: .mode)
        try c.encode(title, forKey: .title)
        try c.encode(description, forKey: .description)
        try c.encode(icon, forKey: .icon)
        try c.encode(status, forKey: .status)
        try c.encode(state, forKey: .state)
        try c.encode(stateRev, forKey: .stateRev)
        try c.encode(contentRev, forKey: .contentRev)
        try c.encode(convID, forKey: .convID)
        try c.encode(createdAt.timeIntervalSince1970, forKey: .createdAt)
        try c.encode(updatedAt.timeIntervalSince1970, forKey: .updatedAt)
        try c.encodeIfPresent(file, forKey: .file)
        try c.encodeIfPresent(card, forKey: .card)
    }

    var iconName: String {
        if !icon.isEmpty { return icon }
        if let f = file { return f.iconName }
        switch kind {
        case "html": return "sparkles.rectangle.stack"
        case "svg": return "scribble.variable"
        case "checklist": return "checklist"
        case "metrics": return "chart.bar.xaxis"
        case "key_value": return "list.bullet.rectangle"
        default: return "square.stack.3d.up"
        }
    }

    var kindLabel: String {
        switch kind {
        case "html": return "交互微应用"
        case "svg": return "矢量图表"
        case "checklist": return "待办清单"
        case "metrics": return "指标卡片"
        case "key_value": return "信息卡片"
        case "pdf": return "PDF 文档"
        default: return "常驻工件"
        }
    }
}

// MARK: - 有序执行轨迹（thinking / step / note）与工具步骤

struct TraceItem: Identifiable, Codable, Equatable {
    var id: String
    var kind: String           // thinking / step / note
    var text: String?
    var name: String?
    var detail: String?
    var input: String?
    var sub: Bool?
    var parentID: String?
    var result: String?
    var failed: Bool?
    var running: Bool?

    enum CodingKeys: String, CodingKey {
        case id, kind, text, name, detail, input, sub, result, failed, running
        case parentID = "parent_id"
    }

    var asToolStep: ToolStep {
        ToolStep(
            id: id,
            name: name ?? "工具",
            detail: detail ?? "",
            input: input ?? "",
            sub: sub ?? false,
            parentID: parentID,
            result: result,
            failed: failed ?? false,
            running: running ?? false
        )
    }
}

struct ToolStep: Identifiable, Codable, Equatable {
    var id: String
    var name: String
    var detail: String
    var input: String
    var sub: Bool
    var parentID: String?
    var result: String?
    var failed: Bool
    var running: Bool

    enum CodingKeys: String, CodingKey {
        case id, name, detail, input, sub, result, failed, running
        case parentID = "parent_id"
    }

    init(id: String,
         name: String,
         detail: String,
         input: String,
         sub: Bool = false,
         parentID: String? = nil,
         result: String? = nil,
         failed: Bool = false,
         running: Bool = false) {
        self.id = id
        self.name = name
        self.detail = detail
        self.input = input
        self.sub = sub
        self.parentID = parentID
        self.result = result
        self.failed = failed
        self.running = running
    }

    init(from decoder: Decoder) throws {
        let c = try decoder.container(keyedBy: CodingKeys.self)
        id = (try? c.decodeIfPresent(String.self, forKey: .id)) ?? UUID().uuidString
        name = (try? c.decodeIfPresent(String.self, forKey: .name)) ?? "工具"
        detail = (try? c.decodeIfPresent(String.self, forKey: .detail)) ?? ""
        input = (try? c.decodeIfPresent(String.self, forKey: .input)) ?? ""
        sub = (try? c.decodeIfPresent(Bool.self, forKey: .sub)) ?? false
        parentID = try? c.decodeIfPresent(String.self, forKey: .parentID)
        result = try? c.decodeIfPresent(String.self, forKey: .result)
        failed = (try? c.decodeIfPresent(Bool.self, forKey: .failed)) ?? false
        running = (try? c.decodeIfPresent(Bool.self, forKey: .running)) ?? false
    }

    var done: Bool { !running && result != nil }
}

struct MessageStats: Codable, Equatable {
    var durationMs: Int?
    var turns: Int?
    var costUsd: Double?
    var model: String?
    var inputTokens: Int?
    var cachedInputTokens: Int?
    var outputTokens: Int?
    var reasoningTokens: Int?
    var costEstimated: Bool?

    init(
        durationMs: Int? = nil,
        turns: Int? = nil,
        costUsd: Double? = nil,
        model: String? = nil,
        inputTokens: Int? = nil,
        cachedInputTokens: Int? = nil,
        outputTokens: Int? = nil,
        reasoningTokens: Int? = nil,
        costEstimated: Bool? = nil
    ) {
        self.durationMs = durationMs
        self.turns = turns
        self.costUsd = costUsd
        self.model = model
        self.inputTokens = inputTokens
        self.cachedInputTokens = cachedInputTokens
        self.outputTokens = outputTokens
        self.reasoningTokens = reasoningTokens
        self.costEstimated = costEstimated
    }

    enum CodingKeys: String, CodingKey {
        case durationMs = "duration_ms"
        case turns
        case costUsd = "cost_usd"
        case model
        case inputTokens = "input_tokens"
        case cachedInputTokens = "cached_input_tokens"
        case outputTokens = "output_tokens"
        case reasoningTokens = "reasoning_tokens"
        case costEstimated = "cost_estimated"
    }

    var totalTokens: Int {
        (inputTokens ?? 0) + (outputTokens ?? 0)
    }

    var costLabel: String? {
        guard let c = costUsd, c > 0.00001 else { return nil }
        let prefix = (costEstimated == true) ? "≈$" : "$"
        if c < 0.01 {
            return String(format: "%@%.4f", prefix, c)
        } else if c < 1.0 {
            return String(format: "%@%.3f", prefix, c)
        } else {
            return String(format: "%@%.2f", prefix, c)
        }
    }

    var summary: String? {
        var parts: [String] = []
        if let ms = durationMs, ms > 0 {
            parts.append(String(format: "%.1fs", Double(ms) / 1000.0))
        }
        if let t = turns, t > 0 {
            parts.append("\(t) 轮")
        }
        if let cl = costLabel {
            parts.append(cl)
        }
        return parts.isEmpty ? nil : parts.joined(separator: " · ")
    }
}

// MARK: - API 消耗与费用汇总模型

struct UsageBucket: Codable, Equatable {
    let costUsd: Double
    let calls: Int
    let inputTokens: Int
    let cachedInputTokens: Int
    let outputTokens: Int

    enum CodingKeys: String, CodingKey {
        case costUsd = "cost_usd"
        case calls
        case inputTokens = "input_tokens"
        case cachedInputTokens = "cached_input_tokens"
        case outputTokens = "output_tokens"
    }

    var totalTokens: Int { inputTokens + outputTokens }
    var cacheHitRatio: Double {
        guard inputTokens > 0 else { return 0 }
        return min(1.0, Double(cachedInputTokens) / Double(inputTokens))
    }
}

struct UsageModelItem: Identifiable, Codable, Equatable {
    var id: String { model }
    let model: String
    let costUsd: Double
    let calls: Int
    let inputTokens: Int
    let cachedInputTokens: Int
    let outputTokens: Int

    enum CodingKeys: String, CodingKey {
        case model, calls
        case costUsd = "cost_usd"
        case inputTokens = "input_tokens"
        case cachedInputTokens = "cached_input_tokens"
        case outputTokens = "output_tokens"
    }
}

struct UsageSourceItem: Identifiable, Codable, Equatable {
    var id: String { source }
    let source: String
    let label: String
    let costUsd: Double
    let calls: Int
    let inputTokens: Int
    let outputTokens: Int

    enum CodingKeys: String, CodingKey {
        case source, label, calls
        case costUsd = "cost_usd"
        case inputTokens = "input_tokens"
        case outputTokens = "output_tokens"
    }
}

struct UsageDailyItem: Identifiable, Codable, Equatable {
    var id: String { date }
    let date: String
    let costUsd: Double
    let calls: Int

    enum CodingKeys: String, CodingKey {
        case date, calls
        case costUsd = "cost_usd"
    }
}

struct UsageRecentItem: Identifiable, Codable, Equatable {
    let id: String
    let source: String
    let sourceLabel: String
    let model: String
    let inputTokens: Int
    let cachedInputTokens: Int
    let outputTokens: Int
    let costUsd: Double
    let estimated: Bool
    let convID: String
    let createdAt: Double

    enum CodingKeys: String, CodingKey {
        case id, source, model, estimated
        case sourceLabel = "source_label"
        case inputTokens = "input_tokens"
        case cachedInputTokens = "cached_input_tokens"
        case outputTokens = "output_tokens"
        case costUsd = "cost_usd"
        case convID = "conv_id"
        case createdAt = "created_at"
    }
}

struct WeeklyQuota: Codable, Equatable {
    let limitUsd: Double
    let usedUsd: Double
    let remainingUsd: Double
    let usedRatio: Double
    let enforced: Bool
    let exceeded: Bool
    let weekStart: Double
    let resetAt: Double
    let calls: Int
    let inputTokens: Int
    let cachedInputTokens: Int
    let outputTokens: Int

    var totalTokens: Int { inputTokens + outputTokens }

    enum CodingKeys: String, CodingKey {
        case enforced, exceeded, calls
        case limitUsd = "limit_usd"
        case usedUsd = "used_usd"
        case remainingUsd = "remaining_usd"
        case usedRatio = "used_ratio"
        case weekStart = "week_start"
        case resetAt = "reset_at"
        case inputTokens = "input_tokens"
        case cachedInputTokens = "cached_input_tokens"
        case outputTokens = "output_tokens"
    }
}

struct UsageSummaryResponse: Codable, Equatable {
    let usdToCny: Double
    let pricingGroup: String?
    let weeklyQuota: WeeklyQuota?
    let today: UsageBucket
    let last7d: UsageBucket
    let last30d: UsageBucket
    let allTime: UsageBucket
    let byModel: [UsageModelItem]
    let bySource: [UsageSourceItem]
    let daily: [UsageDailyItem]
    let recent: [UsageRecentItem]

    enum CodingKeys: String, CodingKey {
        case today, daily, recent
        case usdToCny = "usd_to_cny"
        case pricingGroup = "pricing_group"
        case weeklyQuota = "weekly_quota"
        case last7d = "last_7d"
        case last30d = "last_30d"
        case allTime = "all_time"
        case byModel = "by_model"
        case bySource = "by_source"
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
    var clientID: String
    var role: Role
    var content: String
    var status: String
    var model: String?
    var runID: String?
    var date: Date
    var attachments: [FileAttachment]
    var artifacts: [FileAttachment]
    var cards: [ArtifactCard]
    var steps: [ToolStep]
    var trace: [TraceItem]
    var thinking: String
    var stats: MessageStats?
    var errorText: String?
    var progress: RunProgress?

    enum CodingKeys: String, CodingKey {
        case id, clientID, role, content, status, model, runID, date
        case attachments, artifacts, cards, steps, trace, thinking, stats, errorText, progress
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
         trace: [TraceItem] = [],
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
        self.trace = trace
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
        trace = (try? c.decodeIfPresent([TraceItem].self, forKey: .trace)) ?? []
        thinking = (try? c.decodeIfPresent(String.self, forKey: .thinking)) ?? ""
        stats = try? c.decodeIfPresent(MessageStats.self, forKey: .stats)
        errorText = try? c.decodeIfPresent(String.self, forKey: .errorText)
        progress = try? c.decodeIfPresent(RunProgress.self, forKey: .progress)
    }

    var stableID: String { clientID }
    var isActive: Bool { status == "running" || status == "queued" }

    var effectiveTrace: [TraceItem] {
        if !trace.isEmpty { return trace }
        var out: [TraceItem] = []
        let t = thinking.trimmingCharacters(in: .whitespacesAndNewlines)
        if !t.isEmpty {
            out.append(TraceItem(id: "k_fallback", kind: "thinking", text: t))
        }
        for s in steps {
            out.append(TraceItem(
                id: s.id,
                kind: "step",
                name: s.name,
                detail: s.detail,
                input: s.input,
                sub: s.sub,
                result: s.result,
                failed: s.failed,
                running: s.running
            ))
        }
        return out
    }
}

struct Conversation: Identifiable, Codable, Equatable {
    static let defaultTitle = "新对话"

    var id: String
    var title: String = Conversation.defaultTitle
    var model: String? = nil
    var updatedAt: Date = Date()
    var running: Bool = false
    var pinned: Bool = false
    var projectID: String? = nil
    var preview: String = ""
    var messages: [ChatMessage] = []
    var loaded: Bool = false

    enum CodingKeys: String, CodingKey {
        case id, title, model, updatedAt, running, pinned, projectID, preview, messages, loaded
    }

    init(
        id: String,
        title: String = Conversation.defaultTitle,
        model: String? = nil,
        updatedAt: Date = Date(),
        running: Bool = false,
        pinned: Bool = false,
        projectID: String? = nil,
        preview: String = "",
        messages: [ChatMessage] = [],
        loaded: Bool = false
    ) {
        self.id = id
        self.title = title
        self.model = model
        self.updatedAt = updatedAt
        self.running = running
        self.pinned = pinned
        self.projectID = projectID
        self.preview = preview
        self.messages = messages
        self.loaded = loaded
    }

    init(from decoder: Decoder) throws {
        let c = try decoder.container(keyedBy: CodingKeys.self)
        id = try c.decode(String.self, forKey: .id)
        title = (try? c.decodeIfPresent(String.self, forKey: .title)) ?? Conversation.defaultTitle
        model = try? c.decodeIfPresent(String.self, forKey: .model)
        updatedAt = (try? c.decodeIfPresent(Date.self, forKey: .updatedAt)) ?? Date()
        running = (try? c.decodeIfPresent(Bool.self, forKey: .running)) ?? false
        pinned = (try? c.decodeIfPresent(Bool.self, forKey: .pinned)) ?? false
        projectID = try? c.decodeIfPresent(String.self, forKey: .projectID)
        preview = (try? c.decodeIfPresent(String.self, forKey: .preview)) ?? ""
        messages = (try? c.decodeIfPresent([ChatMessage].self, forKey: .messages)) ?? []
        loaded = (try? c.decodeIfPresent(Bool.self, forKey: .loaded)) ?? false
    }
}

// MARK: - 项目（Projects）模型

struct ProjectItem: Identifiable, Codable, Equatable {
    let id: String
    var name: String
    var description: String
    var instructions: String
    var icon: String
    var pinned: Bool
    var memoryEnabled: Bool
    var createdAt: Double
    var updatedAt: Double
    var convCount: Int
    var fileCount: Int
    var memoryCount: Int

    var safeIcon: String {
        let s = icon.trimmingCharacters(in: .whitespacesAndNewlines)
        return s.isEmpty ? "folder" : s
    }

    enum CodingKeys: String, CodingKey {
        case id, name, description, instructions, icon, pinned
        case memoryEnabled = "memory_enabled"
        case createdAt = "created_at"
        case updatedAt = "updated_at"
        case convCount = "conv_count"
        case fileCount = "file_count"
        case memoryCount = "memory_count"
    }

    init(from decoder: Decoder) throws {
        let c = try decoder.container(keyedBy: CodingKeys.self)
        id = try c.decode(String.self, forKey: .id)
        name = (try? c.decodeIfPresent(String.self, forKey: .name)) ?? ""
        description = (try? c.decodeIfPresent(String.self, forKey: .description)) ?? ""
        instructions = (try? c.decodeIfPresent(String.self, forKey: .instructions)) ?? ""
        icon = (try? c.decodeIfPresent(String.self, forKey: .icon)) ?? "folder"
        pinned = (try? c.decodeIfPresent(Bool.self, forKey: .pinned)) ?? false
        memoryEnabled = (try? c.decodeIfPresent(Bool.self, forKey: .memoryEnabled)) ?? true
        createdAt = (try? c.decodeIfPresent(Double.self, forKey: .createdAt)) ?? 0
        updatedAt = (try? c.decodeIfPresent(Double.self, forKey: .updatedAt)) ?? 0
        convCount = (try? c.decodeIfPresent(Int.self, forKey: .convCount)) ?? 0
        fileCount = (try? c.decodeIfPresent(Int.self, forKey: .fileCount)) ?? 0
        memoryCount = (try? c.decodeIfPresent(Int.self, forKey: .memoryCount)) ?? 0
    }
}

struct ProjectMemoryItem: Identifiable, Codable, Equatable {
    let id: String
    let projectID: String
    var content: String
    var pinned: Bool
    var source: String
    var createdAt: Double
    var updatedAt: Double

    enum CodingKeys: String, CodingKey {
        case id, content, pinned, source
        case projectID = "project_id"
        case createdAt = "created_at"
        case updatedAt = "updated_at"
    }
}

struct ProjectKnowledgeFile: Identifiable, Codable, Equatable {
    let id: String
    let projectID: String
    var title: String
    var content: String
    var mime: String
    var size: Int
    var createdAt: Double
    var updatedAt: Double

    enum CodingKeys: String, CodingKey {
        case id, title, content, mime, size
        case projectID = "project_id"
        case createdAt = "created_at"
        case updatedAt = "updated_at"
    }
}

struct ProjectDetailResponse: Decodable {
    let project: ProjectItem
    let files: [ProjectKnowledgeFile]
    let memories: [ProjectMemoryItem]?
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
