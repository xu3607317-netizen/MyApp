import SwiftUI
import WebKit
import UIKit

/// 用一个 WKWebView 承载单文件网页，网页本身在 Web/index.html。
/// 下面挂了一个 1×1 的隐藏 WebView 专管代码运行，另外注入「工作台」面板对接本地仓库。
struct WebShell: UIViewRepresentable {

    func makeUIView(context: Context) -> UIView {
        let config = WKWebViewConfiguration()
        config.allowsInlineMediaPlayback = true
        config.preferences.javaScriptCanOpenWindowsAutomatically = true
        config.userContentController.add(context.coordinator, name: "aiCode")
        config.userContentController.add(context.coordinator.tools, name: "aiCodeTools")
        config.userContentController.addUserScript(
            WKUserScript(source: WorkbenchScript.source,
                         injectionTime: .atDocumentEnd,
                         forMainFrameOnly: true))

        let web = WKWebView(frame: .zero, configuration: config)
        web.scrollView.bounces = false
        web.scrollView.contentInsetAdjustmentBehavior = .never
        web.allowsBackForwardNavigationGestures = false
        web.isOpaque = true
        web.backgroundColor = .white

        context.coordinator.attach(web: web)
        context.coordinator.tools.attach(web: web)

        let container = UIView()
        container.backgroundColor = .white
        web.translatesAutoresizingMaskIntoConstraints = false
        container.addSubview(web)
        NSLayoutConstraint.activate([
            web.leadingAnchor.constraint(equalTo: container.leadingAnchor),
            web.trailingAnchor.constraint(equalTo: container.trailingAnchor),
            web.topAnchor.constraint(equalTo: container.topAnchor),
            web.bottomAnchor.constraint(equalTo: container.bottomAnchor),
        ])

        // 隐藏的运行页：必须挂进视图树，否则 JS 会被节流
        let runnerWeb = WKWebView(frame: .zero)
        runnerWeb.alpha = 0.02
        runnerWeb.isUserInteractionEnabled = false
        runnerWeb.translatesAutoresizingMaskIntoConstraints = false
        container.addSubview(runnerWeb)
        NSLayoutConstraint.activate([
            runnerWeb.widthAnchor.constraint(equalToConstant: 1),
            runnerWeb.heightAnchor.constraint(equalToConstant: 1),
            runnerWeb.leadingAnchor.constraint(equalTo: container.leadingAnchor),
            runnerWeb.topAnchor.constraint(equalTo: container.topAnchor),
        ])
        let runner = WebRunner(web: runnerWeb)
        context.coordinator.runner = runner
        context.coordinator.tools.runner = runner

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

        return container
    }

    func updateUIView(_ uiView: UIView, context: Context) {}

    func makeCoordinator() -> ChatBridge { ChatBridge() }
}

/// JS 与原生之间的桥：网页用 postMessage 发起请求，原生用 URLSession 收流式响应再回推给 JS。
/// 这样 file:// 页面也能正常调 API，不受跨域限制。
final class ChatBridge: NSObject, WKScriptMessageHandler, URLSessionDataDelegate {
    private weak var web: WKWebView?
    let tools = ToolsBridge()
    var runner: WebRunner?

    private var sessions: [Int: URLSession] = [:]
    private var requestIds: [Int: String] = [:]
    private var buffers: [Int: String] = [:]
    private var errorBodies: [Int: String] = [:]
    private var cancelledTasks: Set<Int> = []

    func attach(web: WKWebView) {
        self.web = web
    }

    // MARK: - JS -> 原生

    func userContentController(_ userContentController: WKUserContentController,
                               didReceive message: WKScriptMessage) {
        guard let dict = message.body as? [String: Any],
              let type = dict["type"] as? String,
              let id = dict["id"] as? String else { return }

        switch type {
        case "chat":
            start(id: id, dict: dict)
        case "stop":
            for (taskId, requestId) in requestIds where requestId == id {
                cancelledTasks.insert(taskId)
                sessions[taskId]?.invalidateAndCancel()
                sessions.removeValue(forKey: taskId)
            }
        default:
            break
        }
    }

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
        task.resume()
    }

    // MARK: - 原生 -> JS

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

    // MARK: - URLSessionDataDelegate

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
                  let delta = choices.first?["delta"] as? [String: Any] else { continue }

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
            emit(id: id, payload: ["type": "done"])
        }

        cleanup(taskId: taskId)
    }

    private func cleanup(taskId: Int) {
        requestIds.removeValue(forKey: taskId)
        buffers.removeValue(forKey: taskId)
        errorBodies.removeValue(forKey: taskId)
        sessions.removeValue(forKey: taskId)
        cancelledTasks.remove(taskId)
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
