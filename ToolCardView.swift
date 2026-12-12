import SwiftUI

struct ToolInfo {
    let icon: String
    let title: String
    let subtitle: String?
    let path: String?       // 可在界面中打开的文件
}

/// 从（可能还没流式输出完整的）JSON 参数里取出某个字符串字段
func jsonField(_ json: String, _ key: String) -> String? {
    let head = String(json.prefix(600))
    let pattern = "\"" + key + "\"\\s*:\\s*\"((?:[^\"\\\\]|\\\\.)*)\""
    guard let re = try? NSRegularExpression(pattern: pattern) else { return nil }
    let ns = head as NSString
    guard let m = re.firstMatch(in: head, range: NSRange(location: 0, length: ns.length)),
          m.numberOfRanges > 1 else { return nil }
    let v = ns.substring(with: m.range(at: 1))
    return v.replacingOccurrences(of: "\\/", with: "/").replacingOccurrences(of: "\\\"", with: "\"")
}

func toolInfo(_ call: ToolCall) -> ToolInfo {
    let path = jsonField(call.arguments, "path")
    switch call.name {
    case "list_files":
        return ToolInfo(icon: "folder", title: "查看目录", subtitle: path ?? "/", path: nil)
    case "read_file":
        return ToolInfo(icon: "doc.text", title: "读取文件", subtitle: path, path: path)
    case "write_file":
        return ToolInfo(icon: "square.and.pencil", title: "写入文件", subtitle: path, path: path)
    case "append_file":
        return ToolInfo(icon: "plus.square", title: "追加内容", subtitle: path, path: path)
    case "edit_file":
        return ToolInfo(icon: "pencil", title: "修改文件", subtitle: path, path: path)
    case "delete_file":
        return ToolInfo(icon: "trash", title: "删除", subtitle: path, path: nil)
    case "move_file":
        let from = jsonField(call.arguments, "from_path") ?? ""
        let to = jsonField(call.arguments, "to_path") ?? ""
        return ToolInfo(icon: "arrow.right.square", title: "移动", subtitle: from + " -> " + to, path: nil)
    case "run_python":
        return ToolInfo(icon: "play.circle", title: "运行 Python", subtitle: path, path: nil)
    case "run_javascript":
        return ToolInfo(icon: "play.circle", title: "运行 JavaScript", subtitle: path, path: nil)
    default:
        return ToolInfo(icon: "wrench.and.screwdriver", title: call.name.isEmpty ? "工具调用" : call.name,
                        subtitle: nil, path: nil)
    }
}

struct ToolCallCard: View {
    let call: ToolCall
    let result: String?
    let running: Bool
    let onOpen: (String) -> Void

    @State private var expanded = false

    private var info: ToolInfo { toolInfo(call) }
    private var failed: Bool { (result ?? "").hasPrefix("错误") }

    var body: some View {
        VStack(alignment: .leading, spacing: 0) {
            Button {
                withAnimation(.easeInOut(duration: 0.15)) { expanded.toggle() }
            } label: {
                HStack(spacing: 10) {
                    Image(systemName: info.icon)
                        .foregroundColor(.accentColor)
                        .frame(width: 22)
                    VStack(alignment: .leading, spacing: 1) {
                        Text(info.title)
                            .font(.subheadline)
                            .foregroundColor(.primary)
                            .lineLimit(1)
                        if let sub = info.subtitle, !sub.isEmpty {
                            Text(sub)
                                .font(.caption)
                                .foregroundColor(.secondary)
                                .lineLimit(1)
                                .truncationMode(.middle)
                        }
                    }
                    Spacer(minLength: 4)
                    statusView
                    Image(systemName: "chevron.down")
                        .font(.caption2)
                        .foregroundColor(.secondary)
                        .rotationEffect(.degrees(expanded ? 180 : 0))
                }
                .padding(10)
                .contentShape(Rectangle())
            }
            .buttonStyle(.plain)

            if expanded {
                Divider()
                detail
            }
        }
        .background(Color(.secondarySystemBackground))
        .cornerRadius(10)
    }

    @ViewBuilder
    private var statusView: some View {
        if result == nil {
            if running {
                ProgressView().scaleEffect(0.75)
            } else {
                Image(systemName: "minus.circle").foregroundColor(.secondary)
            }
        } else if failed {
            Image(systemName: "exclamationmark.triangle").foregroundColor(.orange)
        } else {
            Image(systemName: "checkmark.circle").foregroundColor(.green)
        }
    }

    private var detail: some View {
        VStack(alignment: .leading, spacing: 8) {
            if let a = argText, !a.isEmpty { codeBox("参数", a) }
            if let r = result, !r.isEmpty { codeBox("结果", String(r.prefix(3000))) }
            if let p = info.path, result != nil, !failed {
                Button { onOpen(p) } label: {
                    Label("打开文件", systemImage: "arrow.up.right.square")
                        .font(.footnote)
                }
            }
        }
        .padding(10)
    }

    private var argText: String? {
        guard let data = call.arguments.data(using: .utf8),
              let o = try? JSONSerialization.jsonObject(with: data) as? [String: Any] else {
            return String(call.arguments.prefix(1500))
        }
        func clip(_ s: String?) -> String? {
            guard let s = s else { return nil }
            return s.count > 3000 ? String(s.prefix(3000)) + "\n…" : s
        }
        switch call.name {
        case "write_file", "append_file":
            return clip(o["content"] as? String)
        case "run_python", "run_javascript":
            return clip((o["code"] as? String) ?? (o["path"] as? String))
        case "edit_file":
            let old = (o["old_str"] as? String) ?? ""
            let new = (o["new_str"] as? String) ?? ""
            return clip("- " + old.replacingOccurrences(of: "\n", with: "\n- ")
                        + "\n+ " + new.replacingOccurrences(of: "\n", with: "\n+ "))
        default:
            return nil
        }
    }

    private func codeBox(_ title: String, _ text: String) -> some View {
        VStack(alignment: .leading, spacing: 4) {
            Text(title).font(.caption).foregroundColor(.secondary)
            ScrollView(.horizontal, showsIndicators: false) {
                Text(text)
                    .font(.system(size: 12, design: .monospaced))
                    .foregroundColor(Color(white: 0.92))
                    .textSelection(.enabled)
                    .padding(8)
            }
            .background(Color(white: 0.12))
            .cornerRadius(6)
        }
    }
}
