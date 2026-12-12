import Foundation

let defaultRepoName = "默认仓库"

struct RepoError: LocalizedError {
    let message: String
    init(_ message: String) { self.message = message }
    var errorDescription: String? { message }
}

struct RepoEntry: Identifiable, Hashable {
    let name: String
    let path: String      // 相对仓库根目录
    let isDir: Bool
    let size: Int
    var id: String { path }
}

func sizeText(_ bytes: Int) -> String {
    ByteCountFormatter.string(fromByteCount: Int64(bytes), countStyle: .file)
}

/// 所有仓库都保存在 Documents/Repos/<仓库名>/ 下
enum RepoStore {
    static var reposRoot: URL {
        let base = FileManager.default.urls(for: .documentDirectory, in: .userDomainMask)[0]
        let url = base.appendingPathComponent("Repos", isDirectory: true)
        try? FileManager.default.createDirectory(at: url, withIntermediateDirectories: true)
        return url
    }

    static func list() -> [String] {
        let items = (try? FileManager.default.contentsOfDirectory(
            at: reposRoot,
            includingPropertiesForKeys: [.isDirectoryKey],
            options: [.skipsHiddenFiles])) ?? []
        var names: [String] = []
        for u in items {
            let v = try? u.resourceValues(forKeys: [.isDirectoryKey])
            if v?.isDirectory == true { names.append(u.lastPathComponent) }
        }
        if !names.contains(defaultRepoName) { names.append(defaultRepoName) }
        return names.sorted { $0.localizedStandardCompare($1) == .orderedAscending }
    }

    static func sanitize(_ name: String) -> String {
        var s = name.trimmingCharacters(in: .whitespacesAndNewlines)
        s = s.replacingOccurrences(of: "/", with: "-")
        s = s.replacingOccurrences(of: "\\", with: "-")
        s = s.replacingOccurrences(of: ":", with: "-")
        while s.hasPrefix(".") { s.removeFirst() }
        return s
    }

    @discardableResult
    static func create(_ name: String) throws -> String {
        let clean = sanitize(name)
        guard !clean.isEmpty else { throw RepoError("仓库名不能为空") }
        let url = reposRoot.appendingPathComponent(clean, isDirectory: true)
        try FileManager.default.createDirectory(at: url, withIntermediateDirectories: true)
        return clean
    }

    static func delete(_ name: String) {
        let url = reposRoot.appendingPathComponent(name, isDirectory: true)
        try? FileManager.default.removeItem(at: url)
    }
}

struct Repo {
    let name: String

    var root: URL {
        let url = RepoStore.reposRoot.appendingPathComponent(name, isDirectory: true)
        try? FileManager.default.createDirectory(at: url, withIntermediateDirectories: true)
        return url
    }

    private var rootPath: String { root.standardizedFileURL.path }

    /// 把相对路径解析为仓库内的绝对路径，禁止越出仓库根目录
    func resolve(_ path: String) throws -> URL {
        var p = path.trimmingCharacters(in: .whitespacesAndNewlines)
        while p.hasPrefix("/") { p.removeFirst() }
        while p.hasPrefix("./") { p.removeFirst(2) }
        let rp = rootPath
        let url = (p.isEmpty ? root : root.appendingPathComponent(p)).standardizedFileURL
        let full = url.path
        guard full == rp || full.hasPrefix(rp + "/") else {
            throw RepoError("路径越出仓库范围：\(path)")
        }
        return url
    }

    func relativePath(_ url: URL) -> String {
        let p = url.standardizedFileURL.path
        let r = rootPath
        guard p.hasPrefix(r) else { return url.lastPathComponent }
        var rel = String(p.dropFirst(r.count))
        while rel.hasPrefix("/") { rel.removeFirst() }
        return rel
    }

    func exists(_ path: String) -> Bool {
        guard let u = try? resolve(path) else { return false }
        return FileManager.default.fileExists(atPath: u.path)
    }

    func isDirectory(_ path: String) -> Bool {
        guard let u = try? resolve(path) else { return false }
        var isDir: ObjCBool = false
        return FileManager.default.fileExists(atPath: u.path, isDirectory: &isDir) && isDir.boolValue
    }

