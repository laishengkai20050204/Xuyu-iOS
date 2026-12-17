import Foundation
import SwiftUI

/// 对话都存在絮语后端上，回复也在服务器上跑：关掉 App 回复照样继续，回来接着看。
/// 本机只留一份缓存，打开时先显示缓存，再和服务器对一遍。
@MainActor
final class ChatStore: ObservableObject {
    enum Phase: Equatable {
        case idle, thinking, writing
    }

    @Published private(set) var conversations: [Conversation] = []
    @Published var currentID: String?
    @Published private(set) var syncError: String?

    /// 正在订阅的回复（run id → 任务）
    private var streams: [String: (token: UUID, task: Task<Void, Never>)] = [:]
    /// 按了停止、服务器还没确认的回复
    @Published private(set) var stopping: Set<String> = []
    /// 刚在本机建好、服务器还没确认的对话
    private var pending: Set<String> = []
    private var config: APIConfig?
    private var active = true
    private var saveTask: Task<Void, Never>?

    private let fileURL: URL = {
        let dir = FileManager.default.urls(for: .documentDirectory, in: .userDomainMask)[0]
        return dir.appendingPathComponent("conversations-v2.json")
    }()

    init() {
        if Demo.isOn {
            conversations = Demo.sampleConversations()
        } else {
            loadCache()
        }
    }

    var current: Conversation? {
        guard let currentID else { return nil }
        return conversations.first { $0.id == currentID }
    }

    var sorted: [Conversation] {
        conversations.sorted { $0.updatedAt > $1.updatedAt }
    }

    /// 当前对话里还在跑（或排队）的那条回复
    private var activeReply: ChatMessage? {
        current?.messages.last { $0.role == .assistant && $0.isActive }
    }

    var isStreaming: Bool { activeReply != nil }

    var phase: Phase {
        guard let m = activeReply else { return .idle }
        return m.events.contains { $0.type == "text_delta" || $0.type == "text" } ? .writing : .thinking
    }

    /// 顶部状态条上的一句话
    var activity: String? {
        guard let m = activeReply else { return nil }
        if m.status == "queued" { return "排队中…" }
        let t = Timeline(events: m.events)
        if stopping.contains(m.id) || (t.note ?? "").contains("正在停止") { return "正在停止…" }
        if let step = t.currentStep { return "正在用 \(ToolStyle.label(step.name))…" }
        return phase == .writing ? "正在回复…" : "正在思考…"
    }

    // MARK: 和服务器同步

    /// 设置变了、App 回到前台时调用：刷新列表，重新接上还在跑的回复。
    func connect(_ config: APIConfig) {
        self.config = config
        guard !Demo.isOn, config.hasAccessCode else { return }
        Task {
            await refreshList()
            if let id = currentID { await reload(id) }
        }
    }

    func setActive(_ isActive: Bool) {
        active = isActive
        if isActive {
            if let config { connect(config) }
        } else {
            // 后台时系统会掐断连接；回到前台再从断开的地方接着读
            for s in streams.values { s.task.cancel() }
            streams.removeAll()
            save()
        }
    }

    func refreshList() async {
        guard !Demo.isOn, let config, config.hasAccessCode else { return }
        do {
            let list = try await BackendAPI.listConversations(config: config)
            var merged: [Conversation] = []
            for var s in list {
                if let old = conversations.first(where: { $0.id == s.id }) {
                    s.messages = old.messages
                    s.loaded = old.loaded
                    // 服务器说还在跑但本地没有接上：详情可能已经旧了
                    if s.running != old.running || s.updatedAt > old.updatedAt { s.loaded = false }
                }
                merged.append(s)
            }
            for c in conversations where pending.contains(c.id) && !merged.contains(where: { $0.id == c.id }) {
                merged.append(c)
            }
            conversations = merged
            if let id = currentID, !conversations.contains(where: { $0.id == id }) { currentID = nil }
            syncError = nil
            save()
        } catch {
            syncError = error.localizedDescription
        }
    }

