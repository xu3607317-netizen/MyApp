import Foundation

// MARK: - 文件 / 代码类型

enum FileKind {
    case html, svg, markdown, python, javascript, image, text

    init(path: String) {
        switch (path as NSString).pathExtension.lowercased() {
        case "html", "htm": self = .html
        case "svg": self = .svg
        case "md", "markdown": self = .markdown
        case "py": self = .python
        case "js", "mjs": self = .javascript
        case "png", "jpg", "jpeg", "gif", "webp", "bmp", "heic": self = .image
        default: self = .text
        }
    }

    var hasPreview: Bool { self == .html || self == .svg || self == .markdown }

    var icon: String {
        switch self {
        case .html: return "chevron.left.forwardslash.chevron.right"
        case .svg, .image: return "photo"
        case .markdown: return "doc.richtext"
        case .python, .javascript: return "curlybraces"
        case .text: return "doc.text"
        }
    }
}

enum CodeKind {
    case html, svg, python, javascript, other

    init(lang: String, code: String) {
        switch lang.lowercased() {
        case "html", "htm": self = .html
        case "svg": self = .svg
        case "python", "py", "python3": self = .python
        case "javascript", "js", "node": self = .javascript
        case "xml": self = code.contains("<svg") ? .svg : .other
        default: self = .other
        }
    }

    static func fileExtension(for lang: String) -> String {
        let l = lang.lowercased()
        let map: [String: String] = [
            "python": "py", "python3": "py", "javascript": "js", "node": "js",
            "typescript": "ts", "bash": "sh", "shell": "sh", "zsh": "sh",
            "markdown": "md", "yaml": "yml", "swift": "swift", "html": "html",
            "css": "css", "json": "json", "svg": "svg", "xml": "xml"
        ]
        if let e = map[l] { return e }
        if !l.isEmpty, l.count <= 5, l.allSatisfy({ $0.isLetter || $0.isNumber }) { return l }
        return "txt"
    }
}

struct PathTarget: Identifiable {
    let id = UUID()
    let path: String
}

struct RunTarget: Identifiable {
    let id = UUID()
    let lang: CodeLang
    let code: String
    let title: String
}

// MARK: - 工具定义（OpenAI function calling 格式）

enum ToolDefs {
    static func schema() -> [[String: Any]] {
        func s(_ d: String) -> [String: Any] { ["type": "string", "description": d] }
        func i(_ d: String) -> [String: Any] { ["type": "integer", "description": d] }
        func b(_ d: String) -> [String: Any] { ["type": "boolean", "description": d] }
        func fn(_ name: String, _ desc: String, _ props: [String: Any], _ required: [String]) -> [String: Any] {
            let params: [String: Any] = ["type": "object", "properties": props, "required": required]
            let function: [String: Any] = ["name": name, "description": desc, "parameters": params]
            return ["type": "function", "function": function]
        }
        return [
            fn("list_files", "列出仓库中的文件和目录。默认递归列出整个仓库。",
               ["path": s("起点目录，相对仓库根目录；留空表示根目录"),
                "recursive": b("是否递归，默认 true")], []),
            fn("read_file", "读取仓库中的文本文件。大文件可用 start_line/end_line 分段读取。",
               ["path": s("文件路径，如 src/app.js"),
                "start_line": i("起始行号（从 1 开始，可选）"),
                "end_line": i("结束行号（含，可选）")], ["path"]),
            fn("write_file", "创建或整体覆盖一个文件，自动创建中间目录。内容很长时先写骨架，再用 append_file 分段追加。",
               ["path": s("文件路径"), "content": s("完整文件内容")], ["path", "content"]),
            fn("append_file", "向文件末尾追加内容（文件不存在则创建）。用于分段写入大文件。",
               ["path": s("文件路径"), "content": s("要追加的内容")], ["path", "content"]),
            fn("edit_file", "把文件中唯一出现的一段文本替换为新文本。old_str 必须与原文完全一致（含缩进和换行）且在文件中只出现一次。",
               ["path": s("文件路径"), "old_str": s("要被替换的原文"), "new_str": s("替换后的文本")],
               ["path", "old_str", "new_str"]),
            fn("delete_file", "删除文件或目录。",
               ["path": s("路径")], ["path"]),
            fn("move_file", "移动或重命名文件/目录。",
               ["from_path": s("原路径"), "to_path": s("新路径")], ["from_path", "to_path"]),
            fn("run_python", "在内置 Python（Pyodide）中运行代码并返回输出。仓库文件挂载在当前工作目录，脚本新建或修改的文件会自动写回仓库。",
               ["code": s("要运行的 Python 代码；与 path 二选一"),
                "path": s("要运行的仓库内 .py 文件路径；与 code 二选一"),
                "timeout_seconds": i("超时秒数，默认 30，最大 120")], []),
            fn("run_javascript", "在浏览器 JavaScript 环境中运行代码并返回输出。用 console.log 输出，可使用顶层 await 和 return；可用 repo.read(path) / repo.write(path, content) / repo.list() 访问仓库文本文件。",
               ["code": s("要运行的 JavaScript 代码；与 path 二选一"),
                "path": s("要运行的仓库内 .js 文件路径；与 code 二选一"),
                "timeout_seconds": i("超时秒数，默认 30，最大 120")], [])
        ]
    }
}

