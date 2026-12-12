import Foundation

enum Delta {
    case content(String)
    case reasoning(String)
    case toolCall(index: Int, id: String?, name: String?, args: String)
    case finish(String)      // finish_reason: stop / length / tool_calls ...
}

enum APIError: LocalizedError {
    case noKey, badURL, http(Int, String)
    var errorDescription: String? {
        switch self {
        case .noKey: return "请先在设置中填写 API Key"
        case .badURL: return "Base URL 无效"
        case .http(let code, let body): return "请求失败 (\(code)): \(body.prefix(300))"
        }
    }
}

/// OpenAI 兼容的 /chat/completions 流式接口（DeepSeek、OpenAI、硅基流动、OpenRouter 等都适用）
enum APIClient {

    private static func validArgs(_ s: String) -> String {
        let t = s.trimmingCharacters(in: .whitespacesAndNewlines)
        if t.isEmpty { return "{}" }
        if let d = t.data(using: .utf8), (try? JSONSerialization.jsonObject(with: d)) != nil {
            return t
        }
        return "{}"
    }

    static func buildMessages(_ messages: [ChatMessage], system: String) -> [[String: Any]] {
        var msgs: [[String: Any]] = []
        if !system.isEmpty { msgs.append(["role": "system", "content": system]) }
        for m in messages {
            if m.role == "tool" {
                msgs.append([
                    "role": "tool",
                    "tool_call_id": m.toolCallID ?? "",
                    "content": m.content.isEmpty ? "(无输出)" : m.content
                ])
                continue
            }
            if m.role == "assistant", let calls = m.toolCalls, !calls.isEmpty {
                var arr: [[String: Any]] = []
                for c in calls {
                    let fn: [String: Any] = ["name": c.name, "arguments": validArgs(c.arguments)]
                    arr.append(["id": c.id, "type": "function", "function": fn])
                }
                msgs.append(["role": "assistant", "content": m.content, "tool_calls": arr])
                continue
            }
            if m.content.isEmpty { continue }
            // 合并相邻同角色的普通消息（例如“回答”+“自检补充”）
            if let last = msgs.last,
               (last["role"] as? String) == m.role,
               m.role != "system",
               last["tool_calls"] == nil {
                let old = (last["content"] as? String) ?? ""
                msgs[msgs.count - 1]["content"] = old + "\n\n" + m.content
            } else {
                msgs.append(["role": m.role, "content": m.content])
            }
        }
        return msgs
    }

    static func stream(messages: [ChatMessage], tools: [[String: Any]]? = nil) -> AsyncThrowingStream<Delta, Error> {
        AsyncThrowingStream { cont in
            let task = Task {
                do {
                    let d = UserDefaults.standard
                    let base = (d.string(forKey: "baseURL") ?? "https://api.deepseek.com")
                        .trimmingCharacters(in: .whitespacesAndNewlines)
                    let key = (d.string(forKey: "apiKey") ?? "").trimmingCharacters(in: .whitespacesAndNewlines)
                    let model = (d.string(forKey: "model") ?? "deepseek-chat")
                        .trimmingCharacters(in: .whitespacesAndNewlines)
                    var sys = d.string(forKey: "systemPrompt") ?? ""
                    let temp = d.object(forKey: "temperature") as? Double ?? 0.7
                    var maxTokens = d.object(forKey: "maxTokens") as? Int ?? 0

                    guard !key.isEmpty else { throw APIError.noKey }
                    var b = base
                    while b.hasSuffix("/") { b.removeLast() }
                    guard let url = URL(string: b + "/chat/completions") else { throw APIError.badURL }

                    if tools != nil {
                        sys = sys.isEmpty ? ToolPrompt.text : sys + "\n\n" + ToolPrompt.text
                        // 写文件的工具调用通常很长，默认的 4096 容易被截断
                        if maxTokens == 0 && !model.contains("reasoner") { maxTokens = 8192 }
                    }

                    var body: [String: Any] = [
                        "model": model,
                        "messages": buildMessages(messages, system: sys),
                        "stream": true
                    ]
                    if !model.contains("reasoner") { body["temperature"] = temp }
                    if maxTokens > 0 { body["max_tokens"] = maxTokens }
                    if let tools = tools { body["tools"] = tools }

                    var req = URLRequest(url: url)
                    req.httpMethod = "POST"
                    req.timeoutInterval = 180
                    req.setValue("application/json", forHTTPHeaderField: "Content-Type")
                    req.setValue("Bearer \(key)", forHTTPHeaderField: "Authorization")
                    req.httpBody = try JSONSerialization.data(withJSONObject: body)

                    let (bytes, resp) = try await URLSession.shared.bytes(for: req)
                    if let h = resp as? HTTPURLResponse, h.statusCode != 200 {
                        var text = ""
                        for try await line in bytes.lines { text += line }
                        throw APIError.http(h.statusCode, text)
                    }

                    for try await line in bytes.lines {
                        guard line.hasPrefix("data:") else { continue }
                        let payload = line.dropFirst(5).trimmingCharacters(in: .whitespaces)
                        if payload == "[DONE]" { break }
                        guard let data = payload.data(using: .utf8),
                              let obj = try? JSONSerialization.jsonObject(with: data) as? [String: Any],
                              let choices = obj["choices"] as? [[String: Any]],
                              let choice = choices.first else { continue }
                        if let delta = choice["delta"] as? [String: Any] {
                            if let r = delta["reasoning_content"] as? String, !r.isEmpty {
                                cont.yield(.reasoning(r))
                            }
                            if let c = delta["content"] as? String, !c.isEmpty {
                                cont.yield(.content(c))
                            }
                            if let tcs = delta["tool_calls"] as? [[String: Any]] {
                                for tc in tcs {
                                    let idx = tc["index"] as? Int ?? 0
                                    let fn = tc["function"] as? [String: Any]
                                    cont.yield(.toolCall(index: idx,
                                                         id: tc["id"] as? String,
                                                         name: fn?["name"] as? String,
                                                         args: (fn?["arguments"] as? String) ?? ""))
                                }
                            }
                        }
                        if let f = choice["finish_reason"] as? String, !f.isEmpty {
                            cont.yield(.finish(f))
                        }
                    }
                    cont.finish()
                } catch {
                    cont.finish(throwing: error)
                }
            }
            cont.onTermination = { _ in task.cancel() }
        }
    }
}
