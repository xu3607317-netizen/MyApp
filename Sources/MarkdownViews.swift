import SwiftUI

struct Block: Identifiable {
    let id: Int
    let isCode: Bool
    let lang: String
    let text: String
}

/// 按 ``` 围栏拆分文本块与代码块（流式输出时未闭合的代码块也会当作代码显示）
func parseBlocks(_ s: String) -> [Block] {
    var blocks: [Block] = []
    var buf: [String] = []
    var inCode = false
    var lang = ""

    func flush() {
        let t = buf.joined(separator: "\n")
        if inCode || !t.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty {
            blocks.append(Block(id: blocks.count, isCode: inCode, lang: lang, text: t))
        }
        buf = []
    }

    for line in s.components(separatedBy: "\n") {
        let tl = line.trimmingCharacters(in: .whitespaces)
        if tl.hasPrefix("```") {
            flush()
            if inCode {
                inCode = false
                lang = ""
            } else {
                inCode = true
                lang = String(tl.dropFirst(3)).trimmingCharacters(in: .whitespaces)
            }
        } else {
            buf.append(line)
        }
    }
    flush()
    return blocks
}

struct MarkdownText: View {
    let text: String

    var body: some View {
        VStack(alignment: .leading, spacing: 6) {
            ForEach(Array(text.components(separatedBy: "\n").enumerated()), id: \.offset) { _, line in
                lineView(line)
            }
        }
        .textSelection(.enabled)
    }

    @ViewBuilder
    private func lineView(_ line: String) -> some View {
        let t = line.trimmingCharacters(in: .whitespaces)
        if t.isEmpty {
            Color.clear.frame(height: 2)
        } else if t.hasPrefix("#") {
            Text(inline(t.drop(while: { $0 == "#" }).trimmingCharacters(in: .whitespaces)))
                .font(.headline)
        } else if t.hasPrefix("- ") || t.hasPrefix("* ") {
            Text(inline("• " + String(t.dropFirst(2))))
        } else {
            Text(inline(line))
        }
    }

    private func inline(_ s: String) -> AttributedString {
        let opts = AttributedString.MarkdownParsingOptions(
            interpretedSyntax: .inlineOnlyPreservingWhitespace)
        return (try? AttributedString(markdown: s, options: opts)) ?? AttributedString(s)
    }
}

/// 代码块：复制、保存到仓库；html/svg 可预览；python/js 可运行
struct CodeBlockView: View {
    let lang: String
    let code: String

    @EnvironmentObject var store: ChatStore
    @State private var copied = false
    @State private var saved = false
    @State private var showSave = false
    @State private var saveName = ""
    @State private var previewTarget: PathTarget?
    @State private var runTarget: RunTarget?

    private var kind: CodeKind { CodeKind(lang: lang, code: code) }

    var body: some View {
        VStack(spacing: 0) {
            HStack(spacing: 14) {
                Text(lang.isEmpty ? "code" : lang)
                    .font(.caption)
                    .foregroundColor(.white.opacity(0.7))
                Spacer()
                if kind == .html || kind == .svg {
                    actionButton("预览", "eye") { openPreview() }
                }
                if kind == .python || kind == .javascript {
                    actionButton("运行", "play.fill") { openRun() }
                }
                actionButton(saved ? "已保存" : "保存", saved ? "checkmark" : "square.and.arrow.down") {
                    saveName = defaultFileName()
                    showSave = true
                }
                actionButton(copied ? "已复制" : "复制", copied ? "checkmark" : "doc.on.doc") {
                    UIPasteboard.general.string = code
                    copied = true
                    DispatchQueue.main.asyncAfter(deadline: .now() + 1.5) { copied = false }
                }
            }
            .padding(.horizontal, 10)
            .padding(.vertical, 6)
            .background(Color(white: 0.22))

            ScrollView(.horizontal, showsIndicators: true) {
                Text(code)
                    .font(.system(size: 13, design: .monospaced))
                    .foregroundColor(Color(white: 0.92))
                    .textSelection(.enabled)
                    .padding(10)
            }
            .background(Color(white: 0.12))
        }
        .cornerRadius(8)
        .sheet(item: $previewTarget) { t in PreviewSheet(path: t.path) }
        .sheet(item: $runTarget) { t in RunView(target: t) }
        .alert("保存到仓库", isPresented: $showSave) {
            TextField("文件名", text: $saveName)
            Button("保存") { saveToRepo() }
            Button("取消", role: .cancel) {}
        } message: {
            Text("保存到仓库「\(store.currentRepoName)」，可包含子目录，如 src/app.js")
        }
    }

    private func actionButton(_ title: String, _ icon: String, _ action: @escaping () -> Void) -> some View {
        Button(action: action) {
            HStack(spacing: 4) {
                Image(systemName: icon)
                Text(title)
            }
            .font(.caption)
            .foregroundColor(.white.opacity(0.85))
        }
    }

    private func defaultFileName() -> String {
        switch kind {
        case .html: return "index.html"
        case .svg: return "image.svg"
        case .python: return "script.py"
        case .javascript: return "script.js"
        case .other: return "snippet." + CodeKind.fileExtension(for: lang)
        }
    }

    private func openPreview() {
        let name = (kind == .svg) ? ".preview.svg" : ".preview.html"
        do {
            try store.repo.writeText(name, code)
            previewTarget = PathTarget(path: name)
        } catch {
            previewTarget = nil
        }
    }

    private func openRun() {
        let isPy = (kind == .python)
        runTarget = RunTarget(lang: isPy ? .python : .javascript,
                              code: code,
                              title: isPy ? "运行 Python" : "运行 JavaScript")
    }

    private func saveToRepo() {
        let name = saveName.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !name.isEmpty else { return }
        do {
            try store.repo.writeText(name, code)
            store.repoRevision += 1
            saved = true
            DispatchQueue.main.asyncAfter(deadline: .now() + 2) { saved = false }
        } catch {
            saved = false
        }
    }
}
