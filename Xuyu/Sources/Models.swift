import Foundation

/// 服务器推来的一个过程事件（格式见仓库 server/agents/__init__.py）。
struct RunEvent: Codable, Equatable, Identifiable {
    struct Payload: Codable, Equatable {
        var text: String?
        var block: Int?
        var id: String?
        var name: String?
        var detail: String?
        var input: String?
        var sub: Bool?
        var isError: Bool?
        var errorText: String?
        var status: String?

        enum CodingKeys: String, CodingKey {
            case text, block, id, name, detail, input, sub, error, status
        }

        init() {}

        init(from decoder: Decoder) throws {
            let c = try decoder.container(keyedBy: CodingKeys.self)
            text = try? c.decodeIfPresent(String.self, forKey: .text)
            block = try? c.decodeIfPresent(Int.self, forKey: .block)
            id = try? c.decodeIfPresent(String.self, forKey: .id)
            name = try? c.decodeIfPresent(String.self, forKey: .name)
            detail = try? c.decodeIfPresent(String.self, forKey: .detail)
            input = try? c.decodeIfPresent(String.self, forKey: .input)
            sub = try? c.decodeIfPresent(Bool.self, forKey: .sub)
            status = try? c.decodeIfPresent(String.self, forKey: .status)
            // 工具结果里 error 是 true/false，结束事件里是一段文字
            if let b = try? c.decodeIfPresent(Bool.self, forKey: .error) {
                isError = b
            } else if let s = try? c.decodeIfPresent(String.self, forKey: .error) {
                errorText = s
            }
        }

        func encode(to encoder: Encoder) throws {
            var c = encoder.container(keyedBy: CodingKeys.self)
            try c.encodeIfPresent(text, forKey: .text)
            try c.encodeIfPresent(block, forKey: .block)
            try c.encodeIfPresent(id, forKey: .id)
            try c.encodeIfPresent(name, forKey: .name)
            try c.encodeIfPresent(detail, forKey: .detail)
            try c.encodeIfPresent(input, forKey: .input)
            try c.encodeIfPresent(sub, forKey: .sub)
            try c.encodeIfPresent(status, forKey: .status)
            if let isError { try c.encode(isError, forKey: .error) }
            else if let errorText { try c.encode(errorText, forKey: .error) }
        }
    }

    var seq: Int
    var type: String
    var data: Payload

    var id: Int { seq }
}

struct ChatMessage: Identifiable, Codable, Equatable {
    enum Role: String, Codable {
        case system, user, assistant
    }

    var id: String
    var role: Role
    var content: String
    var status: String = "done"          // queued / running / done / stopped / error
    var model: String? = nil
    var runID: String? = nil
    var date: Date = Date()
    var events: [RunEvent] = []

    var isActive: Bool { status == "running" || status == "queued" }
    var lastSeq: Int { events.last?.seq ?? 0 }

    /// 把新事件按顺序并进来（重复的跳过）。
    mutating func merge(_ new: [RunEvent]) {
        for e in new {
            guard e.seq > lastSeq else {
                // 服务器补发的结束信号可能和最后一条事件同号：只取它的状态
                if e.type == "end", isActive { status = e.data.status ?? "done" }
                continue
            }
            events.append(e)
            switch e.type {
            case "content":
                content = e.data.text ?? content
            case "end":
                status = e.data.status ?? "done"
            default:
                break
            }
        }
    }

    var errorText: String? {
        guard status == "error" else { return nil }
        return events.last(where: { $0.type == "end" })?.data.errorText ?? "出错了"
    }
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
    var loaded: Bool = false             // 详情是否已经从服务器取过
}

// MARK: - 把事件整理成界面上一条条的内容（文字、思考、工具步骤）

struct ToolStep: Identifiable, Equatable {
    var id: String
    var name: String
    var detail: String
    var input: String
    var sub: Bool
    var result: String?
    var failed: Bool = false

    var done: Bool { result != nil }
}

enum TimelineItem: Identifiable, Equatable {
    case text(String, String)
    case thinking(String, String)
    case steps(String, [ToolStep])

    var id: String {
        switch self {
        case .text(let id, _), .thinking(let id, _), .steps(let id, _): return id
        }
    }
}

struct Timeline: Equatable {
    var items: [TimelineItem] = []
    var note: String?          // 最近一条提示（排队、停止中……）
    var meta: String?          // 最近一条会话信息（完成、耗时、费用）

    init(events: [RunEvent]) {
        var stepIndex: [String: (Int, Int)] = [:]
        for e in events {
            let d = e.data
            switch e.type {
            case "text_delta":
                let key = "t\(d.block ?? 0)"
                if let i = items.lastIndex(where: { $0.id == key }), case .text(_, let s) = items[i] {
                    items[i] = .text(key, s + (d.text ?? ""))
                } else {
                    items.append(.text(key, d.text ?? ""))
                }
            case "text":
                items.append(.text("x\(e.seq)", d.text ?? ""))
            case "thinking_delta":
                let key = "k\(d.block ?? 0)"
                if let i = items.lastIndex(where: { $0.id == key }), case .thinking(_, let s) = items[i] {
                    items[i] = .thinking(key, s + (d.text ?? ""))
                } else {
                    items.append(.thinking(key, d.text ?? ""))
                }
            case "thinking":
                if let last = items.last, case .thinking(let id, let s) = last, id.hasPrefix("kk") {
                    items[items.count - 1] = .thinking(id, s + (d.text ?? ""))
                } else {
                    items.append(.thinking("kk\(e.seq)", d.text ?? ""))
                }
            case "step":
                let sid = d.id ?? "s\(e.seq)"
                let step = ToolStep(id: sid, name: d.name ?? "工具", detail: d.detail ?? "",
                                    input: d.input ?? "", sub: d.sub ?? false)
                if let last = items.last, case .steps(let gid, var list) = last {
                    list.append(step)
                    items[items.count - 1] = .steps(gid, list)
                    stepIndex[sid] = (items.count - 1, list.count - 1)
                } else {
                    items.append(.steps("g\(e.seq)", [step]))
                    stepIndex[sid] = (items.count - 1, 0)
                }
            case "result":
                var target: (Int, Int)?
                if let rid = d.id { target = stepIndex[rid] }
                if target == nil {      // 中转给的结果没有编号：配给最近一个还没结果的步骤
                    outer: for gi in items.indices.reversed() {
                        if case .steps(_, let list) = items[gi] {
                            for si in list.indices.reversed() where list[si].result == nil {
                                target = (gi, si)
                                break outer
                            }
                        }
                    }
                }
                if let t = target, case .steps(let gid, var list) = items[t.0] {
                    let si = t.1
                    list[si].result = d.text ?? ""
                    list[si].failed = d.isError ?? false
                    items[t.0] = .steps(gid, list)
                }
            case "note":
                note = d.text
            case "meta":
                meta = d.text
            default:
                break
            }
        }
    }

    /// 所有文字段拼起来，用来判断最终回答是不是已经显示过了。
    var allText: String {
        items.compactMap { item -> String? in
            if case .text(_, let s) = item { return s }
            return nil
        }
        .joined(separator: "\n\n")
    }

    var lastText: String? {
        for item in items.reversed() { if case .text(_, let s) = item { return s } }
        return nil
    }

    var currentStep: ToolStep? {
        for item in items.reversed() {
            if case .steps(_, let list) = item { return list.last(where: { !$0.done }) }
        }
        return nil
    }
}

extension String {
    var squashed: String { components(separatedBy: .whitespacesAndNewlines).joined() }
}
