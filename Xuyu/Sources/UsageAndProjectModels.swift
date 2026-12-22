import Foundation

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

