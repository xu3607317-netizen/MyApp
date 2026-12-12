import Foundation
import WebKit

/// 隐藏的代码运行页：Python 走 CDN 上的 Pyodide，JavaScript 直接在本页执行。
enum WebRunnerHTML {
    static let html = #"""
<!doctype html>
<html><head><meta charset="utf-8"><meta name="viewport" content="width=device-width,initial-scale=1"></head>
<body>
<script src="https://cdn.jsdelivr.net/pyodide/v0.26.2/full/pyodide.js"></script>
<script>
"use strict";
var py = null;

async function runPython(code) {
  if (!py) {
    if (typeof loadPyodide === "undefined") {
      return { stdout: "", stderr: "", result: null, error: "Pyodide 没加载成功，检查网络" };
    }
    py = await loadPyodide({ indexURL: "https://cdn.jsdelivr.net/pyodide/v0.26.2/full/" });
  }
  var out = [], err = [];
  py.setStdout({ batched: function (s) { out.push(s); } });
  py.setStderr({ batched: function (s) { err.push(s); } });
  var result = null, error = null;
  try {
    var r = await py.runPythonAsync(code);
    if (r !== undefined && r !== null) {
      result = String(r);
      if (typeof r.destroy === "function") { try { r.destroy(); } catch (e) {} }
    }
  } catch (e) { error = String((e && e.message) || e); }
  return { stdout: out.join("\n"), stderr: err.join("\n"), result: result, error: error };
}

async function runJS(code) {
  var logs = [];
  var fmt = function (a) {
    if (typeof a === "string") return a;
    try { return JSON.stringify(a, null, 2); } catch (e) { return String(a); }
  };
  var push = function () { logs.push(Array.prototype.map.call(arguments, fmt).join(" ")); };
  var c = { log: push, info: push, warn: push, error: push, debug: push };
  var result = null, error = null;
  try {
    var AF = Object.getPrototypeOf(async function () {}).constructor;
    var fn = new AF("console", code);
    var r = await fn(c);
    if (r !== undefined) result = fmt(r);
  } catch (e) { error = String((e && e.stack) || e); }
  return { stdout: logs.join("\n"), stderr: "", result: result, error: error };
}

window.__ready = true;
</script>
</body></html>
"""#
}

/// 包住隐藏运行页，串行执行代码并把 JSON 结果回传。
final class WebRunner {
    private let web: WKWebView
    private var queue: [(String, String, (String) -> Void)] = []
    private var running = false

    init(web: WKWebView) {
        self.web = web
        super.init()
        web.loadHTMLString(WebRunnerHTML.html, baseURL: nil)
    }

    func run(lang: String, code: String, done: @escaping (String) -> Void) {
        queue.append((lang, code, done))
        drain()
    }

    private func drain() {
        guard !running, !queue.isEmpty else { return }
        running = true
        let job = queue.removeFirst()
        ensureReady(12) { ok in
            guard ok else {
                self.running = false
                job.2(WebRunner.json(["error": "运行环境还没准备好，稍后再试"]))
                self.drain()
                return
            }
            let fn = job.0 == "python" ? "runPython" : "runJS"
            self.web.callAsyncJavaScript("return await \(fn)(code);",
                                         arguments: ["code": job.1],
                                         in: nil,
                                         in: .page) { result in
                DispatchQueue.main.async {
                    self.running = false
                    switch result {
                    case .success(let value):
                        let obj = value as? [String: Any] ?? ["error": "运行结果解析失败"]
                        job.2(WebRunner.json(obj))
                    case .failure(let error):
                        job.2(WebRunner.json(["error": error.localizedDescription]))
                    }
                    self.drain()
                }
            }
        }
    }

    private func ensureReady(_ tries: Int, then: @escaping (Bool) -> Void) {
        web.evaluateJavaScript("!!window.__ready") { value, _ in
            if (value as? Bool) == true {
                then(true)
            } else if tries > 0 {
                DispatchQueue.main.asyncAfter(deadline: .now() + 0.5) {
                    self.ensureReady(tries - 1, then: then)
                }
            } else {
                then(false)
            }
        }
    }

    static func json(_ obj: [String: Any]) -> String {
        guard let data = try? JSONSerialization.data(withJSONObject: obj, options: []),
              let text = String(data: data, encoding: .utf8) else { return "{}" }
        return text
    }
}
