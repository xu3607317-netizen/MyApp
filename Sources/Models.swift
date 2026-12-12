import Foundation

struct ChatMessage: Identifiable, Codable, Equatable {
    var id = UUID()
    var role: String          // "user" | "assistant"
    var content: String
    var reasoning: String = ""
    var tag: String? = nil     // 例如 "自检补充"
}

struct Conversation: Identifiable, Codable {
    var id = UUID()
    var title = "新对话"
    var messages: [ChatMessage] = []
    var updatedAt = Date()
}
