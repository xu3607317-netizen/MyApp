import SwiftUI
import WebKit
import UIKit

/// 用一个 WKWebView 承载单文件网页，网页本身在 Web/index.html。
struct WebShell: UIViewRepresentable {
    func makeUIView(context: Context) -> WKWebView {
        let config = WKWebViewConfiguration()
        config.allowsInlineMediaPlayback = true
        config.preferences.javaScriptCanOpenWindowsAutomatically = true
        config.userContentController.add(context.coordinator, name: "aiCode")

        let web = WKWebView(frame: .zero, configuration: config)
        web.scrollView.bounces = false
        web.scrollView.contentInsetAdjustmentBehavior = .never
        web.allowsBackForwardNavigationGestures = false
        web.isOpaque = true
        web.backgroundColor = .white

        context.coordinator.attach(web: web)

        let url = Bundle.main.url(forResource: "index", withExtension: "html")
            ?? Bundle.main.url(forResource: "index", withExtension: "html", subdirectory: "Web")

        if let url = url {
            web.loadFileURL(url, allowingReadAccessTo: url.deletingLastPathComponent())
        } else {
            let html = """
            <meta name="viewport" content="width=device-width,initial-scale=1">
            <body style="font-family:-apple-system;padding:24px">
            <h2>index.html 没有打进 App</h2>
            <p>检查 project.yml 里的 Web 资源目录是否被加进了 target。</p>
            </body>
            """
            web.loadHTMLString(html, baseURL: nil)
        }

        return web
    }

    func updateUIView(_ uiView: WKWebView, context: Context) {}
    func makeCoordinator() -> ChatBridge { ChatBridge() }
}

/// 桥接：聊天（SSE 流式，含 tool_calls 聚合）+ 仓库文件操作 + 代码运行。
final class ChatBridge: NSObject, WKScriptMessageHandler, URLSessionDataDelegate {
    private weak var web: WKWebView?
    private var currentRepo = RepoStore.list().first ?? defaultRepoName
    private var repo: Repo { Repo(name: currentRepo) }

    // MARK: 聊天会话
    private var sessions: [Int: URLSession] = [:]
    private var requestIds: [Int: String] = [:]
    private var buffers: [Int: String] = [:]
    private var errorBodies: [Int: String] = [:]
    private var cancelledTasks: Set<Int> = []
    private var toolCalls: [Int: [Int: TC]] = [:]
    private var finishReason: [Int: String] = [:]

    private struct TC { var id: String; var name: String; var args: String }

    func attach(web: WKWebView) { self.web = web }

    // MARK: JS -> 原生
    func userContentController(_ userContentController: WKUserContentController,
                               didReceive message: WKScriptMessage) {
        guard let dict = message.body as? [String: Any],
              let type = dict["type"] as? String else { return }
        switch type {
        case "chat":
            guard let id = dict["id"] as? String else { return }
            start(id: id, dict: dict)
        case "stop":
            if let id = dict["id"] as? String {
                for (taskId, requestId) in requestIds where requestId == id {
                    cancelledTasks.insert(taskId)
                    sessions[taskId]?.invalidateAndCancel()
                    sessions.removeValue(forKey: taskId)
                }
            }
        case "op":
            handleOp(dict)
        default:
            break
        }
    }

    // MARK: 原生 -> JS
    private func emit(id: String, payload: [String: Any]) {
        var dict = payload
        dict["id"] = id
        guard let data = try? JSONSerialization.data(withJSONObject: dict),
              let json = String(data: data, encoding: .utf8) else { return }
        let script = "window.__aiCodeNativeCb && window.__aiCodeNativeCb(\(json));"
        DispatchQueue.main.async { [weak self] in
            self?.web?.evaluateJavaScript(script, completionHandler: nil)
        }
    }

    private func reply(id: String, action: String, ok: Bool, result: [String: Any]?, error: String?) {
        var p: [String: Any] = ["type": "reply", "action": action, "ok": ok]
        if let result = result { p["result"] = result }
        if let error = error { p["error"] = error }
        emit(id: id, payload: p)
    }

