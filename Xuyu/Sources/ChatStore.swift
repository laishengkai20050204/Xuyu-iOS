import Foundation
import SwiftUI

/// 所有对话，保存在 App 的文档目录里（只在本机）。
@MainActor
final class ChatStore: ObservableObject {
    enum Phase: Equatable {
        case idle, thinking, writing
    }

    @Published private(set) var conversations: [Conversation] = []
    @Published var currentID: UUID?
    @Published private(set) var phase: Phase = .idle
    @Published private(set) var streamingConversationID: UUID?

    private var streamTask: Task<Void, Never>?

    private let fileURL: URL = {
        let dir = FileManager.default.urls(for: .documentDirectory, in: .userDomainMask)[0]
        return dir.appendingPathComponent("conversations.json")
    }()

    init() {
        if Demo.isOn {
            conversations = Demo.sampleConversations()
        } else {
            load()
        }
    }

    var current: Conversation? {
        guard let currentID else { return nil }
        return conversations.first { $0.id == currentID }
    }

    var sorted: [Conversation] {
        conversations.sorted { $0.updatedAt > $1.updatedAt }
    }

    var isStreaming: Bool { phase != .idle }

    // MARK: 对话

    func startNewConversation() {
        currentID = nil
    }

    func select(_ id: UUID) {
        currentID = id
    }

    func delete(_ id: UUID) {
        if streamingConversationID == id { stop() }
        conversations.removeAll { $0.id == id }
        if currentID == id { currentID = nil }
        save()
    }

    func rename(_ id: UUID, to title: String) {
        guard let i = index(of: id) else { return }
        let t = title.trimmingCharacters(in: .whitespacesAndNewlines)
        conversations[i].title = t.isEmpty ? Conversation.defaultTitle : t
        save()
    }

    func deleteMessage(_ messageID: UUID) {
        guard let id = currentID, let i = index(of: id) else { return }
        conversations[i].messages.removeAll { $0.id == messageID }
        save()
    }

    // MARK: 发送

    func send(_ text: String, config: APIConfig) {
        let text = text.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !text.isEmpty, !isStreaming else { return }

        let convID: UUID
        if let id = currentID, index(of: id) != nil {
            convID = id
        } else {
            let conv = Conversation()
            conversations.append(conv)
            convID = conv.id
            currentID = conv.id
        }
        guard let i = index(of: convID) else { return }
        conversations[i].messages.append(ChatMessage(role: .user, content: text))
        if conversations[i].title == Conversation.defaultTitle {
            let oneLine = text.replacingOccurrences(of: "\n", with: " ")
            conversations[i].title = String(oneLine.prefix(24))
        }
        conversations[i].updatedAt = Date()
        startReply(in: convID, config: config)
    }

    func regenerate(config: APIConfig) {
        guard !isStreaming, let id = currentID, let i = index(of: id) else { return }
        if conversations[i].messages.last?.role == .assistant {
            conversations[i].messages.removeLast()
        }
        guard conversations[i].messages.last?.role == .user else { return }
        startReply(in: id, config: config)
    }

    func stop() {
        streamTask?.cancel()
    }

    private func startReply(in convID: UUID, config: APIConfig) {
        guard let i = index(of: convID) else { return }
        let history = conversations[i].messages.filter { $0.errorText == nil && !$0.content.isEmpty }
        let reply = ChatMessage(role: .assistant, content: "")
        conversations[i].messages.append(reply)
        let replyID = reply.id

        phase = .thinking
        streamingConversationID = convID
        save()

        streamTask = Task { [weak self] in
            var failure: String?
            do {
                for try await delta in ChatAPI.stream(messages: history, config: config) {
                    guard let self else { return }
                    self.apply(delta, to: replyID, in: convID)
                }
            } catch is CancellationError {
            } catch let e as URLError where e.code == .cancelled {
            } catch {
                failure = error.localizedDescription
            }
            self?.finishReply(replyID, in: convID, failure: failure)
        }
    }

    private func apply(_ delta: StreamDelta, to messageID: UUID, in convID: UUID) {
        guard let i = index(of: convID),
              let j = conversations[i].messages.firstIndex(where: { $0.id == messageID }) else { return }
        switch delta {
        case .content(let t):
            conversations[i].messages[j].content += t
            if phase != .writing { phase = .writing }
        case .reasoning(let t):
            conversations[i].messages[j].reasoning = (conversations[i].messages[j].reasoning ?? "") + t
        }
    }

    private func finishReply(_ messageID: UUID, in convID: UUID, failure: String?) {
        if let i = index(of: convID),
           let j = conversations[i].messages.firstIndex(where: { $0.id == messageID }) {
            var m = conversations[i].messages[j]
            if let failure {
                m.errorText = failure
            } else if m.content.isEmpty {
                if Task.isCancelled || streamTask?.isCancelled == true {
                    m.content = "（已停止）"
                } else {
                    m.errorText = APIError.empty.localizedDescription
                }
            }
            conversations[i].messages[j] = m
            conversations[i].updatedAt = Date()
        }
        phase = .idle
        streamingConversationID = nil
        streamTask = nil
        save()
    }

    // MARK: 存取

    private func index(of id: UUID) -> Int? {
        conversations.firstIndex { $0.id == id }
    }

    private func load() {
        guard let data = try? Data(contentsOf: fileURL),
              let list = try? JSONDecoder().decode([Conversation].self, from: data) else { return }
        conversations = list
    }

    private func save() {
        let snapshot = conversations
        let url = fileURL
        Task.detached(priority: .utility) {
            if let data = try? JSONEncoder().encode(snapshot) {
                try? data.write(to: url, options: .atomic)
            }
        }
    }
}