    /// 某个目录下的直接子项（目录在前）
    func entries(in path: String) throws -> [RepoEntry] {
        let dir = try resolve(path)
        let keys: [URLResourceKey] = [.isDirectoryKey, .fileSizeKey]
        let items = try FileManager.default.contentsOfDirectory(
            at: dir, includingPropertiesForKeys: keys, options: [.skipsHiddenFiles])
        var out: [RepoEntry] = []
        for u in items {
            let v = try? u.resourceValues(forKeys: Set(keys))
            out.append(RepoEntry(name: u.lastPathComponent,
                                 path: relativePath(u),
                                 isDir: v?.isDirectory == true,
                                 size: v?.fileSize ?? 0))
        }
        return out.sorted {
            if $0.isDir != $1.isDir { return $0.isDir }
            return $0.name.localizedStandardCompare($1.name) == .orderedAscending
        }
    }

    /// 递归列出（文件和目录）
    func listAll(from path: String, limit: Int = 400) throws -> [RepoEntry] {
        let base = try resolve(path)
        let keys: [URLResourceKey] = [.isDirectoryKey, .fileSizeKey]
        guard let en = FileManager.default.enumerator(
            at: base, includingPropertiesForKeys: keys, options: [.skipsHiddenFiles]) else { return [] }
        var out: [RepoEntry] = []
        for case let url as URL in en {
            let v = try? url.resourceValues(forKeys: Set(keys))
            out.append(RepoEntry(name: url.lastPathComponent,
                                 path: relativePath(url),
                                 isDir: v?.isDirectory == true,
                                 size: v?.fileSize ?? 0))
            if out.count >= limit { break }
        }
        return out.sorted { $0.path.localizedStandardCompare($1.path) == .orderedAscending }
    }

    func readData(_ path: String) throws -> Data {
        let url = try resolve(path)
        guard FileManager.default.fileExists(atPath: url.path) else {
            throw RepoError("文件不存在：\(path)")
        }
        if isDirectory(path) { throw RepoError("\(path) 是目录，不是文件") }
        return try Data(contentsOf: url)
    }

    func readText(_ path: String) throws -> String {
        let data = try readData(path)
        guard let s = String(data: data, encoding: .utf8) else {
            throw RepoError("\(path) 不是 UTF-8 文本文件")
        }
        return s
    }

    func writeText(_ path: String, _ text: String) throws {
        try writeData(path, Data(text.utf8))
    }

    func writeData(_ path: String, _ data: Data) throws {
        let url = try resolve(path)
        guard url.path != rootPath else { throw RepoError("路径无效") }
        if isDirectory(path) { throw RepoError("\(path) 是目录") }
        try FileManager.default.createDirectory(
            at: url.deletingLastPathComponent(), withIntermediateDirectories: true)
        try data.write(to: url, options: .atomic)
    }

    func createDirectory(_ path: String) throws {
        let url = try resolve(path)
        try FileManager.default.createDirectory(at: url, withIntermediateDirectories: true)
    }

    func delete(_ path: String) throws {
        let url = try resolve(path)
        guard url.path != rootPath else { throw RepoError("不能删除仓库根目录") }
        guard FileManager.default.fileExists(atPath: url.path) else {
            throw RepoError("路径不存在：\(path)")
        }
        try FileManager.default.removeItem(at: url)
    }

    func move(_ from: String, to: String) throws {
        let src = try resolve(from)
        let dst = try resolve(to)
        guard FileManager.default.fileExists(atPath: src.path) else {
            throw RepoError("路径不存在：\(from)")
        }
        guard !FileManager.default.fileExists(atPath: dst.path) else {
            throw RepoError("目标已存在：\(to)")
        }
        try FileManager.default.createDirectory(
            at: dst.deletingLastPathComponent(), withIntermediateDirectories: true)
        try FileManager.default.moveItem(at: src, to: dst)
    }

    /// 运行 Python/JS 之前，把仓库里的小文本文件打包成快照挂载进运行环境
    func mountSnapshot() -> [String: String] {
        var out: [String: String] = [:]
        var total = 0
        let items = (try? listAll(from: "", limit: 5000)) ?? []
        for e in items where !e.isDir && e.size <= 500_000 {
            if total + e.size > 5_000_000 { break }
            if let url = try? resolve(e.path),
               let data = try? Data(contentsOf: url),
               let s = String(data: data, encoding: .utf8) {
                out[e.path] = s
                total += e.size
            }
        }
        return out
    }

    /// 把运行环境里新增、修改、删除的文件写回仓库
    func apply(changed: [String: [String: String]], deleted: [String]) {
        for (p, v) in changed {
            if let t = v["text"] {
                try? writeText(p, t)
            } else if let b = v["b64"], let d = Data(base64Encoded: b) {
                try? writeData(p, d)
            }
        }
        for p in deleted { try? delete(p) }
    }
}