    /// 从服务器重新读一个对话，并接上里面还在跑的回复。
    func reload(_ id: String) async {
        guard !Demo.isOn, let config, config.hasAccessCode, !pending.contains(id) else { return }
        do {
            let fresh = try await BackendAPI.conversation(id, config: config)
            guard let i = index(of: id) else { return }
            var c = fresh
            // 本地事件比服务器快照新的话（正在订阅），保留本地的
            for (j, m) in c.messages.enumerated() {
                if let old = conversations[i].messages.first(where: { $0.id == m.id }), old.lastSeq > m.lastSeq {
                    c.messages[j] = old
                }
            }
            conversations[i] = c
            syncError = nil
            attachActive(in: id)
            save()
        } catch APIError.http(404, _) {
            conversations.removeAll { $0.id == id }
            if currentID == id { currentID = nil }
        } catch {
            syncError = error.localizedDescription
        }
    }

    private func attachActive(in convID: String) {
        guard let c = conversations.first(where: { $0.id == convID }) else { return }
        for m in c.messages where m.role == .assistant && m.isActive {
            if let run = m.runID { attach(run: run, message: m.id, in: convID) }
        }
    }

    private func attach(run: String, message: String, in convID: String) {
        guard streams[run] == nil, active, let config else { return }
        let token = UUID()
        let task = Task { [weak self] in
            var delay: UInt64 = 1_000_000_000
            while !Task.isCancelled {
                guard let self else { return }
                let after = self.message(message, in: convID)?.lastSeq ?? 0
                do {
                    for try await e in BackendAPI.events(runID: run, after: after, config: config) {
                        self.apply([e], to: message, in: convID)
                        delay = 1_000_000_000
                    }
                } catch is CancellationError {
                    break
                } catch let e as URLError where e.code == .cancelled {
                    break
                } catch APIError.http(404, _) {
                    break
                } catch {
                    // 断线：稍等再接，从读到的最后一条往后
                }
                if Task.isCancelled { break }
                guard let m = self.message(message, in: convID), m.isActive else { break }
                try? await Task.sleep(nanoseconds: delay)
                delay = min(delay * 2, 8_000_000_000)
            }
            if self?.streams[run]?.token == token { self?.streams[run] = nil }
            if !Task.isCancelled {
                self?.stopping.remove(message)
                await self?.finished(convID)
            }
        }
        streams[run] = (token, task)
    }

    /// 一条回复结束：再读一次对话，拿到最后的文字，并接上排队的下一条。
    private func finished(_ convID: String) async {
        Haptics.soft()
        if Demo.isOn { return }
        await reload(convID)
        if let i = index(of: convID) {
            conversations[i].running = conversations[i].messages.contains { $0.isActive }
        }
    }

    private func apply(_ events: [RunEvent], to messageID: String, in convID: String) {
        guard let i = index(of: convID),
              let j = conversations[i].messages.firstIndex(where: { $0.id == messageID }) else { return }
        conversations[i].messages[j].merge(events)
        let m = conversations[i].messages[j]
        if !m.isActive {
            conversations[i].running = conversations[i].messages.contains { $0.isActive }
            conversations[i].updatedAt = Date()
            if !m.content.isEmpty { conversations[i].preview = String(m.content.hiddenStripped.prefix(120)) }
            save()
        }
    }

    private func message(_ id: String, in convID: String) -> ChatMessage? {
        conversations.first { $0.id == convID }?.messages.first { $0.id == id }
    }

    // MARK: 对话

    func startNewConversation() {
        currentID = nil
    }

    func select(_ id: String) {
        currentID = id
        if let c = current, !c.loaded || c.running {
            Task { await reload(id) }
        }
    }

    func delete(_ id: String) {
        for m in conversations.first(where: { $0.id == id })?.messages ?? [] {
            if let r = m.runID { streams[r]?.task.cancel(); streams[r] = nil }
        }
        conversations.removeAll { $0.id == id }
        if currentID == id { currentID = nil }
        save()
        guard !Demo.isOn, let config, !pending.contains(id) else { return }
        Task { try? await BackendAPI.delete(id, config: config) }
    }

    func rename(_ id: String, to title: String) {
        guard let i = index(of: id) else { return }
        let t = title.trimmingCharacters(in: .whitespacesAndNewlines)
        conversations[i].title = t.isEmpty ? Conversation.defaultTitle : t
        save()
        guard !Demo.isOn, let config else { return }
        let newTitle = conversations[i].title
        Task { try? await BackendAPI.rename(id, to: newTitle, config: config) }
    }

    // MARK: 发送、停止

