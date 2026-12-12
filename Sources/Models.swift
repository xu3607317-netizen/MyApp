import Foundation

struct ToolCall: Codable, Equatable {
    var id: String
    var name: String
    var arguments: String
}

struct ChatMessage: Identifiable, Codable, Equatable {
    var id = UUID()
    var role: String          // "user" | "assistant" | "tool"
    var content: String
    var reasoning: String = ""
    var tag: String? = nil     // 例如 "自检补充"
    var toolCalls: [ToolCall]? = nil
    var toolCallID: String? = nil
}

struct Conversation: Identifiable, Codable {
    var id = UUID()
    var title = "新对话"
    var messages: [ChatMessage] = []
    var updatedAt = Date()
    var repo: String? = nil
}
