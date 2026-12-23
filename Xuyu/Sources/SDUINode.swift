import Foundation

// MARK: - 声明式原生界面（SDUI）数据协议（emit_ui）

struct SDUIChartPoint: Identifiable, Codable, Equatable, Hashable {
    var id: String { "\(group ?? "")|\(x)|\(y)" }
    var x: String
    var y: Double
    var group: String?

    init(x: String, y: Double, group: String? = nil) {
        self.x = x
        self.y = y
        self.group = group
    }

    init(from decoder: Decoder) throws {
        let c = try decoder.container(keyedBy: CodingKeys.self)
        x = (try? c.decodeIfPresent(String.self, forKey: .x)) ?? ""
        y = (try? c.decodeIfPresent(Double.self, forKey: .y)) ?? 0
        group = try? c.decodeIfPresent(String.self, forKey: .group)
    }

    enum CodingKeys: String, CodingKey {
        case x, y, group
    }
}

struct SDUICondition: Codable, Equatable, Hashable {
    var eq: [JSONValue]?
    var neq: [JSONValue]?
    var truthy: String?
    var falsy: String?

    func matches(_ state: [String: JSONValue]) -> Bool {
        if let pair = eq, pair.count == 2, let key = pair[0].stringValue {
            return Self.valuesEqual(state[key] ?? .null, pair[1])
        }
        if let pair = neq, pair.count == 2, let key = pair[0].stringValue {
            return !Self.valuesEqual(state[key] ?? .null, pair[1])
        }
        if let key = truthy, !key.isEmpty {
            return Self.isTruthy(state[key])
        }
        if let key = falsy, !key.isEmpty {
            return !Self.isTruthy(state[key])
        }
        return true
    }

    private static func valuesEqual(_ a: JSONValue, _ b: JSONValue) -> Bool {
        if a == b { return true }
        switch (a, b) {
        case (.number(let x), .string(let s)), (.string(let s), .number(let x)):
            if let y = Double(s.trimmingCharacters(in: .whitespacesAndNewlines)) {
                return x == y
            }
            return false
        case (.bool(let flag), .string(let s)), (.string(let s), .bool(let flag)):
            let low = s.trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
            return (flag && (low == "true" || low == "1")) || (!flag && (low == "false" || low == "0"))
        default:
            return false
        }
    }

    private static func isTruthy(_ v: JSONValue?) -> Bool {
        guard let v else { return false }
        switch v {
        case .null: return false
        case .bool(let b): return b
        case .number(let n): return n != 0
        case .string(let s):
            let t = s.trimmingCharacters(in: .whitespacesAndNewlines)
            return !t.isEmpty && t.lowercased() != "false" && t != "0"
        case .array(let a): return !a.isEmpty
        case .object(let o): return !o.isEmpty
        }
    }
}

struct SDUIAction: Codable, Equatable, Hashable {
    var type: String                // set_state / toggle_state / submit / copy / open_url
    var key: String?
    var patch: [String: JSONValue]?
    var summary: String?
    var text: String?
    var url: String?

    init(type: String,
         key: String? = nil,
         patch: [String: JSONValue]? = nil,
         summary: String? = nil,
         text: String? = nil,
         url: String? = nil) {
        self.type = type
        self.key = key
        self.patch = patch
        self.summary = summary
        self.text = text
        self.url = url
    }

    init(from decoder: Decoder) throws {
        let c = try decoder.container(keyedBy: CodingKeys.self)
        type = (try? c.decodeIfPresent(String.self, forKey: .type)) ?? ""
        key = try? c.decodeIfPresent(String.self, forKey: .key)
        patch = try? c.decodeIfPresent([String: JSONValue].self, forKey: .patch)
        summary = try? c.decodeIfPresent(String.self, forKey: .summary)
        text = try? c.decodeIfPresent(String.self, forKey: .text)
        url = try? c.decodeIfPresent(String.self, forKey: .url)
    }