    /// 发出去就交给服务器；正在回复时再发，会排在后面接着处理。
    func send(_ text: String, config: APIConfig) {
        let text = text.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !text.isEmpty else { return }
        self.config = config

        let convID: String
        if let id = currentID, index(of: id) != nil {
            convID = id
        } else {
            var conv = Conversation(id: UUID().uuidString.lowercased())
            conv.title = String(text.replacingOccurrences(of: "\n", with: " ").prefix(24))
            conv.loaded = true
            conversations.append(conv)
            pending.insert(conv.id)
            convID = conv.id
            currentID = conv.id
        }
        guard let i = index(of: convID) else { return }
        let userTemp = ChatMessage(id: "local-" + UUID().uuidString, role: .user, content: text)
        let replyTemp = ChatMessage(id: "local-" + UUID().uuidString, role: .assistant, content: "",
                                    status: isStreaming ? "queued" : "running",
                                    model: config.model)
        conversations[i].messages.append(userTemp)
        conversations[i].messages.append(replyTemp)
        conversations[i].updatedAt = Date()
        conversations[i].running = true
        conversations[i].preview = text

        if Demo.isOn {
            runDemo(reply: replyTemp.id, in: convID)
            return
        }
        guard config.isComplete else {
            fail(replyTemp.id, in: convID, APIError.notConfigured.localizedDescription)
            return
        }
        Task {
            do {
                let r = try await BackendAPI.send(text, conversationID: convID, config: config)
                pending.remove(convID)
                guard let i = index(of: convID) else {
                    // 发送途中删掉了这个对话
                    try? await BackendAPI.delete(convID, config: config)
                    return
                }
                var msgs = conversations[i].messages
                if let a = msgs.firstIndex(where: { $0.id == userTemp.id }) { msgs[a] = r.user }
                if let b = msgs.firstIndex(where: { $0.id == replyTemp.id }) { msgs[b] = r.assistant }
                conversations[i].messages = msgs
                let localTitle = conversations[i].title
                conversations[i].title = r.conversation.title.isEmpty ? localTitle : r.conversation.title
                conversations[i].model = r.conversation.model
                if let run = r.assistant.runID { attach(run: run, message: r.assistant.id, in: convID) }
                save()
            } catch {
                fail(replyTemp.id, in: convID, error.localizedDescription)
            }
        }
    }

    func stop() {
        guard let c = current else { return }
        Haptics.tap()
        for m in c.messages where m.role == .assistant && m.isActive {
            if Demo.isOn {
                demoTask?.cancel()
                var e = RunEvent.Payload()
                e.status = "stopped"
                apply([RunEvent(seq: m.lastSeq + 1, type: "end", data: e)], to: m.id, in: c.id)
                continue
            }
            guard let run = m.runID, let config else { continue }
            stopping.insert(m.id)
            Task { try? await BackendAPI.stop(runID: run, config: config) }
        }
    }

    private func fail(_ messageID: String, in convID: String, _ text: String) {
        var e = RunEvent.Payload()
        e.status = "error"
        e.errorText = text
        let seq = (message(messageID, in: convID)?.lastSeq ?? 0) + 1
        apply([RunEvent(seq: seq, type: "end", data: e)], to: messageID, in: convID)
    }

    // MARK: 演示模式

    private var demoTask: Task<Void, Never>?

    private func runDemo(reply: String, in convID: String) {
        demoTask = Task { [weak self] in
            for await e in Demo.events() {
                self?.apply([e], to: reply, in: convID)
            }
            await self?.finished(convID)
        }
    }

    // MARK: 存取

    private func index(of id: String) -> Int? {
        conversations.firstIndex { $0.id == id }
    }

    private func loadCache() {
        guard let data = try? Data(contentsOf: fileURL),
              let list = try? JSONDecoder().decode([Conversation].self, from: data) else { return }
        // 缓存里的状态可能已经过时，打开对话时会再向服务器确认
        conversations = list.map { c in
            var c = c
            c.loaded = false
            c.messages.removeAll { $0.id.hasPrefix("local-") }
            return c
        }
    }

    private func save() {
        guard !Demo.isOn else { return }
        saveTask?.cancel()
        let snapshot = conversations.filter { !pending.contains($0.id) }
        let url = fileURL
        saveTask = Task.detached(priority: .utility) {
            try? await Task.sleep(nanoseconds: 300_000_000)
            if Task.isCancelled { return }
            if let data = try? JSONEncoder().encode(snapshot) {
                try? data.write(to: url, options: .atomic)
            }
        }
    }
}