enum ToolPrompt {
    static let text = """
    你可以使用工具操作用户的“仓库”（一个项目文件夹）并运行代码：
    - list_files / read_file / write_file / append_file / edit_file / delete_file / move_file：读写仓库文件。需要写或改代码时，优先直接写入或编辑仓库文件，而不是只在对话里贴代码；修改已有文件前先读取它。
    - run_python / run_javascript：运行代码并拿到输出。Python 运行在浏览器里的 Pyodide 中，内置 numpy、pandas、matplotlib、pillow、sympy、pyyaml，没有网络也没有子进程；运行时仓库文件挂载在当前目录，脚本新建或修改的文件会自动写回仓库（例如 matplotlib 先 matplotlib.use('Agg')，再用 plt.savefig('a.png') 保存图片）。JavaScript 运行在浏览器环境，用 console.log 输出。
    - 网页项目可以拆成多个文件（index.html、css/style.css、js/app.js 等），用户点击 html 文件即可预览，相对路径的 css/js 会被正确加载；svg 文件可预览渲染效果。不要使用 emoji 作为界面图标，用 svg 或文字代替。
    - 单次工具调用的内容很长时，先 write_file 写出骨架，再用 append_file 分段追加，避免输出被截断。
    - 工具返回错误时，根据错误信息修正后重试。任务完成后用简短的话说明你做了什么，不要再把已写入文件的完整代码贴一遍。
    """
}

// MARK: - 工具执行

@MainActor
struct ToolExecutor {
    let repo: Repo
    let onChange: () -> Void

    func run(_ call: ToolCall) async -> String {
        let raw = call.arguments.trimmingCharacters(in: .whitespacesAndNewlines)
        var args: [String: Any] = [:]
        if !raw.isEmpty {
            guard let data = raw.data(using: .utf8),
                  let obj = try? JSONSerialization.jsonObject(with: data) as? [String: Any] else {
                return "错误：工具参数不是合法的 JSON（可能因输出长度被截断）。请缩短单次内容；大文件请先 write_file 写骨架，再用 append_file 分段追加。"
            }
            args = obj
        }
        var out: String
        do {
            out = try await dispatch(call.name, args)
        } catch {
            out = "错误：\(error.localizedDescription)"
        }
        if out.count > 14000 {
            out = String(out.prefix(14000)) + "\n…[输出过长，已截断]"
        }
        return out
    }

    // MARK: 参数辅助

    private func need(_ a: [String: Any], _ key: String) throws -> String {
        guard let v = a[key] as? String else { throw RepoError("缺少参数 \(key)") }
        return v
    }

    private func str(_ a: [String: Any], _ key: String) -> String {
        (a[key] as? String) ?? ""
    }

    private func int(_ a: [String: Any], _ key: String) -> Int? {
        if let v = a[key] as? Int { return v }
        if let v = a[key] as? Double { return Int(v) }
        if let v = a[key] as? String { return Int(v.trimmingCharacters(in: .whitespaces)) }
        return nil
    }

    private func dispatch(_ name: String, _ a: [String: Any]) async throws -> String {
        switch name {
        case "list_files":
            return try listFiles(str(a, "path"), (a["recursive"] as? Bool) ?? true)
        case "read_file":
            return try readFile(a)
        case "write_file":
            return try writeFile(a, append: false)
        case "append_file":
            return try writeFile(a, append: true)
        case "edit_file":
            return try editFile(a)
        case "delete_file":
            let path = try need(a, "path")
            try repo.delete(path)
            onChange()
            return "已删除 \(path)"
        case "move_file":
            let from = try need(a, "from_path")
            let to = try need(a, "to_path")
            try repo.move(from, to: to)
            onChange()
            return "已移动 \(from) -> \(to)"
        case "run_python":
            return try await runCode(.python, a)
        case "run_javascript":
            return try await runCode(.javascript, a)
        default:
            throw RepoError("未知工具：\(name)")
        }
    }

