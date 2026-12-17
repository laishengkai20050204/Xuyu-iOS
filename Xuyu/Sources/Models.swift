import Foundation

struct ChatMessage: Identifiable, Codable, Equatable {
    enum Role: String, Codable {
        case system, user, assistant
    }

    var id: UUID = UUID()
    var role: Role
    var content: String
    var reasoning: String? = nil
    var date: Date = Date()
    var errorText: String? = nil
}

struct Conversation: Identifiable, Codable, Equatable {
    static let defaultTitle = "新对话"

    var id: UUID = UUID()
    var title: String = Conversation.defaultTitle
    var messages: [ChatMessage] = []
    var updatedAt: Date = Date()
}
