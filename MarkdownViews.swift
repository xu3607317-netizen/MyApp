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

struct CodeBlockView: View {
    let lang: String
    let code: String
    @State private var copied = false

    var body: some View {
        VStack(spacing: 0) {
            HStack {
                Text(lang.isEmpty ? "code" : lang)
                    .font(.caption)
                    .foregroundColor(.white.opacity(0.7))
                Spacer()
                Button {
                    UIPasteboard.general.string = code
                    copied = true
                    DispatchQueue.main.asyncAfter(deadline: .now() + 1.5) { copied = false }
                } label: {
                    Label(copied ? "已复制" : "复制", systemImage: copied ? "checkmark" : "doc.on.doc")
                        .font(.caption)
                        .foregroundColor(.white.opacity(0.85))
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
    }
}
