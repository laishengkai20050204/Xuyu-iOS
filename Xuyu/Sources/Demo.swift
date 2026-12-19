import Foundation

/// 演示模式：只在模拟器里截图、录屏时用（启动参数 -XuyuDemo）。
enum Demo {
    static let isOn = ProcessInfo.processInfo.arguments.contains("-XuyuDemo")

    static let models = [
        ModelInfo(id: "claude-agent/gpt-6.2-sol", label: "gpt-6.2-sol", group: "Claude Agent · Modelflare",
                  agent: "claude-sdk", isDefault: true),
        ModelInfo(id: "claude-agent/claude-opus-4-6", label: "claude-opus-4-6", group: "Claude Agent · Modelflare",
                  agent: "claude-sdk"),
        ModelInfo(id: "claude-agent/claude-sonnet-5-5", label: "claude-sonnet-5-5", group: "Claude Agent · Modelflare",
                  agent: "claude-sdk")
    ]

    static let question = "帮我讲讲快速排序，再给一段 Swift 代码"

    static let reasoning1 = "用户想了解快速排序。先翻一下笔记里的 408 排序要点，再写一段简洁的 Swift 代码。"
    static let reasoning2 = "已经确认要点：分治思想、基准划分、平均 O(n log n) 与最坏 O(n²)，可以整理成表格和指标卡一起输出。"

    static let answer = """
    **快速排序**的思路很简单：

    - 选一个数当「基准」
    - 比它小的放左边，比它大的放右边
    - 左右两边再各自重复这个过程

    ```swift
    func quickSort(_ a: [Int]) -> [Int] {
        guard a.count > 1, let pivot = a.first else { return a }
        let rest = a.dropFirst()
        return quickSort(rest.filter { $0 < pivot }) + [pivot]
             + quickSort(rest.filter { $0 >= pivot })
    }
    ```

    | 情况 | 时间复杂度 | 说明 |
    | --- | :---: | --- |
    | 平均 | `O(n log n)` | 基准划分较均衡 |
    | 最坏 | `O(n²)` | 序列已有序且选首元素 |
    | 空间 | `O(log n)` | 原地分区递归栈深度 |
    """

    static func sampleConversations() -> [Conversation] {
        let now = Date()
        func conv(_ title: String, _ q: String, _ a: String, hoursAgo: Double) -> Conversation {
            let id = UUID().uuidString
            return Conversation(
                id: id,
                title: title,
                updatedAt: now.addingTimeInterval(-hoursAgo * 3600),
                preview: a,
                messages: [
                    ChatMessage(id: id + "-q", role: .user, content: q),
                    ChatMessage(id: id + "-a", role: .assistant, content: a)
                ],
                loaded: true
            )
        }
        return [
            conv("408 页面置换算法", "LRU 和 Clock 算法有什么区别？",
                 "LRU 淘汰最久没被访问的页面，Clock 用一个访问位近似 LRU，开销更小。", hoursAgo: 2),
            conv("今天的复习计划", "帮我排一下今天的复习", "上午数学二真题，下午 408，晚上政治背诵。", hoursAgo: 30),
            conv("润色自我介绍", "帮我润色一段自我介绍", "好的，这是润色后的版本……", hoursAgo: 24 * 9)
        ]
    }

    static func liveSnapshots() -> [(String, Int, Int, [TraceItem])] {
        let k1 = TraceItem(id: "k1", kind: "thinking", text: reasoning1)
        let s1Run = TraceItem(id: "s1", kind: "step", name: "Read", detail: "~/notes/408.md",
                              input: "{\"file_path\": \"~/notes/408.md\"}", sub: false, result: nil, failed: false, running: true)
        let s1Done = TraceItem(id: "s1", kind: "step", name: "Read", detail: "~/notes/408.md",
                               input: "{\"file_path\": \"~/notes/408.md\"}", sub: false, result: "## 排序\n快速排序：分治……", failed: false, running: false)
        let s2Run = TraceItem(id: "s2", kind: "step", name: "WebSearch", detail: "快速排序 最坏情况",
                              input: "{\"query\": \"快速排序 最坏情况\"}", sub: false, result: nil, failed: false, running: true)
        let s2Done = TraceItem(id: "s2", kind: "step", name: "WebSearch", detail: "快速排序 最坏情况",
                               input: "{\"query\": \"快速排序 最坏情况\"}", sub: false, result: "找到 8 条结果", failed: false, running: false)
        let k2 = TraceItem(id: "k2", kind: "thinking", text: reasoning2)
        return [
            ("正在思考…", 0, 900, [k1]),
            ("正在用 读文件 · ~/notes/408.md", 1, 2100, [k1, s1Run]),
            ("正在用 搜索网页 · 快速排序 最坏情况", 2, 3400, [k1, s1Done, s2Run]),
            ("正在整理回复…", 2, 4900, [k1, s1Done, s2Done, k2]),
        ]
    }

    static func finalReply(id: String) -> ChatMessage {
        let finalTrace = liveSnapshots().last?.3 ?? []
        return ChatMessage(
            id: id,
            role: .assistant,
            content: answer,
            status: "done",
            model: models[0].id,
            cards: [
                ArtifactCard(
                    id: "c_demo",
                    type: "metrics",
                    title: "快速排序核心特征",
                    items: [
                        CardItem(label: "平均复杂度", value: "O(n log n)", tone: "accent"),
                        CardItem(label: "稳定性", value: "不稳定", tone: "neutral"),
                        CardItem(label: "原地排序", value: "支持", tone: "positive")
                    ]
                )
            ],
            trace: finalTrace,
            thinking: reasoning1 + "\n\n" + reasoning2,
            stats: MessageStats(durationMs: 6400, turns: 3, costUsd: 0.0082, model: "gpt-6.2-sol")
        )
    }
}