    enum CodingKeys: String, CodingKey {
        case type, key, patch, summary, text, url
    }
}

/// 宽容解码的声明式原生 UI 节点：未知组件类型自动降级，绝不阻塞整张卡片渲染。
final class SDUINode: Identifiable, Codable, Equatable {
    let id: String
    let type: String
    let when: SDUICondition?

    // 布局属性
    let spacing: String?
    let columns: Int?
    let surface: String?
    let wrap: Bool?
    let children: [SDUINode]?

    // 展示属性
    let title: String?
    let text: String?
    let label: String?
    let value: String?
    let delta: String?
    let detail: String?
    let style: String?
    let tone: String?
    let lines: Int?
    let progressValue: Double?

    // 图表属性
    let kind: String?
    let height: Double?
    let unit: String?
    let series: [SDUIChartPoint]?

    // 交互属性
    let bind: String?
    let options: [String]?
    let multi: Bool?
    let min: Double?
    let max: Double?
    let step: Double?
    let placeholder: String?
    let multiline: Bool?

    // 按钮动作
    let icon: String?
    let action: SDUIAction?

    enum CodingKeys: String, CodingKey {
        case id, type, when
        case spacing, columns, surface, wrap, children
        case title, text, label, value, delta, detail, style, tone, lines
        case kind, height, unit, series
        case bind, options, multi, min, max, step, placeholder, multiline
        case icon, action
    }

    init(from decoder: Decoder) throws {
        let c = try decoder.container(keyedBy: CodingKeys.self)
        id = (try? c.decodeIfPresent(String.self, forKey: .id)) ?? UUID().uuidString
        type = (try? c.decodeIfPresent(String.self, forKey: .type)) ?? "unknown"
        when = try? c.decodeIfPresent(SDUICondition.self, forKey: .when)

        spacing = try? c.decodeIfPresent(String.self, forKey: .spacing)
        columns = try? c.decodeIfPresent(Int.self, forKey: .columns)
        surface = try? c.decodeIfPresent(String.self, forKey: .surface)
        wrap = try? c.decodeIfPresent(Bool.self, forKey: .wrap)
        children = try? c.decodeIfPresent([SDUINode].self, forKey: .children)

        title = try? c.decodeIfPresent(String.self, forKey: .title)
        text = try? c.decodeIfPresent(String.self, forKey: .text)
        label = try? c.decodeIfPresent(String.self, forKey: .label)
        delta = try? c.decodeIfPresent(String.self, forKey: .delta)
        detail = try? c.decodeIfPresent(String.self, forKey: .detail)
        style = try? c.decodeIfPresent(String.self, forKey: .style)
        tone = try? c.decodeIfPresent(String.self, forKey: .tone)
        lines = try? c.decodeIfPresent(Int.self, forKey: .lines)

        // value 在 metric/kv 中为字符串，在 progress 中为 0...1 浮点数
        if let d = try? c.decodeIfPresent(Double.self, forKey: .value) {
            progressValue = d
            value = d.rounded() == d ? "\(Int(d))" : String(format: "%.2f", d)
        } else if let s = try? c.decodeIfPresent(String.self, forKey: .value) {
            value = s
            progressValue = Double(s)
        } else {
            value = nil
            progressValue = nil
        }

        kind = try? c.decodeIfPresent(String.self, forKey: .kind)
        height = try? c.decodeIfPresent(Double.self, forKey: .height)
        unit = try? c.decodeIfPresent(String.self, forKey: .unit)
        series = try? c.decodeIfPresent([SDUIChartPoint].self, forKey: .series)

        bind = try? c.decodeIfPresent(String.self, forKey: .bind)
        options = try? c.decodeIfPresent([String].self, forKey: .options)
        multi = try? c.decodeIfPresent(Bool.self, forKey: .multi)
        min = try? c.decodeIfPresent(Double.self, forKey: .min)
        max = try? c.decodeIfPresent(Double.self, forKey: .max)
        step = try? c.decodeIfPresent(Double.self, forKey: .step)
        placeholder = try? c.decodeIfPresent(String.self, forKey: .placeholder)
        multiline = try? c.decodeIfPresent(Bool.self, forKey: .multiline)

        icon = try? c.decodeIfPresent(String.self, forKey: .icon)
        action = try? c.decodeIfPresent(SDUIAction.self, forKey: .action)
    }