    // MARK: 聊天请求
    private func start(id: String, dict: [String: Any]) {
        guard let urlString = dict["url"] as? String,
              let url = URL(string: urlString),
              let body = dict["body"] as? String else {
            emit(id: id, payload: ["type": "error", "message": "请求参数不完整"])
            return
        }
        var request = URLRequest(url: url)
        request.httpMethod = "POST"
        request.timeoutInterval = 180
        request.setValue("application/json", forHTTPHeaderField: "Content-Type")
        if let key = dict["apiKey"] as? String, !key.isEmpty {
            request.setValue("Bearer \(key)", forHTTPHeaderField: "Authorization")
        }
        request.httpBody = body.data(using: .utf8)

        let config = URLSessionConfiguration.default
        config.timeoutIntervalForRequest = 180
        config.waitsForConnectivity = true
        let session = URLSession(configuration: config, delegate: self, delegateQueue: nil)
        let task = session.dataTask(with: request)

        requestIds[task.taskIdentifier] = id
        sessions[task.taskIdentifier] = session
        buffers[task.taskIdentifier] = ""
        toolCalls[task.taskIdentifier] = [:]
        finishReason[task.taskIdentifier] = ""
        task.resume()
    }

    // MARK: SSE 解析
    func urlSession(_ session: URLSession, dataTask: URLSessionDataTask, didReceive data: Data) {
        let taskId = dataTask.taskIdentifier
        guard let id = requestIds[taskId] else { return }

        if let http = dataTask.response as? HTTPURLResponse, http.statusCode >= 400 {
            var body = errorBodies[taskId] ?? ""
            body += String(data: data, encoding: .utf8) ?? ""
            errorBodies[taskId] = String(body.prefix(2000))
            return
        }

        var buffer = buffers[taskId] ?? ""
        buffer += String(data: data, encoding: .utf8) ?? ""
        var chunks = buffer.components(separatedBy: "\n\n")
        buffers[taskId] = chunks.popLast() ?? ""

        for chunk in chunks {
            let trimmed = chunk.trimmingCharacters(in: .whitespacesAndNewlines)
            guard trimmed.hasPrefix("data:") else { continue }
            let payload = trimmed.dropFirst(5).trimmingCharacters(in: .whitespaces)
            if payload == "[DONE]" { continue }
            guard let payloadData = payload.data(using: .utf8),
                  let object = try? JSONSerialization.jsonObject(with: payloadData) as? [String: Any],
                  let choices = object["choices"] as? [[String: Any]],
                  let choice = choices.first else { continue }

            if let fr = choice["finish_reason"] as? String, !fr.isEmpty {
                finishReason[taskId] = fr
            }
            guard let delta = choice["delta"] as? [String: Any] else { continue }

            var event: [String: Any] = ["type": "delta"]
            if let content = delta["content"] as? String, !content.isEmpty {
                event["content"] = content
            }
            if let reasoning = delta["reasoning_content"] as? String, !reasoning.isEmpty {
                event["reasoning"] = reasoning
            }
            if event.count > 1 {
                emit(id: id, payload: event)
            }

            if let tcs = delta["tool_calls"] as? [[String: Any]] {
                var map = toolCalls[taskId] ?? [:]
                for tc in tcs {
                    let idx = tc["index"] as? Int ?? 0
                    var cur = map[idx] ?? TC(id: "", name: "", args: "")
                    if let tid = tc["id"] as? String, !tid.isEmpty { cur.id = tid }
                    if let fn = tc["function"] as? [String: Any] {
                        if let nm = fn["name"] as? String, !nm.isEmpty, cur.name.isEmpty {
                            cur.name = nm
                        }
                        cur.args += (fn["arguments"] as? String) ?? ""
                    }
                    map[idx] = cur
                }
                toolCalls[taskId] = map
            }
        }
    }

