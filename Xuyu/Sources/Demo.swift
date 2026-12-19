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

    static let reasoning = "用户想了解快速排序。先用三句话讲清思路：选基准、分两边、递归。再给一段简短的 Swift 实现，最后用表格对比复杂度。"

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
            return Conversation(id: id, title: title,
                                updatedAt: now.addingTimeInterval(-hoursAgo * 3600),
                                preview: a,
                                messages: [ChatMessage(id: id + "-q", role: .user, content: q),
                                           ChatMessage(id: id + "-a", role: .assistant, content: a)],
                                loaded: true)
        }
        return [
            conv("408 页面置换算法", "LRU 和 Clock 算法有什么区别？",
                 "LRU 淘汰最久没被访问的页面，Clock 用一个访问位近似 LRU，开销更小。", hoursAgo: 2),
            conv("今天的复习计划", "帮我排一下今天的复习", "上午数学二真题，下午 408，晚上政治背诵。", hoursAgo: 30),
            conv("润色自我介绍", "帮我润色一段自我介绍", "好的，这是润色后的版本……", hoursAgo: 24 * 9)
        ]
    }

    static func events() -> AsyncStream<RunEvent> {
        AsyncStream { continuation in
            let task = Task {
                var seq = 0
                func emit(_ type: String, _ fill: (inout RunEvent.Payload) -> Void) {
                    seq += 1
                    var p = RunEvent.Payload()
                    fill(&p)
                    continuation.yield(RunEvent(seq: seq, type: type, data: p))
                }
                func wait(_ s: Double) async { try? await Task.sleep(nanoseconds: UInt64(s * 1_000_000_000)) }

                emit("meta") { $0.text = "🆕 新会话 | 模型 `claude-code` | 思考 high" }
                await wait(0.5)
                for piece in chunks(reasoning, size: 5) {
                    if Task.isCancelled { break }
                    emit("thinking_delta") { $0.block = 0; $0.text = piece }
                    await wait(0.05)
                }
                let steps: [(String, String, String, String)] = [
                    ("Bash", "ls ~/notes", "{\"command\": \"ls ~/notes\"}", "408.md\nmath.md\npolitics.md"),
                    ("Read", "~/notes/408.md", "{\"file_path\": \"~/notes/408.md\"}", "## 排序\n快速排序：分治……"),
                    ("WebSearch", "快速排序 最坏情况", "{\"query\": \"快速排序 最坏情况\"}", "找到 8 条结果")
                ]
                for (i, s) in steps.enumerated() {
                    if Task.isCancelled { break }
                    emit("step") { $0.id = "t\(i)"; $0.name = s.0; $0.detail = s.1; $0.input = s.2 }
                    await wait(0.9)
                    emit("result") { $0.id = "t\(i)"; $0.text = s.3; $0.isError = false }
                    await wait(0.2)
                }
                for piece in chunks(answer, size: 3) {
                    if Task.isCancelled { break }
                    emit("text_delta") { $0.block = 1; $0.text = piece }
                    await wait(0.03)
                }
                emit("meta") { $0.text = "✅ 完成 | 耗时 `9.8s` | 4 轮" }
                emit("content") { $0.text = answer }
                emit("end") { $0.status = Task.isCancelled ? "stopped" : "done" }
                continuation.finish()
            }
            continuation.onTermination = { _ in task.cancel() }
        }
    }

    private static func chunks(_ s: String, size: Int) -> [String] {
        var out: [String] = []
        var cur = ""
        for ch in s {
            cur.append(ch)
            if cur.count >= size {
                out.append(cur)
                cur = ""
            }
        }
        if !cur.isEmpty { out.append(cur) }
        return out
    }
}
