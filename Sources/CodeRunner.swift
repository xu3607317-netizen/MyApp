import Foundation
import UIKit
import WebKit

enum CodeLang {
    case python, javascript
}

struct RunResult {
    var stdout = ""
    var stderr = ""
    var result: String? = nil
    var error: String? = nil
    var changed: [String: [String: String]] = [:]
    var deleted: [String] = []

    var summary: String {
        var parts: [String] = []
        if !stdout.isEmpty { parts.append("[stdout]\n" + stdout) }
        if !stderr.isEmpty { parts.append("[stderr]\n" + stderr) }
        if let r = result, !r.isEmpty, r != "None", r != "undefined" {
            parts.append("[返回值]\n" + r)
        }
        if !changed.isEmpty {
            parts.append("[文件变更] 新增或修改：" + changed.keys.sorted().joined(separator: ", "))
        }
        if !deleted.isEmpty {
            parts.append("[文件变更] 删除：" + deleted.sorted().joined(separator: ", "))
        }
        if let e = error { parts.append("[错误]\n" + e) }
        if parts.isEmpty { return "运行完成，没有输出。" }
        let head = error != nil ? "错误：运行失败\n" : ""
        return head + parts.joined(separator: "\n\n")
    }
}

/// 用自定义协议 app://local/ 提供 App 包内的 runner.html 与 Pyodide 文件
final class AppSchemeHandler: NSObject, WKURLSchemeHandler {
    func webView(_ webView: WKWebView, start urlSchemeTask: WKURLSchemeTask) {
        guard let url = urlSchemeTask.request.url else {
            urlSchemeTask.didFailWithError(URLError(.badURL))
            return
        }
        let path = url.path
        var data: Data? = nil
        var mime = "application/octet-stream"

        if path == "/runner.html" || path == "/" {
            data = Data(RunnerHTML.html.utf8)
            mime = "text/html; charset=utf-8"
        } else if path.hasPrefix("/pyodide/") {
            let name = String(path.dropFirst("/pyodide/".count))
            if !name.isEmpty && !name.contains("..") {
                let f = Bundle.main.resourceURL?
                    .appendingPathComponent("Pyodide")
                    .appendingPathComponent(name)
                if let f = f, let d = try? Data(contentsOf: f, options: .mappedIfSafe) {
                    data = d
                    switch f.pathExtension.lowercased() {
                    case "js", "mjs": mime = "text/javascript"
                    case "wasm": mime = "application/wasm"
                    case "json": mime = "application/json"
                    case "zip", "whl": mime = "application/zip"
                    default: mime = "application/octet-stream"
                    }
                }
            }
        }

        guard let body = data else {
            let resp = HTTPURLResponse(url: url, statusCode: 404, httpVersion: "HTTP/1.1",
                                       headerFields: ["Content-Length": "0"])!
            urlSchemeTask.didReceive(resp)
            urlSchemeTask.didReceive(Data())
            urlSchemeTask.didFinish()
            return
        }
        let headers = [
            "Content-Type": mime,
            "Content-Length": "\(body.count)",
            "Access-Control-Allow-Origin": "*",
            "Cache-Control": "no-cache"
        ]
        let resp = HTTPURLResponse(url: url, statusCode: 200, httpVersion: "HTTP/1.1", headerFields: headers)!
        urlSchemeTask.didReceive(resp)
        urlSchemeTask.didReceive(body)
        urlSchemeTask.didFinish()
    }

    func webView(_ webView: WKWebView, stop urlSchemeTask: WKURLSchemeTask) {}
}

/// 隐藏的 WKWebView：Python 用 Pyodide，JavaScript 直接在页面里执行
@MainActor
final class CodeRunner: NSObject, WKNavigationDelegate {
    static let shared = CodeRunner()

    private var web: WKWebView?
    private var loaded = false
    private var pyReady = false
    private var loadContinuation: CheckedContinuation<Void, Never>?
    private var pendingFinish: ((Any?, String?) -> Void)?

    // MARK: 对外接口