    func urlSession(_ session: URLSession, task: URLSessionTask, didCompleteWithError error: Error?) {
        let taskId = task.taskIdentifier
        guard let id = requestIds[taskId] else { return }

        if let nsError = error as NSError? {
            if cancelledTasks.contains(taskId) || nsError.code == NSURLErrorCancelled {
                emit(id: id, payload: ["type": "aborted"])
            } else {
                emit(id: id, payload: ["type": "error", "message": nsError.localizedDescription])
            }
        } else if let http = task.response as? HTTPURLResponse, http.statusCode >= 400 {
            let raw = errorBodies[taskId] ?? ""
            let detail = ChatBridge.extractMessage(from: raw) ?? "HTTP \(http.statusCode)"
            emit(id: id, payload: ["type": "error", "message": detail])
        } else {
            var calls: [[String: Any]] = []
            let map = toolCalls[taskId] ?? [:]
            for (idx, tc) in map.sorted(by: { $0.key < $1.key }) {
                var cid = tc.id
                if cid.isEmpty { cid = "call_" + String(UUID().uuidString.prefix(8)) }
                calls.append([
                    "id": cid,
                    "name": tc.name,
                    "arguments": tc.args
                ])
            }
            emit(id: id, payload: [
                "type": "done",
                "finishReason": finishReason[taskId] ?? "",
                "toolCalls": calls
            ])
        }
        cleanup(taskId: taskId)
    }

    private func cleanup(taskId: Int) {
        requestIds.removeValue(forKey: taskId)
        buffers.removeValue(forKey: taskId)
        errorBodies.removeValue(forKey: taskId)
        sessions.removeValue(forKey: taskId)
        cancelledTasks.remove(taskId)
        toolCalls.removeValue(forKey: taskId)
        finishReason.removeValue(forKey: taskId)
    }

