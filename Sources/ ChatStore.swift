import SwiftUI

@MainActor
final class ChatStore: ObservableObject {
    @Published var conversations: [Conversation] = []
    @Published var currentID: UUID?
    @Published var isGenerating = false
    @Published var errorText: String?
    @Published var status = ""

    private var task: Task<Void, Never>?
    private let fileURL = FileManager.default
        .urls(for: .documentDirectory, in: .userDomainMask)[0]
        .appendingPathComponent("conversations.json")

    private let continuePrompt = """
    你上一条回答因长度限制被截断了。请紧接着断点继续输出：不要重复已输出的内容，不要任何开场白或总结性前言。\
    如果断点在代码块中间，请直接接着写代码，不要重新输出 ``` 开头。
    """
    private let reviewPrompt = """
    请仔细检查你上面的回答与我的问题：是否有遗漏的要点、错误、未完成的代码，或没有覆盖到的需求？\
    如果没有任何问题，只回复四个字：无需补充。\
    如果有，请只输出需要补充或更正的内容（不要重复已有内容，不要客套话）。
    """

    init() {
        load()
        if conversations.isEmpty { newConversation() }
        else { currentID = conversations.sorted { $0.updatedAt > $1.updatedAt }.first?.id }
    }

    var currentIndex: Int? { conversations.firstIndex { $0.id == currentID } }
    var messages: [ChatMessage] { currentIndex.map { conversations[$0].messages } ?? [] }
    var title: String { currentIndex.map { conversations[$0].title } ?? "AI Code" }

    func newConversation() {
        if let i = currentIndex, conversations[i].messages.isEmpty { return }
        let c = Conversation()
        conversations.insert(c, at: 0)
        currentID = c.id
        errorText = nil
    }

    func select(_ id: UUID) {
        guard !isGenerating else { return }
        currentID = id
        errorText = nil
    }

    func delete(_ id: UUID) {
        if id == currentID { stop() }
        conversations.removeAll { $0.id == id }
        if conversations.isEmpty { newConversation() }
        else if currentID == id || currentIndex == nil {
            currentID = conversations.first?.id
        }
        save()
    }

    func send(_ text: String) {
        let t = text.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !t.isEmpty, !isGenerating, let idx = currentIndex else { return }
        conversations[idx].messages.append(ChatMessage(role: "user", content: t))
        if conversations[idx].messages.count == 1 {
            conversations[idx].title = String(t.prefix(20))
        }
        run()
    }

    /// 重新生成：删掉末尾所有 assistant 消息（包含自检补充），再重新请求
    func regenerate() {
        guard !isGenerating, let idx = currentIndex else { return }
        while conversations[idx].messages.last?.role == "assistant" {
            conversations[idx].messages.removeLast()
        }
        guard conversations[idx].messages.last?.role == "user" else { return }
        run()
    }

    func stop() {
        task?.cancel()
    }

    // MARK: - 生成流程：回答 →（被截断则自动续写）→（可选）自检补充

    private func run() {
        guard let cid = currentID, let idx = currentIndex else { return }
        let history = conversations[idx].messages
        conversations[idx].messages.append(ChatMessage(role: "assistant", content: ""))
        isGenerating = true
        errorText = nil
        status = ""

        let d = UserDefaults.standard
        let autoContinue = d.object(forKey: "autoContinue") as? Bool ?? true
        let maxContinue = d.object(forKey: "maxContinue") as? Int ?? 3
        let selfReview = d.object(forKey: "selfReview") as? Bool ?? true

        task = Task {
            do {
                // 1) 主回答，被 length 截断时自动续写
                var answer = ""
                var round = 0
                while true {
                    var msgs = history
                    if !answer.isEmpty {
                        msgs.append(ChatMessage(role: "assistant", content: answer))
                        msgs.append(ChatMessage(role: "user", content: continuePrompt))
                    }
                    let r = try await streamInto(cid, msgs)
                    answer += r.text
                    if autoContinue, r.finish == "length", round < maxContinue, !Task.isCancelled {
                        round += 1
                        status = "已达长度上限，自动续写（\(round)/\(maxContinue)）…"
                        continue
                    }
                    break
                }

                // 2) 自检：让模型检查有没有遗漏，有则追加一条补充消息
                if selfReview, !Task.isCancelled, !answer.isEmpty {
                    status = "自检中，检查是否有遗漏…"
                    appendMessage(ChatMessage(role: "assistant", content: "", tag: "自检补充"), to: cid)
                    var msgs = history
                    msgs.append(ChatMessage(role: "assistant", content: answer))
                    msgs.append(ChatMessage(role: "user", content: reviewPrompt))
                    let r = try await streamInto(cid, msgs)
                    if !Task.isCancelled, isNoSupplement(r.text) { removeLastMessage(of: cid) }
                }
            } catch is CancellationError {
            } catch {
                if !Task.isCancelled { errorText = error.localizedDescription }
            }
            status = ""
            finish(cid)
        }
    }

    /// 流式请求，把增量写入会话最后一条消息；返回本次文本与 finish_reason
    private func streamInto(_ cid: UUID, _ msgs: [ChatMessage]) async throws -> (text: String, finish: String) {
        var text = ""
        var fin = ""
        for try await d in APIClient.stream(messages: msgs) {
            switch d {
            case .content(let s):
                text += s
                append(d, to: cid)
            case .reasoning:
                append(d, to: cid)
            case .finish(let f):
                fin = f
            }
        }
        return (text, fin)
    }

    private func isNoSupplement(_ s: String) -> Bool {
        let t = s.trimmingCharacters(in: .whitespacesAndNewlines)
        return t.isEmpty || (t.contains("无需补充") && t.count < 40)
    }

    private func appendMessage(_ m: ChatMessage, to cid: UUID) {
        guard let i = conversations.firstIndex(where: { $0.id == cid }) else { return }
        conversations[i].messages.append(m)
    }

    private func removeLastMessage(of cid: UUID) {
        guard let i = conversations.firstIndex(where: { $0.id == cid }),
              !conversations[i].messages.isEmpty else { return }
        conversations[i].messages.removeLast()
    }

    private func append(_ d: Delta, to cid: UUID) {
        guard let i = conversations.firstIndex(where: { $0.id == cid }),
              !conversations[i].messages.isEmpty else { return }
        let last = conversations[i].messages.count - 1
        switch d {
        case .content(let s): conversations[i].messages[last].content += s
        case .reasoning(let s): conversations[i].messages[last].reasoning += s
        case .finish: break
        }
    }

    private func finish(_ cid: UUID) {
        isGenerating = false
        if let i = conversations.firstIndex(where: { $0.id == cid }) {
            if let m = conversations[i].messages.last, m.role == "assistant",
               m.content.isEmpty, m.reasoning.isEmpty {
                conversations[i].messages.removeLast()
            }
            conversations[i].updatedAt = Date()
        }
        save()
    }

    private func save() {
        if let data = try? JSONEncoder().encode(conversations) {
            try? data.write(to: fileURL, options: .atomic)
        }
    }

    private func load() {
        guard let data = try? Data(contentsOf: fileURL),
              let list = try? JSONDecoder().decode([Conversation].self, from: data) else { return }
        conversations = list
    }
}