    func encode(to encoder: Encoder) throws {
        var c = encoder.container(keyedBy: CodingKeys.self)
        try c.encode(id, forKey: .id)
        try c.encode(type, forKey: .type)
        try c.encodeIfPresent(when, forKey: .when)
        try c.encodeIfPresent(spacing, forKey: .spacing)
        try c.encodeIfPresent(columns, forKey: .columns)
        try c.encodeIfPresent(surface, forKey: .surface)
        try c.encodeIfPresent(wrap, forKey: .wrap)
        try c.encodeIfPresent(children, forKey: .children)
        try c.encodeIfPresent(title, forKey: .title)
        try c.encodeIfPresent(text, forKey: .text)
        try c.encodeIfPresent(label, forKey: .label)
        if type == "progress", let pv = progressValue {
            try c.encode(pv, forKey: .value)
        } else {
            try c.encodeIfPresent(value, forKey: .value)
        }
        try c.encodeIfPresent(delta, forKey: .delta)
        try c.encodeIfPresent(detail, forKey: .detail)
        try c.encodeIfPresent(style, forKey: .style)
        try c.encodeIfPresent(tone, forKey: .tone)
        try c.encodeIfPresent(lines, forKey: .lines)
        try c.encodeIfPresent(kind, forKey: .kind)
        try c.encodeIfPresent(height, forKey: .height)
        try c.encodeIfPresent(unit, forKey: .unit)
        try c.encodeIfPresent(series, forKey: .series)
        try c.encodeIfPresent(bind, forKey: .bind)
        try c.encodeIfPresent(options, forKey: .options)
        try c.encodeIfPresent(multi, forKey: .multi)
        try c.encodeIfPresent(min, forKey: .min)
        try c.encodeIfPresent(max, forKey: .max)
        try c.encodeIfPresent(step, forKey: .step)
        try c.encodeIfPresent(placeholder, forKey: .placeholder)
        try c.encodeIfPresent(multiline, forKey: .multiline)
        try c.encodeIfPresent(icon, forKey: .icon)
        try c.encodeIfPresent(action, forKey: .action)
    }

    static func == (lhs: SDUINode, rhs: SDUINode) -> Bool {
        lhs.id == rhs.id &&
        lhs.type == rhs.type &&
        lhs.when == rhs.when &&
        lhs.spacing == rhs.spacing &&
        lhs.columns == rhs.columns &&
        lhs.surface == rhs.surface &&
        lhs.wrap == rhs.wrap &&
        lhs.children == rhs.children &&
        lhs.title == rhs.title &&
        lhs.text == rhs.text &&
        lhs.label == rhs.label &&
        lhs.value == rhs.value &&
        lhs.delta == rhs.delta &&
        lhs.detail == rhs.detail &&
        lhs.style == rhs.style &&
        lhs.tone == rhs.tone &&
        lhs.lines == rhs.lines &&
        lhs.progressValue == rhs.progressValue &&
        lhs.kind == rhs.kind &&
        lhs.height == rhs.height &&
        lhs.unit == rhs.unit &&
        lhs.series == rhs.series &&
        lhs.bind == rhs.bind &&
        lhs.options == rhs.options &&
        lhs.multi == rhs.multi &&
        lhs.min == rhs.min &&
        lhs.max == rhs.max &&
        lhs.step == rhs.step &&
        lhs.placeholder == rhs.placeholder &&
        lhs.multiline == rhs.multiline &&
        lhs.icon == rhs.icon &&
        lhs.action == rhs.action
    }
}
