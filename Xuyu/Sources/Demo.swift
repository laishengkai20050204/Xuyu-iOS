import Foundation

/// 演示模式：只在模拟器里截图、录屏时用（启动参数 -XuyuDemo）。
/// 不联网，不读写真实设置，回复是写好的示例内容，用来检查界面和动效。
enum Demo {
    static let isOn = ProcessInfo.processInfo.arguments.contains("-XuyuDemo")

    static let models = ["claude-code", "atomic-agent", "agy-agent"]

    static let question = "帮我讲讲快速排序，再给一段 Swift 代码"

    static let reasoning = "用户想了解快速排序。先用三句话讲清思路：选基准、分两边、递归。再给一段简短的 Swift 实现，最后说一下复杂度。"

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

    平均时间复杂度是 `O(n log n)`，最坏情况是 `O(n²)`。
    """

    /// 历史页里放几条示例对话。
    static func sampleConversations() -> [Conversation] {
        let now = Date()
        func conv(_ title: String, _ q: String, _ a: String, hoursAgo: Double) -> Conversation {
            Conversation(title: title,
                         messages: [ChatMessage(role: .user, content: q),
                                    ChatMessage(role: .assistant, content: a)],
                         updatedAt: now.addingTimeInterval(-hoursAgo * 3600))
        }
        return [
            conv("408 页面置换算法", "LRU 和 Clock 算法有什么区别？",
                 "LRU 淘汰最久没被访问的页面，Clock 用一个访问位近似 LRU，开销更小。", hoursAgo: 2),
            conv("今天的复习计划", "帮我排一下今天的复习", "上午数学二真题，下午 408，晚上政治背诵。", hoursAgo: 30),
            conv("润色自我介绍", "帮我润色一段自我介绍", "好的，这是润色后的版本……", hoursAgo: 24 * 9)
        ]
    }

    /// 假的流式回复：先吐思考过程，停一下，再一点点吐正文。
    static func stream() -> AsyncThrowingStream<StreamDelta, Error> {
        AsyncThrowingStream { continuation in
            let task = Task {
                try? await Task.sleep(nanoseconds: 600_000_000)
                for piece in chunks(reasoning, size: 4) {
                    if Task.isCancelled { break }
                    continuation.yield(.reasoning(piece))
                    try? await Task.sleep(nanoseconds: 60_000_000)
                }
                try? await Task.sleep(nanoseconds: 1_000_000_000)
                for piece in chunks(answer, size: 3) {
                    if Task.isCancelled { break }
                    continuation.yield(.content(piece))
                    try? await Task.sleep(nanoseconds: 40_000_000)
                }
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