    func run(_ lang: CodeLang, code: String, files: [String: String], timeout: TimeInterval) async -> RunResult {
        await ensureLoaded()
        guard web != nil, loaded else {
            return RunResult(error: "运行环境加载失败")
        }
        if lang == .python && !pyReady {
            let (_, err) = await eval("return await initPython();", args: [:], timeout: 120)
            if let err = err {
                return RunResult(error: "Python 运行环境初始化失败：" + (err == "timeout" ? "超时" : err))
            }
            pyReady = true
        }
        let fn = (lang == .python) ? "runPython" : "runJS"
        let (value, err) = await eval("return await \(fn)(code, files);",
                                      args: ["code": code, "files": files],
                                      timeout: timeout)
        if let err = err {
            if err == "timeout" {
                return RunResult(error: "执行超时（\(Int(timeout)) 秒），已终止；下次运行会重新加载运行环境。")
            }
            return RunResult(error: err)
        }
        guard let d = value as? [String: Any] else {
            return RunResult(error: "运行环境返回了无法识别的结果")
        }
        var r = RunResult()
        r.stdout = Self.clip(d["stdout"] as? String ?? "")
        r.stderr = Self.clip(d["stderr"] as? String ?? "")
        r.result = (d["result"] as? String).map { Self.clip($0) }
        r.error = (d["error"] as? String).map { Self.clip($0) }
        if let ch = d["changed"] as? [String: Any] {
            for (k, v) in ch {
                guard let m = v as? [String: Any] else { continue }
                var e: [String: String] = [:]
                if let t = m["text"] as? String { e["text"] = t }
                if let b = m["b64"] as? String { e["b64"] = b }
                r.changed[k] = e
            }
        }
        r.deleted = (d["deleted"] as? [String]) ?? []
        return r
    }

    /// 用户点“停止”时终止正在运行的脚本
    func cancelRunning() {
        if let f = pendingFinish {
            f(nil, "已取消")
            teardown()
        }
    }

    // MARK: 内部

    private static func clip(_ s: String, _ limit: Int = 10000) -> String {
        s.count > limit ? String(s.prefix(limit)) + "\n…[输出过长，已截断]" : s
    }

    private func ensureLoaded() async {
        if web != nil && loaded { return }
        teardown()
        let config = WKWebViewConfiguration()
        config.setURLSchemeHandler(AppSchemeHandler(), forURLScheme: "app")
        let w = WKWebView(frame: CGRect(x: 0, y: 0, width: 1, height: 1), configuration: config)
        w.navigationDelegate = self
        w.isUserInteractionEnabled = false
        w.alpha = 0.01
        attach(w)
        web = w
        loaded = false
        await withCheckedContinuation { (c: CheckedContinuation<Void, Never>) in
            self.loadContinuation = c
            w.load(URLRequest(url: URL(string: "app://local/runner.html")!))
            Task { [weak self] in
                try? await Task.sleep(nanoseconds: 15_000_000_000)
                self?.resumeLoad()
            }
        }
    }

    private func attach(_ w: WKWebView) {
        let window = UIApplication.shared.connectedScenes
            .compactMap { $0 as? UIWindowScene }
            .flatMap { $0.windows }
            .first(where: { $0.isKeyWindow })
        window?.addSubview(w)
    }

    private func teardown() {
        web?.stopLoading()
        web?.removeFromSuperview()
        web = nil
        loaded = false
        pyReady = false
        resumeLoad()
    }

    private func resumeLoad() {
        loadContinuation?.resume()
        loadContinuation = nil
    }

    private final class Once {
        var done = false
    }

    private func eval(_ body: String, args: [String: Any], timeout: TimeInterval) async -> (Any?, String?) {
        guard let w = web else { return (nil, "运行环境未就绪") }
        return await withCheckedContinuation { (cont: CheckedContinuation<(Any?, String?), Never>) in
            let once = Once()
            let finish: (Any?, String?) -> Void = { [weak self] value, err in
                if once.done { return }
                once.done = true
                self?.pendingFinish = nil
                cont.resume(returning: (value, err))
            }
            self.pendingFinish = finish
            w.callAsyncJavaScript(body, arguments: args, in: nil, in: .page) { result in
                switch result {
                case .success(let v):
                    finish(v, nil)
                case .failure(let e):
                    let ns = e as NSError
                    let msg = (ns.userInfo["WKJavaScriptExceptionMessage"] as? String) ?? e.localizedDescription
                    finish(nil, msg)
                }
            }
            Task { [weak self] in
                try? await Task.sleep(nanoseconds: UInt64(timeout * 1_000_000_000))
                if !once.done {
                    finish(nil, "timeout")
                    self?.teardown()
                }
            }
        }
    }

    // MARK: WKNavigationDelegate

    func webView(_ webView: WKWebView, didFinish navigation: WKNavigation!) {
        loaded = true
        resumeLoad()
    }

    func webView(_ webView: WKWebView, didFail navigation: WKNavigation!, withError error: Error) {
        resumeLoad()
    }

    func webView(_ webView: WKWebView, didFailProvisionalNavigation navigation: WKNavigation!, withError error: Error) {
        resumeLoad()
    }

    func webViewWebContentProcessDidTerminate(_ webView: WKWebView) {
        teardown()
    }
}