    // MARK: 文件工具

    private func listFiles(_ path: String, _ recursive: Bool) throws -> String {
        let items: [RepoEntry]
        if recursive {
            items = try repo.listAll(from: path, limit: 300)
        } else {
            items = try repo.entries(in: path)
        }
        if items.isEmpty { return path.isEmpty ? "仓库为空。" : "目录为空：\(path)" }
        var lines: [String] = []
        for e in items {
            lines.append(e.isDir ? "\(e.path)/" : "\(e.path)  (\(sizeText(e.size)))")
        }
        var text = lines.joined(separator: "\n")
        if recursive && items.count >= 300 { text += "\n…（仅显示前 300 项）" }
        return text
    }

    private func readFile(_ a: [String: Any]) throws -> String {
        let path = try need(a, "path")
        let text = try repo.readText(path)
        let lines = text.components(separatedBy: "\n")
        let s = int(a, "start_line")
        let e = int(a, "end_line")
        if s != nil || e != nil {
            let from = max(1, s ?? 1)
            let to = min(lines.count, e ?? lines.count)
            guard from <= to else { throw RepoError("行号范围无效（文件共 \(lines.count) 行）") }
            let slice = lines[(from - 1)..<to].joined(separator: "\n")
            return "（第 \(from)-\(to) 行，共 \(lines.count) 行）\n" + slice
        }
        if text.count > 12000 {
            return String(text.prefix(12000))
                + "\n…[已截断：文件共 \(text.count) 字符、\(lines.count) 行，请用 start_line/end_line 分段读取]"
        }
        return text.isEmpty ? "（空文件）" : text
    }

    private func writeFile(_ a: [String: Any], append: Bool) throws -> String {
        let path = try need(a, "path")
        let content = try need(a, "content")
        if append && repo.exists(path) {
            let old = try repo.readText(path)
            try repo.writeText(path, old + content)
        } else {
            try repo.writeText(path, content)
        }
        onChange()
        let total = (try? repo.readText(path)) ?? content
        let verb = append ? "追加到" : "写入"
        return "已\(verb) \(path)（现共 \(total.components(separatedBy: "\n").count) 行，\(total.count) 字符）"
    }

    private func editFile(_ a: [String: Any]) throws -> String {
        let path = try need(a, "path")
        let old = try need(a, "old_str")
        let new = try need(a, "new_str")
        guard !old.isEmpty else { throw RepoError("old_str 不能为空") }
        let text = try repo.readText(path)
        let count = text.components(separatedBy: old).count - 1
        if count == 0 {
            throw RepoError("没有找到 old_str。请先 read_file 确认原文，注意缩进、空格和换行必须完全一致。")
        }
        if count > 1 {
            throw RepoError("old_str 在文件中出现了 \(count) 次，请提供更长的上下文使其唯一。")
        }
        try repo.writeText(path, text.replacingOccurrences(of: old, with: new))
        onChange()
        return "已修改 \(path)"
    }

    // MARK: 代码运行

    private func runCode(_ lang: CodeLang, _ a: [String: Any]) async throws -> String {
        var code = (a["code"] as? String) ?? ""
        if code.isEmpty, let p = a["path"] as? String, !p.isEmpty {
            code = try repo.readText(p)
        }
        guard !code.isEmpty else { throw RepoError("需要提供 code 或 path") }
        let t = Double(int(a, "timeout_seconds") ?? 30)
        let timeout = min(120, max(1, t))
        let res = await CodeExec.run(lang, code: code, repo: repo, timeout: timeout)
        onChange()
        return res.summary
    }
}

/// 运行代码并把产生的文件变更写回仓库
@MainActor
enum CodeExec {
    static func run(_ lang: CodeLang, code: String, repo: Repo, timeout: TimeInterval) async -> RunResult {
        let files = repo.mountSnapshot()
        let res = await CodeRunner.shared.run(lang, code: code, files: files, timeout: timeout)
        repo.apply(changed: res.changed, deleted: res.deleted)
        return res
    }
}
