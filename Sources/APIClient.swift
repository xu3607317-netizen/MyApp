import Foundation

enum Delta {
    case content(String)
    case reasoning(String)
    case finish(String)      // finish_reason: stop / length ...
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
    static func stream(messages: [ChatMessage]) -> AsyncThrowingStream<Delta, Error> {
        AsyncThrowingStream { cont in
            let task = Task {
                do {
                    let d = UserDefaults.standard
                    let base = (d.string(forKey: "baseURL") ?? "https://api.deepseek.com")
                        .trimmingCharacters(in: .whitespacesAndNewlines)
                    let key = (d.string(forKey: "apiKey") ?? "").trimmingCharacters(in: .whitespacesAndNewlines)
                    let model = (d.string(forKey: "model") ?? "deepseek-chat")
                        .trimmingCharacters(in: .whitespacesAndNewlines)
                    let sys = d.string(forKey: "systemPrompt") ?? ""
                    let temp = d.object(forKey: "temperature") as? Double ?? 0.7
                    let maxTokens = d.object(forKey: "maxTokens") as? Int ?? 0

                    guard !key.isEmpty else { throw APIError.noKey }
                    var b = base
                    while b.hasSuffix("/") { b.removeLast() }
                    guard let url = URL(string: b + "/chat/completions") else { throw APIError.badURL }

                    var msgs: [[String: String]] = []
                    if !sys.isEmpty { msgs.append(["role": "system", "content": sys]) }
                    // 过滤空消息，并合并相邻同角色消息（例如“回答”+“自检补充”）
                    for m in messages where !m.content.isEmpty {
                        if msgs.count > 0, msgs[msgs.count - 1]["role"] == m.role, m.role != "system" {
                            msgs[msgs.count - 1]["content"] = (msgs[msgs.count - 1]["content"] ?? "") + "\n\n" + m.content
                        } else {
                            msgs.append(["role": m.role, "content": m.content])
                        }
                    }

                    var body: [String: Any] = ["model": model, "messages": msgs, "stream": true]
                    if !model.contains("reasoner") { body["temperature"] = temp }
                    if maxTokens > 0 { body["max_tokens"] = maxTokens }

                    var req = URLRequest(url: url)
                    req.httpMethod = "POST"
                    req.timeoutInterval = 120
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
