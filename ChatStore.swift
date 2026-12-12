import SwiftUI

@MainActor
final class ChatStore: ObservableObject {
    @Published var conversations: [Conversation] = []
    @Published var currentID: UUID?
    @Published var isGenerating = false
    @Published var errorText: String?
    @Published var status = ""
    /// 仓库内容发生变化时 +1，用于让文件列表、预览等界面刷新
    @Published var repoRevision = 0

    private var task: Task<Void, Never>?
    private let maxSteps = 15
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
    如果有，请直接补充或更正（需要改文件就调用工具），不要重复已有内容，不要客套话。
    """

    init() {
        load()
        if conversations.isEmpty { newConversation() }
        else { currentID = conversations.sorted { $0.updatedAt > $1.updatedAt }.first?.id }
    }

    var currentIndex: Int? { conversations.firstIndex { $0.id == currentID } }
    var messages: [ChatMessage] { currentIndex.map { conversations[$0].messages } ?? [] }
    var title: String { currentIndex.map { conversations[$0].title } ?? "AI Code" }

    var currentRepoName: String {
        if let i = currentIndex, let r = conversations[i].repo, !r.isEmpty { return r }
        return defaultRepoName
    }
    var repo: Repo { Repo(name: currentRepoName) }

    func setRepo(_ name: String) {
        guard let i = currentIndex else { return }
        conversations[i].repo = name
        repoRevision += 1
        save()
    }

    private func index(of cid: UUID) -> Int? {
        conversations.firstIndex { $0.id == cid }
    }

    // MARK: 会话管理

    func newConversation() {
        if let i = currentIndex, conversations[i].messages.isEmpty { return }
        var c = Conversation()
        c.repo = currentRepoName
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

    /// 重新生成：删掉最后一条用户消息之后的所有内容，再重新请求
    func regenerate() {
        guard !isGenerating, let idx = currentIndex else { return }
        while let last = conversations[idx].messages.last, last.role != "user" {
            conversations[idx].messages.removeLast()
        }
        guard conversations[idx].messages.last?.role == "user" else { return }
        run()
    }

    func stop() {
        task?.cancel()
        CodeRunner.shared.cancelRunning()
    }

    // MARK: 生成流程：智能体循环（回答 / 调用工具 / 续写）→（可选）自检补充

    private func run() {
        guard let cid = currentID, currentIndex != nil else { return }
        isGenerating = true
        errorText = nil
        status = ""

        let d = UserDefaults.standard
        let selfReview = d.object(forKey: "selfReview") as? Bool ?? true

        task = Task {
            do {
                _ = try await agentLoop(cid, hiddenPrompt: nil, tag: nil)
                if selfReview, !Task.isCancelled, lastAssistantHasContent(cid) {
                    status = "自检中，检查是否有遗漏…"
                    let start = try await agentLoop(cid, hiddenPrompt: reviewPrompt, tag: "自检补充")
                    if !Task.isCancelled { dropIfNoSupplement(cid, from: start) }
                }
            } catch is CancellationError {
            } catch {
                if !Task.isCancelled { errorText = error.localizedDescription }
            }
            status = ""
            finish(cid)
        }
    }

    /// 一轮完整的“请求 → 执行工具 → 再请求”，直到模型不再调用工具。返回本轮产生的消息的起始下标。
    private func agentLoop(_ cid: UUID, hiddenPrompt: String?, tag: String?) async throws -> Int {
        let d = UserDefaults.standard
        let toolsOn = d.object(forKey: "toolsEnabled") as? Bool ?? true
        let autoContinue = d.object(forKey: "autoContinue") as? Bool ?? true
        let maxContinue = d.object(forKey: "maxContinue") as? Int ?? 3
        let tools: [[String: Any]]? = toolsOn ? ToolDefs.schema() : nil

        guard let startIdx = index(of: cid) else { return 0 }
        let baseCount = conversations[startIdx].messages.count
        let repoName = conversations[startIdx].repo ?? defaultRepoName
        let executor = ToolExecutor(repo: Repo(name: repoName)) { [weak self] in
            self?.repoRevision += 1
        }

        var continuing = false
        var contRound = 0
        var steps = 0

        while true {
            try Task.checkCancellation()
            guard let i = index(of: cid) else { break }

            if !continuing {
                steps += 1
                if steps > maxSteps {
                    errorText = "已达到最大工具调用轮数（\(maxSteps)），已停止。"
                    break
                }
                conversations[i].messages.append(
                    ChatMessage(role: "assistant", content: "", tag: steps == 1 ? tag : nil))
            }

            // 组装发给 API 的消息：已有历史 +（隐藏提示）+ 本轮已产生的消息
            let all = conversations[i].messages
            var msgs = Array(all[0..<baseCount])
            if let h = hiddenPrompt { msgs.append(ChatMessage(role: "user", content: h)) }
            let produced = Array(all[baseCount..<all.count])
            if continuing {
                msgs += produced
                msgs.append(ChatMessage(role: "user", content: continuePrompt))
            } else {
                msgs += produced.dropLast()
            }

            let r = try await streamInto(cid, msgs, tools: tools)
            continuing = false

            guard let j = index(of: cid), let lastIdx = conversations[j].messages.indices.last else { break }

            // 补全缺失的 tool_call id
            if var calls = conversations[j].messages[lastIdx].toolCalls, !calls.isEmpty {
                for k in calls.indices where calls[k].id.isEmpty {
                    calls[k].id = "call_" + String(UUID().uuidString.prefix(8))
                }
                conversations[j].messages[lastIdx].toolCalls = calls
            }
            let calls = conversations[j].messages[lastIdx].toolCalls ?? []

            if !calls.isEmpty {
                for call in calls {
                    try Task.checkCancellation()
                    status = "执行：" + toolInfo(call).title + "…"
                    let out = await executor.run(call)
                    if let k = index(of: cid) {
                        conversations[k].messages.append(
                            ChatMessage(role: "tool", content: out, toolCallID: call.id))
                    }
                }
                status = ""
                continue
            }

            if autoContinue, r.finish == "length", contRound < maxContinue, !Task.isCancelled {
                contRound += 1
                continuing = true
                status = "已达长度上限，自动续写（\(contRound)/\(maxContinue)）…"
                continue
            }
            break
        }
        return baseCount
    }

    /// 流式请求，把增量写入会话最后一条消息；返回本次文本与 finish_reason
    private func streamInto(_ cid: UUID, _ msgs: [ChatMessage],
                            tools: [[String: Any]]?) async throws -> (text: String, finish: String) {
        var text = ""
        var fin = ""
        for try await d in APIClient.stream(messages: msgs, tools: tools) {
            switch d {
            case .content(let s):
                text += s
                append(d, to: cid)
            case .reasoning, .toolCall:
                append(d, to: cid)
            case .finish(let f):
                fin = f
            }
        }
        return (text, fin)
    }

    private func append(_ d: Delta, to cid: UUID) {
        guard let i = index(of: cid), !conversations[i].messages.isEmpty else { return }
        let last = conversations[i].messages.count - 1
        switch d {
        case .content(let s):
            conversations[i].messages[last].content += s
        case .reasoning(let s):
            conversations[i].messages[last].reasoning += s
        case .toolCall(let rawIndex, let id, let name, let args):
            let idx = min(max(rawIndex, 0), 16)
            var calls = conversations[i].messages[last].toolCalls ?? []
            while calls.count <= idx { calls.append(ToolCall(id: "", name: "", arguments: "")) }
            if let id = id, !id.isEmpty { calls[idx].id = id }
            if let name = name, !name.isEmpty, calls[idx].name.isEmpty { calls[idx].name = name }
            calls[idx].arguments += args
            conversations[i].messages[last].toolCalls = calls
        case .finish:
            break
        }
    }

    private func lastAssistantHasContent(_ cid: UUID) -> Bool {
        guard let i = index(of: cid), let m = conversations[i].messages.last else { return false }
        return m.role == "assistant" && !m.content.isEmpty
    }

    private func isNoSupplement(_ s: String) -> Bool {
        let t = s.trimmingCharacters(in: .whitespacesAndNewlines)
        return t.isEmpty || (t.contains("无需补充") && t.count < 40)
    }

    /// 自检结果如果只是“无需补充”，就把这轮产生的消息整体丢弃
    private func dropIfNoSupplement(_ cid: UUID, from start: Int) {
        guard let i = index(of: cid), start < conversations[i].messages.count else { return }
        let produced = conversations[i].messages[start...]
        let onlyText = produced.allSatisfy { $0.role == "assistant" && ($0.toolCalls ?? []).isEmpty }
        guard onlyText else { return }
        let text = produced.map { $0.content }.joined()
        if isNoSupplement(text) {
            conversations[i].messages.removeSubrange(start...)
        }
    }

    /// 被中断时，给没有结果的工具调用补上结果，避免下次请求因 tool_calls 不完整而报错
    private func repairToolResults(_ i: Int) {
        var msgs = conversations[i].messages
        guard let ai = msgs.lastIndex(where: { $0.role == "assistant" && !($0.toolCalls ?? []).isEmpty }) else { return }
        var done = Set<String>()
        for m in msgs[(ai + 1)...] where m.role == "tool" {
            if let id = m.toolCallID { done.insert(id) }
        }
        for c in msgs[ai].toolCalls ?? [] where !done.contains(c.id) {
            msgs.append(ChatMessage(role: "tool", content: "错误：调用已取消或未执行。", toolCallID: c.id))
        }
        conversations[i].messages = msgs
    }

    private func finish(_ cid: UUID) {
        isGenerating = false
        if let i = index(of: cid) {
            repairToolResults(i)
            if let m = conversations[i].messages.last, m.role == "assistant",
               m.content.isEmpty, m.reasoning.isEmpty, (m.toolCalls ?? []).isEmpty {
                conversations[i].messages.removeLast()
            }
            conversations[i].updatedAt = Date()
        }
        repoRevision += 1
        save()
    }

    // MARK: 持久化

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