    // MARK: 仓库 / 运行操作
    private func handleOp(_ dict: [String: Any]) {
        guard let id = dict["id"] as? String, let action = dict["action"] as? String else { return }
        let p = dict["payload"] as? [String: Any] ?? [:]
        do {
            switch action {
            case "repos":
                reply(id: id, action: action, ok: true,
                      result: ["repos": RepoStore.list(), "current": currentRepo], error: nil)

            case "switch", "newRepo":
                let name = try RepoStore.sanitize(needStr(p, "name"))
                _ = try RepoStore.create(name)
                currentRepo = name
                reply(id: id, action: action, ok: true, result: ["current": currentRepo], error: nil)

            case "list":
                let path = p["path"] as? String ?? ""
                let recursive = (p["recursive"] as? Bool) ?? true
                let entries: [RepoEntry] = recursive
                    ? try repo.listAll(from: path, limit: 300)
                    : try repo.entries(in: path)
                let arr = entries.map { e -> [String: Any] in
                    ["name": e.name, "path": e.path, "isDir": e.isDir, "size": e.size]
                }
                reply(id: id, action: action, ok: true, result: ["entries": arr], error: nil)

            case "read":
                let path = try needStr(p, "path")
                let text = try repo.readText(path)
                let lines = text.components(separatedBy: "\n")
                var outText = text
                if let s = intOpt(p, "start_line"), let e = intOpt(p, "end_line") {
                    let from = max(1, s), to = min(lines.count, e)
                    if from <= to { outText = lines[(from - 1)..<to].joined(separator: "\n") }
                }
                reply(id: id, action: action, ok: true,
                      result: ["path": path, "text": outText, "lineCount": lines.count], error: nil)

            case "write":
                let path = try needStr(p, "path")
                let content = try needStr(p, "content")
                try repo.writeText(path, content)
                reply(id: id, action: action, ok: true,
                      result: ["path": path, "lines": content.components(separatedBy: "\n").count], error: nil)

            case "append":
                let path = try needStr(p, "path")
                let content = try needStr(p, "content")
                if repo.exists(path) {
                    let old = try repo.readText(path)
                    try repo.writeText(path, old + content)
                } else {
                    try repo.writeText(path, content)
                }
                reply(id: id, action: action, ok: true, result: ["path": path], error: nil)

            case "edit":
                let path = try needStr(p, "path")
                let old = try needStr(p, "old_str")
                let new = try needStr(p, "new_str")
                let text = try repo.readText(path)
                let count = text.components(separatedBy: old).count - 1
                if count == 0 { throw RepoError("没有找到原文，请先读取确认缩进与换行。") }
                if count > 1 { throw RepoError("原文出现了 \(count) 次，需要更长上下文。") }
                try repo.writeText(path, text.replacingOccurrences(of: old, with: new))
                reply(id: id, action: action, ok: true, result: ["path": path], error: nil)

            case "delete":
                let path = try needStr(p, "path")
                try repo.delete(path)
                reply(id: id, action: action, ok: true, result: ["path": path], error: nil)

            case "move":
                let from = try needStr(p, "from_path")
                let to = try needStr(p, "to_path")
                try repo.move(from, to: to)
                reply(id: id, action: action, ok: true,
                      result: ["from_path": from, "to_path": to], error: nil)

            case "run":
                let lang = (p["lang"] as? String) ?? "javascript"
                var code = (p["code"] as? String) ?? ""
                if code.isEmpty, let fp = p["path"] as? String, !fp.isEmpty {
                    code = try repo.readText(fp)
                }
                guard !code.isEmpty else { throw RepoError("需要提供 code 或 path") }
                let t = Double(intOpt(p, "timeout_seconds") ?? 30)
                let timeout = min(120, max(1, t))
                let rlang: CodeLang = lang == "python" ? .python : .javascript
                Task { @MainActor in
                    let res = await CodeExec.run(rlang, code: code, repo: repo, timeout: timeout)
                    let out: [String: Any] = [
                        "stdout": res.stdout,
                        "stderr": res.stderr,
                        "result": res.result ?? "",
                        "error": res.error ?? "",
                        "changed": Array(res.changed.keys),
                        "deleted": res.deleted
                    ]
                    reply(id: id, action: action, ok: res.error == nil, result: out, error: nil)
                }
                return

            case "http":
                // 自定义插件的真实网络请求：网页是 file:// 页面，fetch 会被 CORS 挡，统一走这里。
                let urlString = try needStr(p, "url")
                guard let url = URL(string: urlString) else { throw RepoError("URL 不合法：\(urlString)") }
                var req = URLRequest(url: url)
                req.httpMethod = ((p["method"] as? String) ?? "GET").uppercased()
                let timeout = Double(intOpt(p, "timeout") ?? 20)
                req.timeoutInterval = min(90, max(3, timeout))
                if let headers = p["headers"] as? [String: Any] {
                    for (k, v) in headers {
                        let value = (v as? String) ?? String(describing: v)
                        if !k.isEmpty && !value.isEmpty { req.setValue(value, forHTTPHeaderField: k) }
                    }
                }
                if let body = p["body"] as? String, !body.isEmpty {
                    req.httpBody = body.data(using: .utf8)
                    if req.value(forHTTPHeaderField: "Content-Type") == nil {
                        req.setValue("application/json", forHTTPHeaderField: "Content-Type")
                    }
                }
                URLSession.shared.dataTask(with: req) { [weak self] data, response, error in
                    guard let self = self else { return }
                    if let error = error {
                        self.reply(id: id, action: action, ok: false, result: nil,
                                   error: "请求失败：\(error.localizedDescription)")
                        return
                    }
                    let http = response as? HTTPURLResponse
                    var text = ""
                    if let data = data { text = String(data: data, encoding: .utf8) ?? "" }
                    var res: [String: Any] = ["status": http?.statusCode ?? 0,
                                              "body": String(text.prefix(200000))]
                    if let fields = http?.allHeaderFields as? [String: Any] {
                        var m: [String: String] = [:]
                        for (k, v) in fields { m["\(k)"] = "\(v)" }
                        res["headers"] = m
                    }
                    self.reply(id: id, action: action, ok: true, result: res, error: nil)
                }.resume()
                return

            default:
                throw RepoError("未知操作：\(action)")
            }
        } catch {
            reply(id: id, action: action, ok: false, result: nil, error: error.localizedDescription)
        }
    }

    // MARK: 参数辅助
    private func needStr(_ p: [String: Any], _ k: String) throws -> String {
        guard let v = p[k] as? String else { throw RepoError("缺少参数 \(k)") }
        return v
    }

    private func intOpt(_ p: [String: Any], _ k: String) -> Int? {
        if let v = p[k] as? Int { return v }
        if let v = p[k] as? Double { return Int(v) }
        if let v = p[k] as? String { return Int(v.trimmingCharacters(in: .whitespaces)) }
        return nil
    }

    private static func extractMessage(from raw: String) -> String? {
        guard let data = raw.data(using: .utf8),
              let object = try? JSONSerialization.jsonObject(with: data) as? [String: Any] else { return nil }
        if let error = object["error"] as? [String: Any], let message = error["message"] as? String {
            return "请求失败 · \(message)"
        }
        if let message = object["message"] as? String {
            return "请求失败 · \(message)"
        }
        return nil
    }
}
