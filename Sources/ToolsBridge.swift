import Foundation
import WebKit

/// 原生工具桥：本地仓库（文件读写）与代码运行，供网页里的「工作台」面板调用。
final class ToolsBridge: NSObject, WKScriptMessageHandler {
    weak var web: WKWebView?
    var runner: WebRunner?

    func attach(web: WKWebView) {
        self.web = web
        seedIfNeeded()
    }

    private func seedIfNeeded() {
        let repo = Repo(name: defaultRepoName)
        if (try? repo.entries(in: ""))?.isEmpty ?? true {
            try? repo.writeText("README.md", """
# 默认仓库

这个仓库存在 iPad 本地，网页里的「工作台 → 仓库」可以直接读写。

- 点文件看内容、修改并保存
- 「插入到输入框」把内容放进对话框
- 「运行」标签页可以跑 Python / JavaScript
""")
            try? repo.writeText("hello.py", """
import platform
print("hello from iPad")
print(platform.python_version())
""")
        }
    }

    func userContentController(_ userContentController: WKUserContentController,
                               didReceive message: WKScriptMessage) {
        guard let dict = message.body as? [String: Any],
              let type = dict["type"] as? String,
              let id = dict["id"] as? String else { return }

        let repoName = dict["repo"] as? String ?? defaultRepoName
        let path = dict["path"] as? String ?? ""

        switch type {
        case "repos.list":
            emit(id, ["ok": true, "repos": RepoStore.list()])

        case "repos.create":
            let name = dict["name"] as? String ?? ""
            do {
                let clean = try RepoStore.create(name)
                emit(id, ["ok": true, "name": clean, "repos": RepoStore.list()])
            } catch {
                emit(id, ["ok": false, "error": error.localizedDescription])
            }

        case "repos.tree":
            do {
                let entries = try Repo(name: repoName).entries(in: path)
                var items: [[String: Any]] = []
                for entry in entries {
                    items.append(["name": entry.name,
                                  "path": entry.path,
                                  "isDir": entry.isDir,
                                  "size": entry.size])
                }
                emit(id, ["ok": true, "items": items, "path": path, "repo": repoName])
            } catch {
                emit(id, ["ok": false, "error": error.localizedDescription])
            }

        case "repos.read":
            do {
                let text = try Repo(name: repoName).readText(path)
                emit(id, ["ok": true, "text": text, "path": path])
            } catch {
                emit(id, ["ok": false, "error": error.localizedDescription])
            }

        case "repos.write":
            let text = dict["text"] as? String ?? ""
            do {
                try Repo(name: repoName).writeText(path, text)
                emit(id, ["ok": true])
            } catch {
                emit(id, ["ok": false, "error": error.localizedDescription])
            }

        case "repos.delete":
            do {
                try Repo(name: repoName).delete(path)
                emit(id, ["ok": true])
            } catch {
                emit(id, ["ok": false, "error": error.localizedDescription])
            }

        case "run.code":
            let lang = dict["lang"] as? String ?? "python"
            let code = dict["code"] as? String ?? ""
            guard let runner = runner else {
                emit(id, ["ok": false, "error": "运行环境没有初始化"])
                return
            }
            runner.run(lang: lang, code: code) { [weak self] json in
                self?.emitJSON(id: id, json: json)
            }

        default:
            emit(id, ["ok": false, "error": "未知操作：\(type)"])
        }
    }

    private func emit(_ id: String, _ payload: [String: Any]) {
        var dict = payload
        dict["id"] = id
        send(WebRunner.json(dict))
    }

    /// 运行结果已经是 JSON 字符串，直接把 id 拼进去
    private func emitJSON(id: String, json: String) {
        var body = json
        if body.hasPrefix("{") {
            body.removeFirst()
            body = "{\"id\":\"\(id)\"," + body
        } else {
            body = "{\"id\":\"\(id)\"}"
        }
        send(body)
    }

    private func send(_ json: String) {
        let js = "window.__aiCodeToolsCb && window.__aiCodeToolsCb(\(json));"
        DispatchQueue.main.async { [weak self] in
            self?.web?.evaluateJavaScript(js, completionHandler: nil)
        }
    }
}
